use std::path::PathBuf;
use std::time::Duration;

use iroh::SecretKey;
use tokio::sync::{broadcast, oneshot, watch};

use crate::error::{AppError, AppResult};

use super::actor::{ReceiverCommand, registration_backoff_ticks};
use super::runtime::{
    OfferResolution, ReceiverRuntime, RegistrationCommandKind, RegistrationOutcome,
    registration_needs_refresh, should_advertise,
};
use super::session::ReceiverRun;
use super::{
    OfferDecision, PairingCodeState, ReceiverEvent, ReceiverLifecycle, ReceiverRegistration,
    ReceiverService,
};
use crate::types::{
    ConflictPolicy, ReceiverConfig, ReceiverOfferEvent, ReceiverOfferPhase, RegistrationPollStart,
};

fn test_config() -> ReceiverConfig {
    ReceiverConfig {
        device_name: "Test Receiver".to_owned(),
        device_type: "laptop".to_owned(),
        download_root: PathBuf::from("downloads"),
        conflict_policy: ConflictPolicy::Reject,
        secret_key: SecretKey::from_bytes(&rand::random()),
    }
}

async fn try_start_service() -> AppResult<Option<ReceiverService>> {
    match ReceiverService::start(test_config()).await {
        Ok(service) => Ok(Some(service)),
        Err(error) if bind_unavailable(&error) => Ok(None),
        Err(error) => Err(error),
    }
}

async fn try_bind_endpoint() -> AppResult<Option<iroh::Endpoint>> {
    match iroh::Endpoint::builder(iroh::endpoint::presets::N0)
        .secret_key(SecretKey::from_bytes(&rand::random()))
        .bind()
        .await
    {
        Ok(endpoint) => Ok(Some(endpoint)),
        Err(error) => {
            let error = AppError::BindingFailed {
                context: error.to_string(),
            };
            if bind_unavailable(&error) {
                Ok(None)
            } else {
                Err(error)
            }
        }
    }
}

fn bind_unavailable(error: &AppError) -> bool {
    let chain = format!("{error:#}");
    chain.contains("Failed to bind sockets") || chain.contains("Operation not permitted")
}

#[tokio::test]
async fn service_starts_with_unavailable_pairing_code() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };
    assert_eq!(service.pairing_code(), PairingCodeState::Unavailable);
    assert_eq!(service.snapshot().lifecycle, ReceiverLifecycle::Ready);
    service.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn respond_to_offer_fails_without_pending_offer() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };
    let error = service
        .respond_to_offer(OfferDecision::Accept(Default::default()))
        .await
        .unwrap_err();
    assert!(matches!(error, AppError::NoPendingOffer));
    service.shutdown().await?;
    Ok(())
}

/// The actor is the only task that can put an incoming offer on screen, so a
/// registration that stalls must not take it down with it.
///
/// A phone that switches Wi-Fi to mobile data mid-POST orphans the socket
/// without failing it. While that ran on the actor, every other request
/// queued behind it: the core still accepted an incoming offer and
/// acknowledged it, so the sender sat in "waiting for confirmation" while the
/// receiver showed nothing at all.
#[tokio::test]
async fn a_stalled_registration_leaves_the_actor_answering() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };

    // Accepts the connection and then says nothing for as long as the test
    // holds it — the shape a half-dead network leaves behind.
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind the black hole");
    let addr = listener.local_addr().expect("black hole address");
    let _black_hole = tokio::spawn(async move {
        let mut held = Vec::new();
        while let Ok((stream, _)) = listener.accept().await {
            held.push(stream);
        }
    });

    let registration = service.ensure_registered(Some(format!("http://{addr}")));
    tokio::pin!(registration);
    tokio::select! {
        result = &mut registration => panic!("the black hole answered: {result:?}"),
        _ = tokio::time::sleep(Duration::from_millis(100)) => {}
    }

    let answered = tokio::time::timeout(
        Duration::from_secs(2),
        service.respond_to_offer(OfferDecision::Decline),
    )
    .await;
    assert!(
        answered.is_ok(),
        "the actor queued other work behind a stalled registration",
    );
    assert!(matches!(
        answered.expect("answered in time").unwrap_err(),
        AppError::NoPendingOffer
    ));

    service.shutdown().await?;
    Ok(())
}

