use std::path::PathBuf;
use std::sync::{Arc, LazyLock, Mutex};

use tokio::sync::Mutex as AsyncMutex;
use tokio::task::JoinHandle;
use wisp_app::{
    identity as app_identity, AcceptedDestinations, ConflictPolicy,
    ConnectionPath as AppConnectionPath, OfferDecision, PairingCodeState,
    QrPairingInfo as AppQrPairingInfo, ReceiverConfig, ReceiverEvent as AppReceiverEvent,
    ReceiverOfferEvent as AppReceiverOfferEvent, ReceiverOfferFile as AppReceiverOfferFile,
    ReceiverOfferPhase as AppReceiverOfferPhase, ReceiverRegistration as AppReceiverRegistration,
    ReceiverService, RegistrationPollStart,
};
use wisp_core::transfer::{TransferPhase, TransferSnapshot};

use super::transfer::{map_plan, TransferPhaseData, TransferPlanData, TransferSnapshotData};
use super::RUNTIME;
use crate::api::error::{internal_user_facing_error, map_optional_user_facing_error};
use crate::frb_generated::StreamSink;

static RECEIVER_STATE: LazyLock<Mutex<Option<BridgeReceiverState>>> =
    LazyLock::new(|| Mutex::new(None));
static RECEIVER_SERVICE_LOCK: LazyLock<AsyncMutex<()>> = LazyLock::new(|| AsyncMutex::new(()));
const ENABLE_DEMO_HELLO_PROTOCOL: bool = false;

#[derive(Clone, Debug, PartialEq, Eq)]
struct BridgeReceiverConfig {
    device_name: String,
    device_type: String,
    download_root: PathBuf,
    server_url: Option<String>,
    conflict_policy: ConflictPolicy,
}

struct BridgeReceiverState {
    config: BridgeReceiverConfig,
    service: Arc<ReceiverService>,
    updates_task: Option<JoinHandle<()>>,
    pairing_task: Option<JoinHandle<()>>,
}

#[derive(Debug, Clone)]
pub struct ReceiverRegistration {
    pub code: String,
    pub expires_at: String,
}

#[derive(Debug, Clone)]
pub struct ReceiverPairingState {
    pub code: Option<String>,
    pub expires_at: Option<String>,
    /// `true` when the rendezvous server has told us the code is no longer
    /// claimable (likely a sender has already consumed it) but background
    /// re-registration is currently failing.  Dart UI should keep the code
    /// visible but prompt the user to tap Refresh.
    pub stale: bool,
}

#[derive(Clone, Debug)]
pub enum ReceiverTransferPhase {
    Connecting,
    OfferReady,
    Receiving,
    Completed,
    Cancelled,
    Failed,
    Declined,
}

#[derive(Clone, Debug)]
pub struct ReceiverTransferFile {
    pub path: String,
    pub size: u64,
}

#[derive(Clone, Debug)]
pub struct ReceiverConnectionPath {
    pub kind: String,
    pub relay_url: Option<String>,
    pub direct_addr: Option<String>,
}

#[derive(Clone, Debug)]
pub struct ReceiverTransferEvent {
    pub phase: ReceiverTransferPhase,
    pub sender_name: String,
    pub sender_device_type: String,
    /// True when the sender is a browser (web) peer — UI shows a globe.
    pub sender_web: bool,
    /// True when the sender identity is ephemeral (browser/CLI) — not persisted
    /// to the saved-devices list.
    pub sender_ephemeral: bool,
    pub destination_label: String,
    pub save_root_label: String,
    pub status_message: String,
    pub item_count: u64,
    pub total_size_bytes: u64,
    pub bytes_received: u64,
    pub plan: Option<TransferPlanData>,
    pub snapshot: Option<TransferSnapshotData>,
    pub total_size_label: String,
    pub files: Vec<ReceiverTransferFile>,
    /// Inline text for a text-only offer (no files).  The UI renders it with
    /// Copy / Save-as-.txt actions instead of a file list.
    pub inline_text: Option<String>,
    pub connection_path: Option<ReceiverConnectionPath>,
    pub sender_endpoint_id: Option<String>,
    pub sender_ticket: Option<String>,
    pub error: Option<crate::api::error::UserFacingErrorData>,
    /// Hex hash of the collection this offer is for, set only while the offer
    /// awaits a decision.
    ///
    /// Android keeps half-written files between attempts as pending MediaStore
    /// rows, and this is what says a given half-written file belongs to the
    /// transfer about to resume. Matching on names and sizes instead would
    /// eventually hand a resume the wrong prefix, which no later verification
    /// would catch — the stream only checks the bytes it fetches.
    pub collection_hash: Option<String>,
}

