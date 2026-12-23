use std::time::Duration;

use iroh::protocol::Router;
use iroh::{Endpoint, EndpointId};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;
use tokio::sync::{broadcast, watch};
use tracing::warn;
use wisp_core::lan::LanReceiveAdvertisement;
use wisp_core::rendezvous::{RendezvousClient, resolve_server_url};
use wisp_core::util::{make_ticket, make_ticket_offline};

use crate::error::{AppError, AppResult};
use crate::types::{PairingCodeState, ReceiverConfig, ReceiverRegistration};

use super::session::ReceiverRun;
use super::{OfferDecision, ReceiverEvent, parse_device_type};

pub(super) struct ReceiverRuntime {
    config: ReceiverConfig,
    endpoint: Endpoint,
    /// Router that multiplexes inbound ALPNs on `endpoint`.  Held here so
    /// shutdown can tear it down (and stop accepting) before closing the
    /// endpoint.  Wrapped in `Option` only so tests using the bare
    /// `ReceiverRuntime::new` constructor (which doesn't go through
    /// `ReceiverService::start`) can supply a stub.
    router: Option<Router>,
    server_url: Option<String>,
    registration: Option<ReceiverRegistration>,
    pub(super) discoverable_requested: bool,
    advertising: Option<LanReceiveAdvertisement>,
    /// The offline ticket string backing the live [`advertising`] handle. Lets
    /// [`reconcile_advertising`] detect when the local addresses changed (e.g.
    /// the USB-cable tunnel came up, adding a `10.42.0.x` address) and re-publish
    /// so peers can discover the new path — without a needless mDNS gap when the
    /// addresses are unchanged.
    advertised_ticket: Option<String>,
    offer_state: OfferState,
}

#[derive(Debug)]
pub(super) enum OfferResolution {
    Accept(wisp_core::transfer::AcceptedDestinations),
    Decline,
    Cancel,
}

pub(super) enum OfferState {
    Idle,
    /// A sender has connected (its Hello landed) but the offer hasn't arrived
    /// yet — the UI is on the "connecting from <X>" screen. We hold the
    /// session's cancel handle so the user can bail out of a stalled connect
    /// without waiting for the sender, or for the offer-wait timeout.
    Connecting {
        offer_id: u64,
        cancel_tx: watch::Sender<bool>,
    },
    Pending(PendingOfferState),
    Receiving {
        offer_id: u64,
        cancel_tx: watch::Sender<bool>,
    },
}

pub(super) struct PendingOfferState {
    run: ReceiverRun,
}

impl ReceiverRuntime {
    pub(super) fn new(config: ReceiverConfig, endpoint: Endpoint, router: Router) -> Self {
        Self {
            config,
            endpoint,
            router: Some(router),
            server_url: None,
            registration: None,
            discoverable_requested: false,
            advertising: None,
            advertised_ticket: None,
            offer_state: OfferState::Idle,
        }
    }

    /// Test-only constructor for unit tests that just need a runtime to
    /// poke at state — skips spinning up a real Router.
    #[cfg(test)]
    pub(super) fn new_for_test(config: ReceiverConfig, endpoint: Endpoint) -> Self {
        Self {
            config,
            endpoint,
            router: None,
            server_url: None,
            registration: None,
            discoverable_requested: false,
            advertising: None,
            advertised_ticket: None,
            offer_state: OfferState::Idle,
        }
    }

    pub(super) fn endpoint_id(&self) -> EndpointId {
        self.endpoint.addr().id
    }

    /// Test-only setters that bypass the rendezvous server.  Production
    /// callers must go through the registration command path, which
    /// registers via HTTP — that can't be hit in a unit test without a
    /// running server.  These helpers let the unit tests build a runtime
    /// already in the "registered" state so they can exercise downstream
    /// logic (e.g. a [`RegistrationJob`]) in isolation.
    #[cfg(test)]
    pub(super) fn set_server_url_for_test(&mut self, url: Option<String>) {
        self.server_url = url;
    }

    #[cfg(test)]
    pub(super) fn set_registration_for_test(&mut self, registration: Option<ReceiverRegistration>) {
        self.registration = registration;
    }

    #[cfg(test)]
    pub(super) fn registration_for_test(&self) -> Option<&ReceiverRegistration> {
        self.registration.as_ref()
    }

    pub(super) fn has_registration(&self) -> bool {
        self.registration.is_some()
    }

    pub(super) fn has_pending_offer(&self) -> bool {
        matches!(self.offer_state, OfferState::Pending(_))
    }