#[test]
fn registration_refreshes_when_expired() {
    let registration = ReceiverRegistration {
        code: "ABC123".to_owned(),
        expires_at: "2000-01-01T00:00:00Z".to_owned(),
    };
    assert!(registration_needs_refresh(&registration));
}

#[test]
fn registration_stays_valid_when_future_expiry_parses() {
    let registration = ReceiverRegistration {
        code: "ABC123".to_owned(),
        expires_at: "2999-01-01T00:00:00Z".to_owned(),
    };
    assert!(!registration_needs_refresh(&registration));
}

#[test]
fn discoverability_only_requires_opt_in() {
    assert!(should_advertise(true, false));
    assert!(!should_advertise(false, true));
    assert!(should_advertise(true, true));
}

#[tokio::test]
async fn stale_offer_updates_are_ignored() -> AppResult<()> {
    let Some(endpoint) = try_bind_endpoint().await? else {
        return Ok(());
    };
    let mut runtime = ReceiverRuntime::new_for_test(test_config(), endpoint);

    let (tx, _rx) = oneshot::channel::<OfferResolution>();
    let (cancel_tx, _cancel_rx) = watch::channel(false);
    let run = ReceiverRun {
        offer_id: 7,
        decision_tx: tx,
        cancel_tx,
    };
    assert!(runtime.handle_offer_prepared(run));
    assert!(!runtime.handle_offer_progress(8));
    assert!(!runtime.handle_offer_finished(8));
    Ok(())
}

#[tokio::test]
async fn busy_runtime_rejects_second_offer() -> AppResult<()> {
    let Some(endpoint) = try_bind_endpoint().await? else {
        return Ok(());
    };
    let mut runtime = ReceiverRuntime::new_for_test(test_config(), endpoint);

    let (tx1, _rx1) = oneshot::channel::<OfferResolution>();
    let (tx2, rx2) = oneshot::channel::<OfferResolution>();
    let (cancel_tx1, _cancel_rx1) = watch::channel(false);
    let (cancel_tx2, _cancel_rx2) = watch::channel(false);
    assert!(runtime.handle_offer_prepared(ReceiverRun {
        offer_id: 1,
        decision_tx: tx1,
        cancel_tx: cancel_tx1,
    }));
    assert!(!runtime.handle_offer_prepared(ReceiverRun {
        offer_id: 2,
        decision_tx: tx2,
        cancel_tx: cancel_tx2,
    }));
    assert!(matches!(rx2.await.unwrap(), OfferResolution::Decline));
    Ok(())
}

#[tokio::test]
async fn no_registration_job_without_a_server_url() -> AppResult<()> {
    let Some(endpoint) = try_bind_endpoint().await? else {
        return Ok(());
    };
    let runtime = ReceiverRuntime::new_for_test(test_config(), endpoint);

    assert!(
        runtime.registration_job().is_none(),
        "there is nothing to maintain without a rendezvous server"
    );
    assert!(
        runtime.forced_registration_job().is_none(),
        "a post-transfer rotation has nothing to rotate either"
    );
    Ok(())
}

#[test]
fn the_registration_backoff_doubles_and_settles_at_two_minutes() {
    // Ticks are 15s apart, so 8 ticks is the two-minute ceiling: long enough
    // to stop hammering a network that cannot register, short enough that a
    // network coming back is noticed promptly — the attempt is the only thing
    // that notices.
    assert_eq!(registration_backoff_ticks(0), 0);
    assert_eq!(registration_backoff_ticks(1), 1);
    assert_eq!(registration_backoff_ticks(2), 2);
    assert_eq!(registration_backoff_ticks(4), 8);
    assert_eq!(registration_backoff_ticks(6), 8);
    assert_eq!(registration_backoff_ticks(u32::MAX), 8);
}