pub fn register_receiver(
    server_url: Option<String>,
    device_name: String,
) -> Result<ReceiverRegistration, crate::api::error::UserFacingErrorData> {
    ensure_receiver_registration(server_url, device_name)
}

pub fn ensure_receiver_registration(
    server_url: Option<String>,
    device_name: String,
) -> Result<ReceiverRegistration, crate::api::error::UserFacingErrorData> {
    RUNTIME.block_on(async move {
        // Prefer the live service so a UI-driven refresh (Refresh button)
        // rotates the visible code without shutting down the endpoint or
        // tearing down the pairing/offer relay tasks.  Building a synthetic
        // config here would have a different `device_type`/`download_root`
        // than `watch_receiver_pairing` set up, causing `ensure_receiver_service`
        // to treat it as a new identity and rebuild from scratch.
        if let Some(service) = current_service() {
            return service
                .ensure_registered(server_url)
                .await
                .map(map_registration)
                .map_err(|e| {
                    internal_user_facing_error("Receiver registration failed", e.to_string())
                });
        }

        // Cold-start fallback: the bridge state hasn't been populated yet
        // (no `watch_receiver_pairing` call).  Spin one up so the very first
        // explicit registration request still works.  device_type / download_root
        // are placeholders here — the subsequent `watch_receiver_pairing` call
        // will provide the real values and reuse the same service.
        let service = ensure_receiver_service(BridgeReceiverConfig {
            device_name,
            device_type: "laptop".to_owned(),
            download_root: PathBuf::from("."),
            server_url: server_url.clone(),
            conflict_policy: ConflictPolicy::Rename,
        })
        .await
        .map_err(|e| internal_user_facing_error("Couldn't start receiver service", e))?;

        service
            .ensure_registered(server_url)
            .await
            .map(map_registration)
            .map_err(|e| {
                internal_user_facing_error(
                    "Couldn't register receive code with rendezvous server",
                    e.to_string(),
                )
            })
    })
}

pub fn current_receiver_registration() -> Option<ReceiverRegistration> {
    current_service()
        .and_then(|service| pairing_registration(&service.pairing_code()))
        .map(map_registration)
}

#[derive(Clone, Debug)]
pub struct QrPairingInfoData {
    pub ticket: String,
    pub lan_ips: Vec<String>,
}

/// Returns a ticket plus the LAN-routable IPs of the local receiver.
/// The receiver service must already be running.  Designed for the QR
/// pairing screen — the ticket is built from currently-known addresses
/// without waiting on relay handshake, so it works on offline-LAN.
pub fn current_qr_pairing_info() -> Result<QrPairingInfoData, crate::api::error::UserFacingErrorData>
{
    let Some(service) = current_service() else {
        return Err(internal_user_facing_error(
            "Can't build QR pairing — receiver not running",
            "Open the Receive tab so the receiver service starts, then try the QR code again.",
        ));
    };
    service
        .qr_pairing_info()
        .map(map_qr_pairing_info)
        .map_err(|err| internal_user_facing_error("Couldn't build QR ticket", err.to_string()))
}

fn map_qr_pairing_info(info: AppQrPairingInfo) -> QrPairingInfoData {
    QrPairingInfoData {
        ticket: info.ticket,
        lan_ips: info.lan_ips,
    }
}