    /// The offer this runtime is following, from its sender connecting until
    /// it settles; `None` while idle.
    pub(super) fn tracked_offer_id(&self) -> Option<u64> {
        match &self.offer_state {
            OfferState::Idle => None,
            OfferState::Connecting { offer_id, .. } | OfferState::Receiving { offer_id, .. } => {
                Some(*offer_id)
            }
            OfferState::Pending(pending) => Some(pending.run.offer_id),
        }
    }

    pub(super) fn is_receiving(&self) -> bool {
        matches!(self.offer_state, OfferState::Receiving { .. })
    }

    pub(super) fn is_available_for_new_offer(&self) -> bool {
        matches!(self.offer_state, OfferState::Idle)
    }

    pub(super) fn advertising_active(&self) -> bool {
        self.advertising.is_some()
    }

    pub(super) fn clear_advertising(&mut self) {
        self.advertising.take();
        self.advertised_ticket = None;
    }

    pub(super) async fn close_endpoint(&self) {
        self.endpoint.close().await;
    }

    /// Tear down the inbound-ALPN router so no new connections are accepted.
    /// Idempotent — safe to call multiple times.  We `take()` the router so
    /// a follow-up shutdown call doesn't double-shutdown.
    pub(super) async fn shutdown_router(&mut self) {
        if let Some(router) = self.router.take() {
            if let Err(err) = router.shutdown().await {
                tracing::warn!(
                    target: "wisp_app::receiver::runtime",
                    %err,
                    "router shutdown returned an error; ignoring"
                );
            }
        }
    }

    /// Captures everything a Setup / EnsureRegistered needs, so the network
    /// call itself can run off the actor task.
    ///
    /// The actor is single-threaded and is also the only thing that turns an
    /// incoming connection into a card on screen. Registering inline meant a
    /// POST that stalled — a phone switching Wi-Fi to mobile data orphans the
    /// socket without failing it — took the whole receiver with it: the core
    /// still accepted the offer and acknowledged it, so the sender sat in
    /// "waiting for confirmation" while the receiver showed nothing at all,
    /// not even "connecting from".
    pub(super) fn begin_registration_command(
        &mut self,
        server_url: Option<String>,
        kind: RegistrationCommandKind,
    ) -> RegistrationCommand {
        self.server_url = Some(resolve_server_url(server_url.as_deref()));
        RegistrationCommand {
            endpoint: self.endpoint.clone(),
            server_url: self
                .server_url
                .clone()
                .expect("server url was just resolved"),
            was_active: self.advertising_active(),
            kind,
        }
    }

    /// The other half: publishes what the off-task attempt came back with.
    ///
    /// Everything here is local — the same tail both handlers always ran once
    /// the network part was done.
    pub(super) async fn finish_registration_command(
        &mut self,
        kind: RegistrationCommandKind,
        was_active: bool,
        result: AppResult<ReceiverRegistration>,
        pairing_tx: &watch::Sender<PairingCodeState>,
        event_tx: &broadcast::Sender<ReceiverEvent>,
    ) -> AppResult<ReceiverRegistration> {
        match &result {
            Ok(registration) => {
                self.registration = Some(registration.clone());
                self.reconcile_advertising().await;
                let _ = pairing_tx.send(PairingCodeState::Active(registration.clone()));
                let event = match kind {
                    RegistrationCommandKind::Setup => {
                        ReceiverEvent::SetupCompleted(registration.clone())
                    }
                    RegistrationCommandKind::EnsureRegistered => {
                        ReceiverEvent::RegistrationUpdated(registration.clone())
                    }
                };
                let _ = event_tx.send(event);
            }
            Err(_) => {
                self.reconcile_advertising().await;
                // A command that failed says exactly what an unreachable
                // maintenance poll says: the code on screen was not
                // confirmed.  So it is published the same way — Stale, which
                // carries that code — and not as Unavailable, which claims
                // there is no code at all.  The UI refuses to believe that
                // claim while a code is on screen, and rightly: it is how a
                // tap on Refresh with no network left the badge green, having
                // reached nothing and proved nothing.  Unavailable is kept for
                // the case where it is true, a receiver that never registered.
                let next = match self.registration.clone() {
                    Some(existing) => PairingCodeState::Stale(existing),
                    None => PairingCodeState::Unavailable,
                };
                let _ = pairing_tx.send(next);
            }
        }
        self.publish_discoverability_change_if_needed(was_active, event_tx);
        result
    }