/// One failed poll is a blip and must leave the screen alone. A second in a
/// row means the code the badge is vouching for can no longer be confirmed,
/// and saying "Ready" at that point is a guess dressed as a fact.
#[tokio::test]
async fn a_second_unreachable_poll_stops_vouching_for_the_code() -> AppResult<()> {
    let Some(endpoint) = try_bind_endpoint().await? else {
        return Ok(());
    };
    let mut runtime = ReceiverRuntime::new_for_test(test_config(), endpoint);

    let registration = ReceiverRegistration {
        code: "ABC123".to_owned(),
        expires_at: "2999-01-01T00:00:00Z".to_owned(),
    };
    runtime.set_server_url_for_test(Some(
        "http://127.0.0.1:1/__unreachable_test_host__".to_owned(),
    ));
    runtime.set_registration_for_test(Some(registration.clone()));

    let (pairing_tx, mut pairing_rx) = watch::channel(PairingCodeState::Unavailable);
    let (event_tx, _event_rx) = broadcast::channel::<ReceiverEvent>(8);
    pairing_rx.borrow_and_update();

    let first = runtime
        .registration_job()
        .expect("a server url is configured")
        .run()
        .await;
    assert!(
        !runtime
            .apply_registration_outcome(first, 0, &pairing_tx, &event_tx)
            .await
    );
    assert!(
        !pairing_rx.has_changed().unwrap(),
        "one unreachable poll must not move the badge",
    );

    let second = runtime
        .registration_job()
        .expect("a server url is configured")
        .run()
        .await;
    assert!(
        !runtime
            .apply_registration_outcome(second, 1, &pairing_tx, &event_tx)
            .await
    );
    assert!(pairing_rx.has_changed().unwrap(), "a run of them must",);
    assert_eq!(
        *pairing_rx.borrow_and_update(),
        PairingCodeState::Stale(registration),
        "the code stays on screen for context, flagged rather than claimed",
    );
    Ok(())
}

/// A tap on Refresh that reached nothing has proved nothing, so it must not
/// hand the badge back its green light.
///
/// Nor may it answer "Unavailable": the code is still on screen, and the UI
/// keeps a code it can see over an event that claims there is none — which is
/// how three taps in airplane mode each came back Ready.
#[tokio::test]
async fn a_refresh_that_reached_nothing_stops_vouching_for_the_code() -> AppResult<()> {
    let Some(endpoint) = try_bind_endpoint().await? else {
        return Ok(());
    };
    let mut runtime = ReceiverRuntime::new_for_test(test_config(), endpoint);

    let registration = ReceiverRegistration {
        code: "ABC123".to_owned(),
        expires_at: "2999-01-01T00:00:00Z".to_owned(),
    };
    runtime.set_registration_for_test(Some(registration.clone()));

    let (pairing_tx, mut pairing_rx) =
        watch::channel(PairingCodeState::Active(registration.clone()));
    let (event_tx, _event_rx) = broadcast::channel::<ReceiverEvent>(8);
    pairing_rx.borrow_and_update();

    let result = runtime
        .finish_registration_command(
            RegistrationCommandKind::EnsureRegistered,
            false,
            Err(AppError::Internal {
                message: "registration ticket timed out (offline / no relay)".to_owned(),
            }),
            &pairing_tx,
            &event_tx,
        )
        .await;

    assert!(
        result.is_err(),
        "the caller still learns the refresh failed"
    );
    assert_eq!(
        *pairing_rx.borrow_and_update(),
        PairingCodeState::Stale(registration),
        "the code stays on screen, flagged rather than claimed",
    );
    Ok(())
}