pub fn watch_receiver_pairing(
    server_url: Option<String>,
    download_root: String,
    device_name: String,
    device_type: String,
    updates: StreamSink<ReceiverPairingState>,
) -> Result<(), crate::api::error::UserFacingErrorData> {
    RUNTIME.block_on(async move {
        let config = BridgeReceiverConfig {
            device_name,
            device_type,
            download_root: PathBuf::from(download_root),
            server_url: server_url.clone(),
            conflict_policy: ConflictPolicy::Rename,
        };
        let service = ensure_receiver_service(config.clone()).await.map_err(|e| {
            internal_user_facing_error("Couldn't start receiver service for pairing", e)
        })?;
        // Enable LAN advertising BEFORE rendezvous registration. Registration
        // needs an online ticket (relay handshake) and can stall offline; the
        // receiver actor is single-threaded, so registering first would queue
        // the SetDiscoverable behind that stall and leave the device invisible
        // on the very offline link (USB cable / isolated LAN) this path exists
        // for. Advertising needs only the offline ticket, so start it first.
        service.set_discoverable(true).await.map_err(|e| {
            internal_user_facing_error(
                "Couldn't enable receiver discovery for pairing",
                e.to_string(),
            )
        })?;
        if let Some(server_url) = config.server_url.clone() {
            if let Err(error) = service.ensure_registered(Some(server_url)).await {
                println!(
                    "[bridge] receiver pairing registration unavailable: {}",
                    error
                );
            }
        }

        replace_pairing_task(config, service, updates);
        Ok(())
    })
}

/// What came of [`poll_receiver_registration`].
///
/// Total and infallible by design: the caller is an automatic trigger, and
/// an automatic trigger must not be able to throw.
pub enum ReceiverPollStart {
    /// A poll is now running. Its result arrives on the pairing stream.
    Started,
    /// One was already in flight, so this request folded into it.
    AlreadyRunning,
    /// No rendezvous server is configured; there is nothing to poll.
    NoServerConfigured,
    /// No receiver service is running, or it has stopped.
    ReceiverNotRunning,
}

/// Run the receiver's confirm-or-rotate poll against the discovery server now
/// instead of waiting for the next maintenance tick.
///
/// Use this, not [`ensure_receiver_registration`], for anything the user did
/// not explicitly ask for. That one mints a fresh code every time; this one
/// keeps a code the server still vouches for, so it is safe to fire on, say,
/// returning to the app — it cannot invalidate a code already shared.
///
/// Returns as soon as the poll is *started*, so it does not block the caller
/// for the length of a request on a dead network. Deliberately does not
/// cold-start a receiver: with nothing running there is nothing to re-confirm.
pub fn poll_receiver_registration() -> ReceiverPollStart {
    RUNTIME.block_on(async move {
        let Some(service) = current_service() else {
            return ReceiverPollStart::ReceiverNotRunning;
        };
        match service.poll_registration().await {
            Ok(RegistrationPollStart::Started) => ReceiverPollStart::Started,
            Ok(RegistrationPollStart::AlreadyRunning) => ReceiverPollStart::AlreadyRunning,
            Ok(RegistrationPollStart::NoServerConfigured) => ReceiverPollStart::NoServerConfigured,
            // The actor stopped between the lookup above and the send.
            Err(_) => ReceiverPollStart::ReceiverNotRunning,
        }
    })
}

/// Rebinds the receiver to the current network and re-confirms its pairing code.
///
/// netwatch has no route monitor on Android, so iroh only learns about a change
/// of network when told.
#[cfg(target_os = "android")]
pub(crate) fn notify_network_changed() {
    let Some(service) = current_service() else {
        return;
    };
    RUNTIME.spawn(async move {
        service.endpoint().network_change().await;
        let _ = service.poll_registration().await;
    });
}

#[cfg(target_os = "android")]
static ENGINE_RUNNING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Called before a new Flutter engine starts Dart.
#[cfg(target_os = "android")]
pub(crate) fn engine_starting() {
    ENGINE_RUNNING.store(true, std::sync::atomic::Ordering::SeqCst);
}