    /// Packages a registration attempt so it can run *off* the actor task.
    ///
    /// `None` when no rendezvous server is configured — there is nothing to
    /// maintain, and the caller skips the whole dance.
    pub(super) fn registration_job(&self) -> Option<RegistrationJob> {
        Some(RegistrationJob {
            endpoint: self.endpoint.clone(),
            server_url: self.server_url.clone()?,
            existing: self.registration.clone(),
            force: false,
        })
    }

    /// Same, but skips the "is the visible code still claimable?" poll and
    /// mints a replacement outright. Used once a transfer settles: the sender
    /// claimed our code, so it is dead on the server whatever the outcome.
    pub(super) fn forced_registration_job(&self) -> Option<RegistrationJob> {
        Some(RegistrationJob {
            force: true,
            ..self.registration_job()?
        })
    }

    /// Folds a finished [`RegistrationJob`] back into the runtime.
    ///
    /// Returns whether the registration is usable, mirroring the error
    /// signalling the actor used when it still ran this inline.
    /// Publishes what a finished registration attempt means for the UI.
    ///
    /// `consecutive_failures` is how many attempts in a row have already
    /// failed before this one, so a single unreachable poll — a blip, a
    /// handover between networks — doesn't flicker the badge, but a run of
    /// them stops the screen claiming a code it can no longer vouch for.
    pub(super) async fn apply_registration_outcome(
        &mut self,
        outcome: RegistrationOutcome,
        consecutive_failures: u32,
        pairing_tx: &watch::Sender<PairingCodeState>,
        event_tx: &broadcast::Sender<ReceiverEvent>,
    ) -> bool {
        match outcome {
            RegistrationOutcome::Unchanged => {
                // The server just confirmed the code. Say so again in case an
                // earlier unreachable run left the badge saying otherwise.
                if let Some(existing) = self.registration.clone() {
                    let _ = pairing_tx.send(PairingCodeState::Active(existing));
                }
                true
            }
            RegistrationOutcome::Unreachable => {
                if consecutive_failures >= 1
                    && let Some(existing) = self.registration.clone()
                {
                    let _ = pairing_tx.send(PairingCodeState::Stale(existing));
                }
                false
            }
            RegistrationOutcome::Registered(registration) => {
                let was_active = self.advertising_active();
                self.registration = Some(registration.clone());
                self.reconcile_advertising().await;
                let _ = pairing_tx.send(PairingCodeState::Active(registration.clone()));
                let _ = event_tx.send(ReceiverEvent::RegistrationUpdated(registration));
                self.publish_discoverability_change_if_needed(was_active, event_tx);
                true
            }
            RegistrationOutcome::Stale => {
                if let Some(existing) = self.registration.clone() {
                    let _ = pairing_tx.send(PairingCodeState::Stale(existing));
                }
                true
            }
            RegistrationOutcome::Failed => {
                self.reconcile_advertising().await;
                let _ = pairing_tx.send(PairingCodeState::Unavailable);
                false
            }
        }
    }

    pub(super) async fn set_discoverable(&mut self, enabled: bool) -> AppResult<()> {
        self.discoverable_requested = enabled;
        self.reconcile_advertising().await;
        Ok(())
    }

    pub(super) fn respond_to_offer(&mut self, decision: OfferDecision) -> AppResult<()> {
        let OfferState::Pending(pending_offer) =
            std::mem::replace(&mut self.offer_state, OfferState::Idle)
        else {
            return Err(AppError::NoPendingOffer);
        };
        let run = pending_offer.run;

        let offer_id = run.offer_id;
        let resolution = match decision {
            OfferDecision::Accept(destinations) => {
                self.offer_state = OfferState::Receiving {
                    offer_id,
                    cancel_tx: run.cancel_tx.clone(),
                };
                OfferResolution::Accept(destinations)
            }
            OfferDecision::Decline => OfferResolution::Decline,
        };
        run.decision_tx
            .send(resolution)
            .map_err(|_| AppError::OfferNoLongerActive)?;
        Ok(())
    }

    pub(super) fn is_occupied(&self) -> bool {
        matches!(
            self.offer_state,
            OfferState::Pending(_) | OfferState::Receiving { .. }
        )
    }