/// With nothing registered there is no code to flag, and an empty slot is
/// exactly what Unavailable is for.
#[tokio::test]
async fn a_first_setup_that_fails_has_no_code_to_flag() -> AppResult<()> {
    let Some(endpoint) = try_bind_endpoint().await? else {
        return Ok(());
    };
    let mut runtime = ReceiverRuntime::new_for_test(test_config(), endpoint);

    let (pairing_tx, mut pairing_rx) = watch::channel(PairingCodeState::Unavailable);
    let (event_tx, _event_rx) = broadcast::channel::<ReceiverEvent>(8);
    pairing_rx.borrow_and_update();

    let result = runtime
        .finish_registration_command(
            RegistrationCommandKind::Setup,
            false,
            Err(AppError::Internal {
                message: "registration ticket timed out (offline / no relay)".to_owned(),
            }),
            &pairing_tx,
            &event_tx,
        )
        .await;

    assert!(result.is_err());
    assert_eq!(
        *pairing_rx.borrow_and_update(),
        PairingCodeState::Unavailable,
    );
    Ok(())
}

#[tokio::test]
async fn a_fresh_code_survives_a_maintenance_pass() -> AppResult<()> {
    // Regression for the "code rotates while sender still connecting" bug.
    //
    // Setup: receiver has a registration whose TTL has NOT expired.  A
    // maintenance pass polls `pair_status` and only rotates on a definite 404
    // — the code the user is reading must not change underneath a sender that
    // is still connecting, least of all because one poll failed.
    //
    // Setting a bogus server URL is deliberate: the poll cannot reach it, and
    // a failed poll must leave everything exactly as it was. If the buggy
    // code path resurfaces, the test fails by sending a rotation event.
    let Some(endpoint) = try_bind_endpoint().await? else {
        return Ok(());
    };
    let mut runtime = ReceiverRuntime::new_for_test(test_config(), endpoint);

    let registration = ReceiverRegistration {
        code: "ABC123".to_owned(),
        expires_at: "2999-01-01T00:00:00Z".to_owned(),
    };
    runtime.set_server_url_for_test(Some(
        "http://127.0.0.1:1/__unreachable_test_host__".to_owned(),
    ));
    runtime.set_registration_for_test(Some(registration.clone()));

    let (pairing_tx, mut pairing_rx) = watch::channel(PairingCodeState::Unavailable);
    let (event_tx, mut event_rx) = broadcast::channel::<ReceiverEvent>(8);
    pairing_rx.borrow_and_update();

    let outcome = runtime
        .registration_job()
        .expect("a server url is configured")
        .run()
        .await;
    assert_eq!(
        outcome,
        RegistrationOutcome::Unreachable,
        "a server that cannot be reached is not a server that said yes"
    );
    assert!(
        !runtime
            .apply_registration_outcome(outcome, 0, &pairing_tx, &event_tx)
            .await,
        "an unreachable server is a failed attempt, so the backoff applies"
    );

    assert_eq!(
        runtime.registration_for_test(),
        Some(&registration),
        "registration must stay intact while TTL is in the future, even if the \
         sender has already claimed the code (server would return 404 on pair_status)"
    );
    assert!(
        !pairing_rx.has_changed().unwrap(),
        "no PairingCodeState update should be emitted when the existing \
         registration is still fresh"
    );
    assert!(
        matches!(
            event_rx.try_recv(),
            Err(broadcast::error::TryRecvError::Empty)
        ),
        "no RegistrationUpdated event should be emitted when the existing \
         registration is still fresh"
    );
    Ok(())
}

/// A dead port: the attempt fails at once, which is all these tests need
/// from it — the URL is recorded on the runtime either way.
const UNREACHABLE_SERVER: &str = "http://127.0.0.1:1/__unreachable_test_host__";