/// Takes this device off the network once no Dart is left to answer offers.
///
/// The process outlives the Flutter engine, and a receiver left running in it
/// would keep accepting senders who then wait for an answer that cannot come.
#[cfg(target_os = "android")]
pub(crate) fn stop_receiver() {
    ENGINE_RUNNING.store(false, std::sync::atomic::Ordering::SeqCst);
    // Taken here rather than in the task, so a relaunch cannot pick up the
    // service that is about to stop.
    let take = || {
        RECEIVER_STATE
            .lock()
            .ok()
            .and_then(|mut guard| guard.take())
    };
    let state = take();
    RUNTIME.spawn(async move {
        let _guard = RECEIVER_SERVICE_LOCK.lock().await;
        // The service may still have been starting above. By now it has, unless
        // a relaunch already wants it.
        let state = state.or_else(|| {
            if ENGINE_RUNNING.load(std::sync::atomic::Ordering::SeqCst) {
                None
            } else {
                take()
            }
        });
        let Some(state) = state else {
            return;
        };
        if let Some(task) = state.updates_task {
            task.abort();
        }
        if let Some(task) = state.pairing_task {
            task.abort();
        }
        let _ = state.service.shutdown().await;
    });
}

pub fn set_receiver_discoverable(
    enabled: bool,
) -> Result<(), crate::api::error::UserFacingErrorData> {
    set_discoverable(enabled)
}

pub fn start_receiver_transfer_listener(
    server_url: Option<String>,
    download_root: String,
    device_name: String,
    device_type: String,
    updates: StreamSink<ReceiverTransferEvent>,
) -> Result<(), crate::api::error::UserFacingErrorData> {
    if ENABLE_DEMO_HELLO_PROTOCOL {
        std::env::set_var("WISP_DEMO_HELLO", "1");
        println!("[bridge/receive] demo hello protocol enabled");
    }

    RUNTIME.block_on(async move {
        let config = BridgeReceiverConfig {
            device_name,
            device_type,
            download_root: PathBuf::from(download_root),
            server_url: server_url.clone(),
            conflict_policy: ConflictPolicy::Rename,
        };
        let service = ensure_receiver_service(config.clone()).await.map_err(|e| {
            internal_user_facing_error("Couldn't start receiver service for incoming transfers", e)
        })?;
        // Enable LAN advertising before rendezvous registration — see the
        // matching note in `watch_receiver_pairing`. Offline, registration can
        // stall and would otherwise starve the SetDiscoverable that makes this
        // device reachable over the cable / isolated LAN.
        service.set_discoverable(true).await.map_err(|e| {
            internal_user_facing_error(
                "Couldn't enable receiver discovery for incoming transfers",
                e.to_string(),
            )
        })?;
        if let Some(server_url) = config.server_url.clone() {
            if let Err(error) = service.ensure_registered(Some(server_url)).await {
                println!(
                    "[bridge] receiver transfer listener registration unavailable: {}",
                    error
                );
            }
        }

        replace_updates_task(config, service, updates);
        Ok(())
    })
}

/// One destination the platform opened for an incoming file.
#[derive(Debug, Clone)]
pub struct ReceiveDestinationData {
    /// The file's path within the transfer, as the offer listed it.
    pub transfer_path: String,
    /// A `/proc/self/fd/<n>` path opened for writing. It must stay open until
    /// the transfer finishes: the receiver reopens it as it writes.
    pub fd_path: String,
}

/// Accepts or declines the pending offer.
///
/// `destinations` maps a transfer path to a `/proc/self/fd/<n>` path the
/// platform has opened for writing. Android fills it in: scoped storage gives
/// the app nowhere writable in the user's Downloads, so the platform creates
/// each file in MediaStore up front and the receiver writes straight into it,
/// instead of staging the transfer in the app cache and copying it over
/// afterwards. Everywhere else it is empty and the receiver picks destinations
/// under its own output directory.
pub fn respond_to_receiver_offer(
    accept: bool,
    destinations: Vec<ReceiveDestinationData>,
) -> Result<(), crate::api::error::UserFacingErrorData> {
    RUNTIME.block_on(async move {
        let Some(service) = current_service() else {
            return Err(internal_user_facing_error(
                "Can't respond to offer — receiver not running",
                "The receiver service stopped before you accepted or declined. Reopen the Receive tab to restart it.",
            ));
        };
        let action_label = if accept { "accept" } else { "decline" };
        service
            .respond_to_offer(if accept {
                OfferDecision::Accept(AcceptedDestinations {
                    descriptors: destinations
                        .into_iter()
                        .map(|d| (d.transfer_path, std::path::PathBuf::from(d.fd_path)))
                        .collect(),
                })
            } else {
                OfferDecision::Decline
            })
            .await
            .map_err(|e| internal_user_facing_error(
                format!("Couldn't {action_label} incoming transfer"),
                e.to_string(),
            ))
    })
}