    pub(super) fn handle_offer_prepared(&mut self, run: ReceiverRun) -> bool {
        // `Connecting` is this same session graduating to a real offer, so it's
        // not "busy" — only a Pending/Receiving offer (a different, already
        // tracked transfer) blocks a new one.
        if self.is_occupied() {
            let state_label = match &self.offer_state {
                OfferState::Idle => "idle",
                OfferState::Connecting { .. } => "connecting",
                OfferState::Pending(_) => "pending",
                OfferState::Receiving { .. } => "receiving",
            };
            tracing::warn!(
                target: "wisp_app::receiver::runtime",
                offer_id = run.offer_id,
                state = state_label,
                "auto-declining new offer because runtime is not idle"
            );
            let _ = run.decision_tx.send(OfferResolution::Decline);
            return false;
        }

        tracing::info!(
            target: "wisp_app::receiver::runtime",
            offer_id = run.offer_id,
            "accepted offer into Pending state, broadcasting OfferUpdated"
        );
        self.offer_state = OfferState::Pending(PendingOfferState { run });
        true
    }

    pub(super) fn handle_offer_progress(&mut self, offer_id: u64) -> bool {
        match &mut self.offer_state {
            OfferState::Pending(pending) if pending.run.offer_id == offer_id => {
                self.offer_state = OfferState::Receiving {
                    offer_id,
                    cancel_tx: pending.run.cancel_tx.clone(),
                };
                true
            }
            OfferState::Receiving {
                offer_id: active_offer_id,
                ..
            } if *active_offer_id == offer_id => true,
            _ => false,
        }
    }

    pub(super) fn handle_offer_finished(&mut self, offer_id: u64) -> bool {
        if offer_id == 0 {
            self.offer_state = OfferState::Idle;
            return true;
        }

        match &mut self.offer_state {
            OfferState::Pending(pending) if pending.run.offer_id == offer_id => {
                self.offer_state = OfferState::Idle;
                true
            }
            OfferState::Receiving {
                offer_id: active_offer_id,
                ..
            } if *active_offer_id == offer_id => {
                self.offer_state = OfferState::Idle;
                true
            }
            _ => false,
        }
    }

    pub(super) fn cancel_active_transfer(&mut self) -> AppResult<()> {
        match &self.offer_state {
            OfferState::Connecting { cancel_tx, .. } | OfferState::Receiving { cancel_tx, .. } => {
                let _ = cancel_tx.send(true);
                Ok(())
            }
            _ => Err(AppError::NoActiveTransfer),
        }
    }

    /// Track the in-flight session's cancel handle the moment a sender connects
    /// (before its offer arrives), so the "connecting from <X>" screen can be
    /// cancelled. No-op once a real offer is being tracked, so a late/duplicate
    /// connecting signal can't clobber a `Pending`/`Receiving` state.
    pub(super) fn handle_offer_connecting(
        &mut self,
        offer_id: u64,
        cancel_tx: watch::Sender<bool>,
    ) {
        if matches!(self.offer_state, OfferState::Idle) {
            self.offer_state = OfferState::Connecting {
                offer_id,
                cancel_tx,
            };
        }
    }

    fn cancel_pending_offer(&mut self, offer_id: u64) -> bool {
        match std::mem::replace(&mut self.offer_state, OfferState::Idle) {
            OfferState::Pending(pending) if pending.run.offer_id == offer_id => {
                let _ = pending.run.decision_tx.send(OfferResolution::Cancel);
                true
            }
            other => {
                self.offer_state = other;
                false
            }
        }
    }

    pub(super) async fn reconcile_advertising(&mut self) {
        if !should_advertise(self.discoverable_requested, self.registration.is_some()) {
            self.clear_advertising();
            return;
        }

        // Build the advertised ticket WITHOUT `endpoint.online().await`: that
        // pends until a relay handshake completes and never resolves on an
        // offline link (USB cable / isolated LAN), which would leave this
        // device permanently undiscoverable there. The offline ticket already
        // carries the LAN direct addresses a peer needs to dial over the cable.
        let ticket = match make_ticket_offline(&self.endpoint) {
            Ok(ticket) => ticket,
            Err(error) => {
                warn!(
                    device = %self.config.device_name,
                    error = %error,
                    error_chain = %format!("{error:#}"),
                    "receiver.lan_advertising_unavailable"
                );
                return;
            }
        };

        // Already advertising the exact same ticket — keep it alive instead of
        // tearing it down and re-creating it (which causes a gap in mDNS coverage
        // and triggers repeated `lan_advertisement.starting` log entries). When
        // the ticket differs the local addresses changed (e.g. the USB-cable
        // tunnel just came up, adding a `10.42.0.x` address) so we MUST
        // re-publish — otherwise peers keep seeing the stale pre-cable ticket and
        // never learn the cable path.
        if self.advertising.is_some() && self.advertised_ticket.as_deref() == Some(ticket.as_str())
        {
            return;
        }

        let device_type = match parse_device_type(&self.config.device_type) {
            Ok(device_type) => device_type,
            Err(error) => {
                warn!(
                    device = %self.config.device_name,
                    error = %error,
                    "receiver.lan_advertising_invalid_device_type"
                );
                return;
            }
        };

        // Drop the old advertisement (if any) before starting the refreshed one.
        self.clear_advertising();

        match LanReceiveAdvertisement::start(&ticket, &self.config.device_name, device_type) {
            Ok(Some(advertising)) => {
                self.advertising = Some(advertising);
                self.advertised_ticket = Some(ticket);
            }
            Ok(None) => {
                warn!(
                    device = %self.config.device_name,
                    "receiver.lan_advertising_unavailable_no_ipv4_route"
                );
            }
            Err(error) => {
                warn!(
                    device = %self.config.device_name,
                    error = %error,
                    error_chain = %format!("{error:#}"),
                    "receiver.lan_advertising_unavailable"
                );
            }
        }
    }