#[tokio::test]
async fn polling_without_a_server_has_nothing_to_poll() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };

    assert_eq!(
        service.poll_registration().await?,
        RegistrationPollStart::NoServerConfigured,
        "a receiver with no rendezvous server must not claim it started one",
    );

    service.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn polling_starts_a_job_once_a_server_is_known() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };

    // Fails immediately; we only want the server URL left on the runtime.
    let _ = service
        .ensure_registered(Some(UNREACHABLE_SERVER.to_owned()))
        .await;

    assert_eq!(
        service.poll_registration().await?,
        RegistrationPollStart::Started,
    );

    service.shutdown().await?;
    Ok(())
}

/// The guard that makes this safe to fire from something as ordinary as
/// switching back to the app: on a network where every attempt hangs for the
/// full timeout, repeated triggers must fold into the one already running
/// rather than stack sockets behind it.
#[tokio::test]
async fn a_poll_folds_into_the_attempt_already_running() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };

    // Accepts and then says nothing, so the registration stays in flight.
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind the black hole");
    let addr = listener.local_addr().expect("black hole address");
    let _black_hole = tokio::spawn(async move {
        let mut held = Vec::new();
        while let Ok((stream, _)) = listener.accept().await {
            held.push(stream);
        }
    });

    let registration = service.ensure_registered(Some(format!("http://{addr}")));
    tokio::pin!(registration);
    tokio::select! {
        result = &mut registration => panic!("the black hole answered: {result:?}"),
        _ = tokio::time::sleep(Duration::from_millis(100)) => {}
    }

    for _ in 0..3 {
        assert_eq!(
            service.poll_registration().await?,
            RegistrationPollStart::AlreadyRunning,
        );
    }

    service.shutdown().await?;
    Ok(())
}

fn offer_event(phase: ReceiverOfferPhase, sender: &str) -> ReceiverOfferEvent {
    ReceiverOfferEvent {
        phase,
        sender_name: sender.to_owned(),
        sender_device_type: "laptop".to_owned(),
        sender_web: false,
        sender_ephemeral: false,
        destination_label: sender.to_owned(),
        save_root_label: "Downloads".to_owned(),
        status_message: String::new(),
        item_count: 1,
        total_size_bytes: 5,
        bytes_received: 0,
        plan: None,
        snapshot: None,
        connection_path: None,
        sender_endpoint_id: None,
        sender_ticket: None,
        total_size_label: "5 B".to_owned(),
        files: Vec::new(),
        inline_text: Some("hello".to_owned()),
        error: None,
        collection_hash: (phase == ReceiverOfferPhase::OfferReady).then(|| "abc".to_owned()),
    }
}

/// Hands the actor an offer the way a session does, returning the receiving
/// end of its decision channel.
async fn prepare_offer(
    service: &ReceiverService,
    offer_id: u64,
    sender: &str,
) -> oneshot::Receiver<OfferResolution> {
    let (decision_tx, decision_rx) = oneshot::channel();
    let (cancel_tx, _cancel_rx) = watch::channel(false);
    service
        .cmd_tx
        .send(ReceiverCommand::OfferPrepared {
            run: ReceiverRun {
                offer_id,
                decision_tx,
                cancel_tx,
            },
            event: offer_event(ReceiverOfferPhase::OfferReady, sender),
        })
        .await
        .expect("actor is running");
    decision_rx
}

async fn finish_offer(service: &ReceiverService, offer_id: u64, phase: ReceiverOfferPhase) {
    service
        .cmd_tx
        .send(ReceiverCommand::OfferFinished {
            offer_id,
            final_event: offer_event(phase, "Laptop"),
        })
        .await
        .expect("actor is running");
}

/// Waits until the actor has worked through everything queued before it,
/// with a round trip that leaves the offer state alone.
async fn settle(service: &ReceiverService) {
    let _ = service.poll_registration().await;
}