pub fn cancel_receiver_transfer() -> Result<(), crate::api::error::UserFacingErrorData> {
    RUNTIME.block_on(async move {
        let Some(service) = current_service() else {
            return Err(internal_user_facing_error(
                "Can't cancel — receiver not running",
                "The receiver service stopped, so there's nothing to cancel.",
            ));
        };
        service.cancel_transfer().await.map_err(|e| {
            internal_user_facing_error("Couldn't cancel incoming transfer", e.to_string())
        })
    })
}

pub(crate) async fn scan_nearby_with_receiver(
    timeout_secs: u64,
) -> Result<Vec<crate::api::lan::NearbyReceiverInfo>, crate::api::error::UserFacingErrorData> {
    println!(
        "[bridge] scanning nearby receivers (timeout={}s)",
        timeout_secs
    );
    let service = match current_service() {
        Some(service) => service,
        None => {
            println!("[bridge] starting temporary receiver service for scan");
            let temp = ReceiverService::start(ReceiverConfig {
                device_name: String::new(),
                device_type: "laptop".to_owned(),
                download_root: PathBuf::from("."),
                conflict_policy: ConflictPolicy::Rename,
                secret_key: app_identity::current_secret_key(),
            })
            .await
            .map_err(|e| {
                internal_user_facing_error(
                    "Couldn't start temporary receiver for nearby scan",
                    e.to_string(),
                )
            })?;
            let receivers = temp.scan_nearby(timeout_secs).await.map_err(|e| {
                internal_user_facing_error("Couldn't scan for nearby devices", e.to_string())
            })?;
            println!("[bridge] scan found {} receivers", receivers.len());
            for r in &receivers {
                println!(
                    "[bridge]   - found receiver: name='{}' label='{}' code='{}'",
                    r.fullname, r.label, r.code
                );
            }
            let _ = temp.shutdown().await;
            return Ok(receivers
                .into_iter()
                .map(crate::api::lan::map_nearby_receiver)
                .collect());
        }
    };

    let receivers = service.scan_nearby(timeout_secs).await.map_err(|e| {
        internal_user_facing_error("Couldn't scan for nearby devices", e.to_string())
    })?;

    println!("[bridge] scan found {} receivers", receivers.len());
    for r in &receivers {
        println!(
            "[bridge]   - found receiver: name='{}' label='{}' code='{}'",
            r.fullname, r.label, r.code
        );
    }

    Ok(receivers
        .into_iter()
        .map(crate::api::lan::map_nearby_receiver)
        .collect())
}

async fn ensure_receiver_service(
    config: BridgeReceiverConfig,
) -> Result<Arc<ReceiverService>, String> {
    let _lock = RECEIVER_SERVICE_LOCK.lock().await;

    if let Some(service) = existing_service_for_config(&config) {
        return Ok(service);
    }

    println!(
        "[bridge] creating new receiver service: device_name='{}' device_type='{}'",
        config.device_name, config.device_type
    );

    let old_state = {
        let mut guard = RECEIVER_STATE
            .lock()
            .map_err(|_| "receiver bridge mutex poisoned".to_owned())?;
        guard.take()
    };

    if let Some(old_state) = old_state {
        if let Some(task) = old_state.updates_task {
            task.abort();
        }
        if let Some(task) = old_state.pairing_task {
            task.abort();
        }
        let _ = old_state.service.shutdown().await;
    }

    let service = Arc::new(
        ReceiverService::start(ReceiverConfig {
            device_name: config.device_name.clone(),
            device_type: config.device_type.clone(),
            download_root: config.download_root.clone(),
            conflict_policy: config.conflict_policy,
            secret_key: app_identity::current_secret_key(),
        })
        .await
        .map_err(|e| format!("{e:#}"))?,
    );

    println!("[bridge] receiver service started");

    let mut guard = RECEIVER_STATE
        .lock()
        .map_err(|_| "receiver bridge mutex poisoned".to_owned())?;
    *guard = Some(BridgeReceiverState {
        config,
        service: service.clone(),
        updates_task: None,
        pairing_task: None,
    });
    Ok(service)
}