    pub(super) fn publish_discoverability_change_if_needed(
        &self,
        was_active: bool,
        event_tx: &broadcast::Sender<ReceiverEvent>,
    ) {
        let is_active = self.advertising_active();
        if was_active != is_active || !self.discoverable_requested {
            let _ = event_tx.send(ReceiverEvent::DiscoverabilityChanged {
                requested: self.discoverable_requested,
                active: is_active,
            });
        }
    }
}

/// What a background registration attempt concluded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum RegistrationOutcome {
    /// The visible code is still claimable — or the attempt failed in a way
    /// not worth showing the user, such as one flaky poll. Nothing to publish.
    Unchanged,
    /// A fresh code was minted.
    Registered(ReceiverRegistration),
    /// The visible code is dead and minting a replacement failed, so the user
    /// has to tap Refresh.
    Stale,
    /// The rendezvous server could not be reached at all, so the visible code
    /// could be neither confirmed nor replaced. Whether it still works is now
    /// unknown — which is different from knowing it works.
    Unreachable,
    /// The attempt failed outright — offline, or the server is down.
    Failed,
}

/// A registration attempt, detached from [`ReceiverRuntime`] so it can run on
/// its own task.
///
/// Every step here can block for a long time and the receiver actor must not:
/// `make_ticket` waits on `endpoint.online()`, which never resolves on an
/// offline link, and the rendezvous client carries no request timeout. The
/// actor is also what drives the UI, so an inbound offer cannot reach the
/// screen while it is parked in here — on a handheld sharing its own hotspot
/// that measured 13.4 s between the offer landing and the screen showing it.
/// Which command asked for a registration. They differ only in the event the
/// UI is told about afterwards.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum RegistrationCommandKind {
    Setup,
    EnsureRegistered,
}

/// A Setup / EnsureRegistered attempt, detached from [`ReceiverRuntime`] so
/// the HTTP call runs on its own task. See
/// [`ReceiverRuntime::begin_registration_command`].
#[derive(Debug)]
pub(super) struct RegistrationCommand {
    endpoint: Endpoint,
    server_url: String,
    was_active: bool,
    kind: RegistrationCommandKind,
}

impl RegistrationCommand {
    pub(super) fn kind(&self) -> RegistrationCommandKind {
        self.kind
    }

    pub(super) fn was_active(&self) -> bool {
        self.was_active
    }

    pub(super) async fn run(self) -> AppResult<ReceiverRegistration> {
        mint_registration(&self.endpoint, &self.server_url).await
    }
}

pub(super) struct RegistrationJob {
    endpoint: Endpoint,
    server_url: String,
    existing: Option<ReceiverRegistration>,
    force: bool,
}