/// A PC that sends while the phone's app is still starting reaches the
/// service before anything is listening for its events. The prompt must
/// still reach whoever attaches afterwards, or the PC waits on a decision
/// nobody can see.
#[tokio::test]
async fn an_offer_that_arrived_before_any_listener_is_still_offered() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };

    let _decision = prepare_offer(&service, 1, "Laptop").await;
    settle(&service).await;

    // The listener attaches only now, after the offer was broadcast.
    let offer = service.current_offer().expect("the offer is replayable");
    assert_eq!(offer.phase, ReceiverOfferPhase::OfferReady);
    assert_eq!(offer.sender_name, "Laptop");
    assert_eq!(offer.collection_hash.as_deref(), Some("abc"));

    service.shutdown().await?;
    Ok(())
}

#[tokio::test]
async fn an_answered_offer_is_not_offered_again() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };

    let decision = prepare_offer(&service, 1, "Laptop").await;
    service.respond_to_offer(OfferDecision::Decline).await?;
    assert!(matches!(decision.await, Ok(OfferResolution::Decline)));
    assert_eq!(
        service.current_offer(),
        None,
        "a declined offer must not come back on the next listener",
    );

    service.shutdown().await?;
    Ok(())
}

/// Between the accept and the first progress event, a replay must say the
/// transfer is under way rather than ask for the decision a second time.
#[tokio::test]
async fn an_accepted_offer_replays_as_receiving_until_it_finishes() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };

    let _decision = prepare_offer(&service, 1, "Laptop").await;
    service
        .respond_to_offer(OfferDecision::Accept(Default::default()))
        .await?;
    let offer = service.current_offer().expect("still in progress");
    assert_eq!(offer.phase, ReceiverOfferPhase::Receiving);
    assert_eq!(offer.collection_hash, None);

    finish_offer(&service, 1, ReceiverOfferPhase::Completed).await;
    settle(&service).await;
    assert_eq!(service.current_offer(), None);

    service.shutdown().await?;
    Ok(())
}

/// The core gives up on an unanswered offer after its decision timeout and
/// the session reports it finished; the replay has to let go with it.
#[tokio::test]
async fn an_offer_that_timed_out_is_not_offered_again() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };

    let _decision = prepare_offer(&service, 1, "Laptop").await;
    finish_offer(&service, 1, ReceiverOfferPhase::Failed).await;
    settle(&service).await;
    assert_eq!(service.current_offer(), None);

    service.shutdown().await?;
    Ok(())
}

/// Listeners follow one offer at a time, so the end of a turned-away one would
/// read as the end of the offer still waiting for an answer.
#[tokio::test]
async fn a_turned_away_offer_is_not_reported_while_another_is_pending() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };

    let _first = prepare_offer(&service, 1, "Laptop").await;
    settle(&service).await;
    let mut events = service.subscribe_events();
    let _second = prepare_offer(&service, 2, "Desktop").await;
    finish_offer(&service, 2, ReceiverOfferPhase::Declined).await;
    settle(&service).await;

    while let Ok(event) = events.try_recv() {
        assert!(
            !matches!(event, ReceiverEvent::OfferUpdated(_)),
            "unexpected {event:?}",
        );
    }

    service.shutdown().await?;
    Ok(())
}

/// A second sender is turned away while an offer is pending; it must not
/// take the first one's place in the replay.
#[tokio::test]
async fn a_turned_away_offer_does_not_replace_the_pending_one() -> AppResult<()> {
    let Some(service) = try_start_service().await? else {
        return Ok(());
    };

    let _first = prepare_offer(&service, 1, "Laptop").await;
    let second = prepare_offer(&service, 2, "Desktop").await;
    assert!(matches!(second.await, Ok(OfferResolution::Decline)));
    finish_offer(&service, 2, ReceiverOfferPhase::Declined).await;
    settle(&service).await;

    let offer = service
        .current_offer()
        .expect("the first offer is still pending");
    assert_eq!(offer.sender_name, "Laptop");

    service.shutdown().await?;
    Ok(())
}