fn replace_updates_task(
    config: BridgeReceiverConfig,
    service: Arc<ReceiverService>,
    updates: StreamSink<ReceiverTransferEvent>,
) {
    // Subscribe before reading the current offer: the subscription only carries
    // what is sent from here on, and the service has been accepting senders
    // since it started — before this listener existed, and before the
    // registration awaited on the way here. An offer that landed in between
    // reaches the UI only through this replay.
    let mut event_rx = service.subscribe_events();
    let replayed = service.current_offer().map(map_event);
    let task = RUNTIME.spawn(async move {
        let mut last_event: Option<ReceiverTransferEvent> = None;
        if let Some(event) = replayed {
            // tracing, not println!: Android sends stdout to /dev/null, so
            // only this reaches logcat (tag `wisp`).
            tracing::info!(phase = ?event.phase, "replaying in-progress offer to new listener");
            last_event = Some(event.clone());
            let _ = updates.add(event);
        }
        loop {
            match event_rx.recv().await {
                Ok(AppReceiverEvent::OfferUpdated(event)) => {
                    let mapped = map_event(event);
                    if matches!(
                        mapped.phase,
                        ReceiverTransferPhase::Completed
                            | ReceiverTransferPhase::Cancelled
                            | ReceiverTransferPhase::Failed
                            | ReceiverTransferPhase::Declined
                    ) {
                        last_event = None;
                    } else {
                        last_event = Some(mapped.clone());
                    }
                    let _ = updates.add(mapped);
                }
                Ok(AppReceiverEvent::ConnectionPathChanged {
                    offer_id: _,
                    connection_path,
                }) => {
                    if let Some(cached) = last_event.as_mut() {
                        cached.connection_path = Some(map_connection_path(connection_path));
                        let _ = updates.add(cached.clone());
                    }
                }
                Ok(AppReceiverEvent::Shutdown) => break,
                Ok(AppReceiverEvent::RegistrationUpdated(_))
                | Ok(AppReceiverEvent::SetupCompleted(_))
                | Ok(AppReceiverEvent::DiscoverabilityChanged { .. }) => {}
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
            }
        }
    });

    if let Ok(mut guard) = RECEIVER_STATE.lock() {
        if let Some(state) = guard.as_mut() {
            if state.config == config && Arc::ptr_eq(&state.service, &service) {
                if let Some(old_task) = state.updates_task.replace(task) {
                    old_task.abort();
                }
            }
        }
    }
}

fn replace_pairing_task(
    config: BridgeReceiverConfig,
    service: Arc<ReceiverService>,
    updates: StreamSink<ReceiverPairingState>,
) {
    let mut pairing_rx = service.subscribe_pairing_code();
    let task = RUNTIME.spawn(async move {
        let _ = updates.add(map_pairing_state(&pairing_rx.borrow().clone()));
        loop {
            if pairing_rx.changed().await.is_err() {
                break;
            }
            let _ = updates.add(map_pairing_state(&pairing_rx.borrow().clone()));
        }
    });

    if let Ok(mut guard) = RECEIVER_STATE.lock() {
        if let Some(state) = guard.as_mut() {
            if state.config == config && Arc::ptr_eq(&state.service, &service) {
                if let Some(old_task) = state.pairing_task.replace(task) {
                    old_task.abort();
                }
            }
        }
    }
}

fn existing_service_for_config(config: &BridgeReceiverConfig) -> Option<Arc<ReceiverService>> {
    let guard = RECEIVER_STATE.lock().ok()?;
    let state = guard.as_ref()?;
    (state.config == *config).then(|| state.service.clone())
}

fn current_service() -> Option<Arc<ReceiverService>> {
    RECEIVER_STATE
        .lock()
        .ok()
        .and_then(|guard| guard.as_ref().map(|state| state.service.clone()))
}