impl RegistrationJob {
    pub(super) async fn run(self) -> RegistrationOutcome {
        let RegistrationJob {
            endpoint,
            server_url,
            existing,
            force,
        } = self;

        let existing = match existing {
            Some(existing) if !force && !registration_needs_refresh(&existing) => existing,
            _ => return mint_outcome(&endpoint, &server_url).await,
        };

        // Poll the rendezvous server for the current claim status of our
        // pairing code.  Two outcomes that matter to us:
        //
        // 1. `Some(_)` — server still has an Open session under our code.
        //    Nothing to do; the code is still usable for a new sender.
        // 2. `None` — server returned 404, meaning the session was either
        //    claimed (sender pulled the ticket) or purged (TTL).  Either
        //    way the visible code is dead; we mint a new one immediately
        //    so the user always sees a usable code, regardless of whether
        //    the previous sender ever successfully connected.  This is
        //    the "no grace period" policy: if a sender claims and then
        //    fails to dial us, the previously-claimed code is gone and
        //    we'd rather show a fresh one than leave the user staring at
        //    a code that can never be claimed again until TTL.
        //
        // If the rotation itself fails (network blip, server 5xx, …) we
        // report `Stale` so the UI can prompt the user to tap Refresh —
        // keeping the user informed without retrying aggressively on a
        // flaky network.
        match RendezvousClient::new(server_url.clone())
            .pair_status(&existing.code)
            .await
        {
            Ok(Some(_)) => RegistrationOutcome::Unchanged,
            Ok(None) => match mint_registration(&endpoint, &server_url).await {
                Ok(registration) => RegistrationOutcome::Registered(registration),
                Err(err) => {
                    warn!(
                        target: "wisp_app::receiver::runtime",
                        %err,
                        code = %existing.code,
                        "pair status returned 404 but auto-rotation failed;                          marking pairing code as Stale and waiting for the                          user to tap Refresh"
                    );
                    RegistrationOutcome::Stale
                }
            },
            // Network/transport error talking to the rendezvous server. The
            // caller decides what to do about it: one failure is a blip and
            // must not flicker the UI, but a run of them means the code on
            // screen can no longer be vouched for.
            Err(err) => {
                tracing::debug!(
                    target: "wisp_app::receiver::runtime",
                    %err,
                    "pair_status request failed; will retry on the next maintenance tick"
                );
                RegistrationOutcome::Unreachable
            }
        }
    }
}

async fn mint_outcome(endpoint: &Endpoint, server_url: &str) -> RegistrationOutcome {
    match mint_registration(endpoint, server_url).await {
        Ok(registration) => RegistrationOutcome::Registered(registration),
        Err(_) => RegistrationOutcome::Failed,
    }
}

/// Builds a ticket for `endpoint` and trades it for a short code.
///
/// Never call this from the receiver actor: see [`RegistrationJob`].
async fn mint_registration(
    endpoint: &Endpoint,
    server_url: &str,
) -> AppResult<ReceiverRegistration> {
    // `make_ticket` awaits `endpoint.online()`, which never resolves until a
    // relay handshake completes — i.e. it hangs forever on an offline link
    // (USB cable / isolated LAN). Offline there is no remote pairing to
    // register for anyway, so time out and surface the failure while LAN
    // discovery keeps running off the offline ticket (`reconcile_advertising`).
    const REGISTRATION_TICKET_TIMEOUT: Duration = Duration::from_secs(10);
    // A benchmark endpoint bound with no relay never comes online, so it
    // would spend that timeout waiting and then fail to register at all.
    // Register the direct addresses it does have instead — on the loopback
    // / LAN link these runs use, that is the whole reachable set.
    let ticket = if crate::bench::no_relay() {
        make_ticket_offline(endpoint).map_err(|e| AppError::Internal {
            message: e.to_string(),
        })?
    } else {
        match tokio::time::timeout(REGISTRATION_TICKET_TIMEOUT, make_ticket(endpoint)).await {
            Ok(Ok(ticket)) => ticket,
            Ok(Err(e)) => {
                return Err(AppError::Internal {
                    message: e.to_string(),
                });
            }
            Err(_) => {
                warn!(
                    timeout_secs = REGISTRATION_TICKET_TIMEOUT.as_secs(),
                    "receiver.registration_ticket_timeout (offline / no relay) — skipping rendezvous registration"
                );
                return Err(AppError::Internal {
                    message: "registration ticket timed out (offline / no relay)".to_owned(),
                });
            }
        }
    };

    let registration = RendezvousClient::new(server_url.to_owned())
        .register_peer(ticket)
        .await
        .map_err(|e| AppError::Internal {
            message: e.to_string(),
        })?;
    Ok(ReceiverRegistration {
        code: registration.code,
        expires_at: registration.expires_at,
    })
}

pub(super) fn registration_needs_refresh(registration: &ReceiverRegistration) -> bool {
    let Ok(expires_at) = OffsetDateTime::parse(&registration.expires_at, &Rfc3339) else {
        return true;
    };
    OffsetDateTime::now_utc() >= expires_at
}

pub(super) fn should_advertise(discoverable_requested: bool, _has_registration: bool) -> bool {
    discoverable_requested
}