/// Used by the sender bridge to share the long-lived receiver endpoint
/// instead of binding a second iroh instance with the same secret key
/// (which would race with the receiver for the relay slot).
pub(crate) fn current_service_endpoint() -> Option<iroh::Endpoint> {
    current_service().map(|service| service.endpoint())
}

fn set_discoverable(enabled: bool) -> Result<(), crate::api::error::UserFacingErrorData> {
    println!("[bridge] setting discoverable: {}", enabled);
    RUNTIME.block_on(async move {
        let Some(service) = current_service() else {
            println!("[bridge] WARNING: set_discoverable called but no service running");
            return Ok(());
        };
        service.set_discoverable(enabled).await.map_err(|e| {
            internal_user_facing_error(
                if enabled {
                    "Couldn't make receiver discoverable on LAN"
                } else {
                    "Couldn't stop receiver LAN advertising"
                },
                e.to_string(),
            )
        })
    })
}

fn pairing_registration(state: &PairingCodeState) -> Option<AppReceiverRegistration> {
    match state {
        PairingCodeState::Unavailable => None,
        PairingCodeState::Active(registration) | PairingCodeState::Stale(registration) => {
            Some(registration.clone())
        }
    }
}

fn map_registration(value: AppReceiverRegistration) -> ReceiverRegistration {
    ReceiverRegistration {
        code: value.code,
        expires_at: value.expires_at,
    }
}

fn map_pairing_state(state: &PairingCodeState) -> ReceiverPairingState {
    match state {
        PairingCodeState::Unavailable => ReceiverPairingState {
            code: None,
            expires_at: None,
            stale: false,
        },
        PairingCodeState::Active(registration) => ReceiverPairingState {
            code: Some(registration.code.clone()),
            expires_at: Some(registration.expires_at.clone()),
            stale: false,
        },
        PairingCodeState::Stale(registration) => ReceiverPairingState {
            code: Some(registration.code.clone()),
            expires_at: Some(registration.expires_at.clone()),
            stale: true,
        },
    }
}

fn map_event(event: AppReceiverOfferEvent) -> ReceiverTransferEvent {
    ReceiverTransferEvent {
        phase: match event.phase {
            AppReceiverOfferPhase::Connecting => ReceiverTransferPhase::Connecting,
            AppReceiverOfferPhase::OfferReady => ReceiverTransferPhase::OfferReady,
            AppReceiverOfferPhase::Receiving => ReceiverTransferPhase::Receiving,
            AppReceiverOfferPhase::Completed => ReceiverTransferPhase::Completed,
            AppReceiverOfferPhase::Cancelled => ReceiverTransferPhase::Cancelled,
            AppReceiverOfferPhase::Failed => ReceiverTransferPhase::Failed,
            AppReceiverOfferPhase::Declined => ReceiverTransferPhase::Declined,
        },
        sender_name: event.sender_name,
        sender_device_type: event.sender_device_type,
        sender_web: event.sender_web,
        sender_ephemeral: event.sender_ephemeral,
        destination_label: event.destination_label,
        save_root_label: event.save_root_label,
        status_message: event.status_message,
        item_count: event.item_count,
        total_size_bytes: event.total_size_bytes,
        bytes_received: event.bytes_received,
        plan: event.plan.map(map_plan),
        snapshot: event.snapshot.map(map_snapshot),
        total_size_label: event.total_size_label,
        files: event.files.into_iter().map(map_file_row).collect(),
        inline_text: event.inline_text,
        connection_path: event.connection_path.map(map_connection_path),
        sender_endpoint_id: event.sender_endpoint_id,
        sender_ticket: event.sender_ticket,
        error: map_optional_user_facing_error(event.error),
        collection_hash: event.collection_hash,
    }
}

fn map_connection_path(path: AppConnectionPath) -> ReceiverConnectionPath {
    ReceiverConnectionPath {
        kind: path.label().to_owned(),
        relay_url: path.relay_url,
        direct_addr: path.direct_addr,
    }
}

fn map_snapshot(snapshot: TransferSnapshot) -> TransferSnapshotData {
    TransferSnapshotData {
        session_id: snapshot.session_id,
        phase: map_phase(snapshot.phase),
        total_files: snapshot.total_files,
        completed_files: snapshot.completed_files,
        total_bytes: snapshot.total_bytes,
        bytes_transferred: snapshot.bytes_transferred,
        active_file_id: snapshot.active_file_id,
        active_file_bytes: snapshot.active_file_bytes,
        bytes_per_sec: snapshot.bytes_per_sec,
        eta_seconds: snapshot.eta_seconds,
    }
}

fn map_phase(phase: TransferPhase) -> TransferPhaseData {
    match phase {
        TransferPhase::Connecting => TransferPhaseData::Connecting,
        TransferPhase::AwaitingAcceptance => TransferPhaseData::AwaitingAcceptance,
        TransferPhase::Transferring => TransferPhaseData::Transferring,
        TransferPhase::Finalizing => TransferPhaseData::Finalizing,
        TransferPhase::Completed => TransferPhaseData::Completed,
        TransferPhase::Cancelled => TransferPhaseData::Cancelled,
        TransferPhase::Failed => TransferPhaseData::Failed,
    }
}

fn map_file_row(row: AppReceiverOfferFile) -> ReceiverTransferFile {
    ReceiverTransferFile {
        path: row.path,
        size: row.size,
    }
}

/// Write received inline text to a `.txt` in the receiver's download folder
/// (the same root file transfers land in) and return the saved path.  Powers
/// the offer card's "Save as .txt" action — the text never went through the
/// blob pipeline, so the receiver writes it locally on demand.
pub fn save_text_file(
    suggested_name: String,
    contents: String,
) -> Result<String, crate::api::error::UserFacingErrorData> {
    let download_root = {
        let guard = RECEIVER_STATE.lock().map_err(|_| {
            internal_user_facing_error(
                "Couldn't save text — receiver state unavailable",
                "The receiver bridge mutex was poisoned by a panic. Restart Wisp to recover.",
            )
        })?;
        guard
            .as_ref()
            .map(|state| state.config.download_root.clone())
    };
    let download_root = download_root.ok_or_else(|| {
        internal_user_facing_error(
            "Couldn't save text — receiver not running",
            "Open the Receive tab so the download folder is known, then try saving again.",
        )
    })?;

    RUNTIME.block_on(async move {
        let _ = tokio::fs::create_dir_all(&download_root).await;
        let file_name = sanitize_text_file_name(&suggested_name);
        let target = unique_text_path(&download_root, &file_name).await;
        tokio::fs::write(&target, contents.as_bytes())
            .await
            .map_err(|e| internal_user_facing_error("Couldn't save text file", e.to_string()))?;
        Ok(target.to_string_lossy().into_owned())
    })
}

/// Reduce a user/suggested name to a safe single-segment `*.txt` file name.
fn sanitize_text_file_name(suggested: &str) -> String {
    let stem: String = suggested
        .trim()
        .chars()
        .map(|c| match c {
            '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|' | '\0' => '_',
            c if c.is_control() => '_',
            c => c,
        })
        .collect();
    let stem = stem.trim_matches(['.', ' ']).to_owned();
    let stem = if stem.is_empty() {
        "shared-text".to_owned()
    } else {
        stem
    };
    if stem.to_ascii_lowercase().ends_with(".txt") {
        stem
    } else {
        format!("{stem}.txt")
    }
}

/// Append " (n)" before the extension until the path is free, so saving twice
/// doesn't clobber an earlier file.
async fn unique_text_path(dir: &std::path::Path, file_name: &str) -> PathBuf {
    let candidate = dir.join(file_name);
    if tokio::fs::metadata(&candidate).await.is_err() {
        return candidate;
    }
    let (stem, ext) = match file_name.rsplit_once('.') {
        Some((stem, ext)) => (stem.to_owned(), format!(".{ext}")),
        None => (file_name.to_owned(), String::new()),
    };
    let mut n = 1;
    loop {
        let candidate = dir.join(format!("{stem} ({n}){ext}"));
        if tokio::fs::metadata(&candidate).await.is_err() {
            return candidate;
        }
        n += 1;
    }
}
