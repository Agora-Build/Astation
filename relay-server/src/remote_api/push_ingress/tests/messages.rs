use super::tasks::{now, vector_ingress, vector_log, vectors};
use super::*;
use crate::push_delivery::PushNotice;
use atem_client::{
    push::{
        astation_message_hint, AlertHint, AstationMessageHint, AstationMessagePlain, Hint, KeyHint, TaskHint,
        TaskHintKey, UnlockHint, Verifier,
    },
    session::host_work::WorkState,
};

pub(crate) const MESSAGE_HINT: &str = "99999999-9999-4999-8999-999999999999";
const NEXT_HINT: &str = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
pub(crate) const MESSAGE: &str = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";

impl Fixture {
    /// The `astation_message` hint of the message under `hint_id` to `device`, signed at `created`.
    pub(crate) fn astation_message(&self, hint_id: &str, device: &str, created: u64) -> SignedObject {
        let key = TaskHintKey::new(&self.log, "host-a", 1, hint_id);
        let plain = AstationMessagePlain {
            message_id: MESSAGE.into(),
            from_session: Some("ses-aaaaaaaaaaaa".into()),
            text: "The build is ready".into(),
        };
        let enc = self.keys.public_key(&self.enc_key).unwrap();
        astation_message_hint(&self.keys, &self.host_key, &key, created, created + 900_000, device, &enc, &plain)
            .unwrap()
    }
}

fn text(object: &SignedObject) -> String {
    object.to_json().to_string()
}

#[test]
fn astation_message_acks_and_sequences_follow_the_shared_vectors() {
    let (v, log, now) = (vectors(), vector_log(), now());
    let hints = v["astation_message"].as_array().unwrap();
    for (index, hint) in hints.iter().enumerate() {
        let mut state = PushState::default();
        let receipt = state.receive(&vector_ingress(&log, hint).unwrap(), &log, now).unwrap();
        assert_eq!(receipt["code"], "accepted");
        // A task hint's ack with this kind.
        assert_eq!(receipt["ack"], v["astation_message_acks"][index]);
        assert_eq!(receipt["ack"].as_object().unwrap().len(), 8);
    }
    for sequence in v["astation_message_sequences"].as_array().unwrap() {
        let mut state = PushState::default();
        for (step, index) in sequence["hints"].as_array().unwrap().iter().enumerate() {
            let hint = &hints[index.as_u64().unwrap() as usize];
            let receipt = state.receive(&vector_ingress(&log, hint).unwrap(), &log, now).unwrap();
            assert_eq!(receipt["code"], sequence["verdicts"][step], "{} step {step}", sequence["name"]);
        }
    }
}

#[test]
fn invalid_astation_message_hints_get_the_relays_verdict_or_no_ack() {
    let (v, log) = (vectors(), vector_log());
    let hints = v["astation_message"].as_array().unwrap();
    for case in v["astation_message_invalid"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let now = case["now"].as_u64().unwrap();
        let mut state = PushState::default();
        for index in case["book"].as_array().unwrap() {
            let earlier = &hints[index.as_u64().unwrap() as usize];
            state.receive(&vector_ingress(&log, earlier).unwrap(), &log, now).unwrap();
        }
        let held = state.events.len();
        let expected = case["relay"].as_str().unwrap();
        let Some(ingress) = vector_ingress(&log, &case["hint"]) else {
            assert_eq!(expected, "malformed", "{name}");
            continue;
        };
        match state.receive(&ingress, &log, now) {
            Ok(receipt) if receipt["ack"]["kind"] == push::ASTATION_MESSAGE_KIND => {
                assert_eq!(receipt["code"], expected, "{name}")
            }
            // No identity to acknowledge, or a kind the relay gives to another
            // verifier (`a_task_hints_kind` is a task hint to it): this kind's
            // verifier names none either, and nothing is kept as a message's.
            _ => {
                let refused = AstationMessageHint::verify_reporting(&ingress.object, &log, now, Verifier::Relay);
                assert!(matches!(&refused, Err((r, None)) if r.code() == expected), "{name}: {refused:?}");
                let kept = state.events[held..].iter().filter(|e| e.ack["kind"] == push::ASTATION_MESSAGE_KIND);
                assert_eq!(kept.count(), 0, "{name}");
            }
        }
    }
    // Sealed facts only the recipient can refuse: the relay takes the hint.
    for case in v["astation_message_invalid_facts"].as_array().unwrap() {
        let mut state = PushState::default();
        let receipt = state.receive(&vector_ingress(&log, &case["hint"]).unwrap(), &log, now()).unwrap();
        assert_eq!(receipt["code"], "accepted", "{}", case["name"]);
    }
}

#[test]
fn each_kinds_verifier_refuses_the_others_and_the_relay_dispatches_astation_messages() {
    let (v, log, now) = (vectors(), vector_log(), now());
    for case in v["astation_message_cross_kind"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let source = &v[case["from"].as_str().unwrap()];
        // `resolved` is one hint; the other sources are lists.
        let hint = case.get("index").map_or(source, |index| &source[index.as_u64().unwrap() as usize]);
        let object = SignedObject::parse(hint.to_string().as_bytes()).unwrap();
        let refused = match case["verifier"].as_str().unwrap() {
            "approval" => Hint::verify(&object, &log, now, Verifier::Relay).err(),
            "alert" => AlertHint::verify(&object, &log, now, Verifier::Relay).err(),
            "unlock" => UnlockHint::verify(&object, &log, now, Verifier::Relay).err(),
            "task" => TaskHint::verify(&object, &log, now, Verifier::Relay).err(),
            "key" => KeyHint::verify(&object, &log, now, Verifier::Relay).err(),
            "astation_message" => AstationMessageHint::verify(&object, &log, now, Verifier::Relay).err(),
            other => panic!("{name}: verifier {other}"),
        };
        assert_eq!(refused.map(|r| r.code()), case["code"].as_str(), "{name}");
    }
    for hint in v["astation_message"].as_array().unwrap() {
        let object = SignedObject::parse(hint.to_string().as_bytes()).unwrap();
        assert!(matches!(PushNotice::verify_reporting(&object, &log, now), Ok(PushNotice::AstationMessage(_))));
    }
}

/// Stored acks are read back to judge an earlier hint's times.
#[test]
fn astation_message_acks_read_back_exactly() {
    let v = vectors();
    for ack in v["astation_message_acks"].as_array().unwrap() {
        assert_eq!(&Identity::from_ack(ack).unwrap().to_ack(), ack);
    }
    for case in v["astation_message_invalid_acks"].as_array().unwrap() {
        assert!(Identity::from_ack(&case["ack"]).is_err(), "{}", case["name"]);
    }
}

#[test]
fn a_manager_reads_each_messages_hint_until_it_is_stale() {
    let (v, log, now) = (vectors(), vector_log(), now());
    let hints = v["astation_message"].as_array().unwrap();
    let text = |index: usize| SignedObject::parse(hints[index].to_string().as_bytes()).unwrap().to_json().to_string();
    for order in [[0, 1, 2, 3], [2, 1, 0, 3], [1, 2, 0, 3]] {
        let mut state = PushState::default();
        for index in order {
            state.receive(&vector_ingress(&log, &hints[index]).unwrap(), &log, now).unwrap();
        }
        // Entry 3 is another hint for entry 0's message and device: refused, never served.
        assert_eq!(state.astation_message_hints("dev-mac", now), vec![text(0)], "{order:?}");
        assert_eq!(state.astation_message_hints("dev-phone", now), vec![text(1), text(2)], "{order:?}");
        assert!(state.astation_message_hints("dev-other", now).is_empty());
        assert!(state.task_hints("dev-phone", now).is_empty());
        let end = hints[1]["body"]["expires_at"].as_u64().unwrap() + CLIENT_SKEW_MS;
        assert_eq!(state.astation_message_hints("dev-phone", end - 1).len(), 2);
        assert_eq!(state.astation_message_hints("dev-phone", end), vec![text(2)]);
    }
}

#[test]
fn a_messages_hint_keeps_its_own_times_and_only_its_first_is_kept() {
    let f = Fixture::new(900_000);
    let mut state = PushState::default();
    // Another kind's identity never shares a message hint's times.
    let alert = f.alert("11111111-1111-4111-8111-111111111111", f.created - 5_000, "phone");
    assert_eq!(state.receive(&f.ingress(alert), &f.log, f.created).unwrap()["code"], "accepted");
    let task = f.task("phone", f.created - 1_000, WorkState::Queued);
    assert_eq!(state.receive(&f.ingress(task.clone()), &f.log, f.created).unwrap()["code"], "accepted");
    let first = f.astation_message(MESSAGE_HINT, "phone", f.created);
    let receipt = state.receive(&f.ingress(first.clone()), &f.log, f.created).unwrap();
    assert_eq!(receipt["code"], "accepted");
    assert_eq!(receipt["ack"], AstationMessageHint::verify(&first, &f.log, f.created, Verifier::Relay).unwrap().identity().to_ack());
    // The other manager's hint of the message, and a later message's.
    let other = f.astation_message(MESSAGE_HINT, "tablet", f.created);
    assert_eq!(state.receive(&f.ingress(other.clone()), &f.log, f.created).unwrap()["code"], "accepted");
    let next = f.astation_message(NEXT_HINT, "phone", f.created + 30_000);
    assert_eq!(state.receive(&f.ingress(next.clone()), &f.log, f.created + 30_000).unwrap()["code"], "accepted");
    // Any other hint for a message and device: a duplicate, the first stays.
    let resealed = f.astation_message(MESSAGE_HINT, "phone", f.created);
    assert_eq!(state.receive(&f.ingress(resealed), &f.log, f.created + 31_000).unwrap()["code"], "duplicate");
    let later = f.astation_message(MESSAGE_HINT, "phone", f.created + 31_000);
    assert_eq!(state.receive(&f.ingress(later), &f.log, f.created + 31_000).unwrap()["code"], "duplicate");
    assert_eq!(state.receive(&f.ingress(first.clone()), &f.log, f.created + 200_000).unwrap()["code"], "idempotent");
    let at = f.created + 31_000;
    assert_eq!(state.astation_message_hints("phone", at), vec![text(&first), text(&next)]);
    assert_eq!(state.astation_message_hints("tablet", at), vec![text(&other)]);
    assert_eq!(state.task_hints("phone", at), vec![text(&task)]);
    // Scheduled as a task's hint: each device's mobile stage, under the message's hint_id.
    let mobile = |_: &str| RecipientInfo { class: DeviceClass::Mobile, connected: false, immediate_mobile: false };
    let due = |now: u64| {
        let mut pushes: Vec<_> = state.ledger(&f.log).due(now, &mobile).into_iter().filter(|p| p.collapse_id == MESSAGE_HINT).collect();
        pushes.sort_by(|a, b| a.device_id.cmp(&b.device_id));
        pushes.into_iter().map(|p| (p.device_id, p.due_at)).collect::<Vec<_>>()
    };
    assert!(due(f.created + 59_999).is_empty());
    assert_eq!(due(f.created + 60_000), vec![("phone".to_owned(), f.created + 60_000), ("tablet".to_owned(), f.created + 60_000)]);
    // Survives a reload of the durable state.
    let reloaded: PushState = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
    assert_eq!(reloaded.astation_message_hints("phone", at), state.astation_message_hints("phone", at));
    assert!(!String::from_utf8(serde_json::to_vec(&state).unwrap()).unwrap().contains("The build is ready"));
}

async fn astation_message_reads(store: std::sync::Arc<RecoveryStore>) {
    use axum::{body::to_bytes, http::Request, Router};
    use tower::ServiceExt;
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    f.publish(&store).await;
    let phone = f.astation_message(MESSAGE_HINT, "phone", f.created);
    let tablet = f.astation_message(MESSAGE_HINT, "tablet", f.created);
    let message = push::push_hint_message(&[phone.clone(), tablet.clone()]).to_string();
    let acks = handle(&store, f.context(), &message).await.unwrap();
    let ack: Value = serde_json::from_str(&acks[0]).unwrap();
    assert_eq!(ack["acks"].as_array().unwrap().len(), 2, "each recipient's hint is acknowledged");
    for (index, device) in ["phone", "tablet"].iter().enumerate() {
        let entry = &ack["acks"][index];
        assert_eq!((entry["kind"].as_str(), entry["hint_id"].as_str()), (Some(push::ASTATION_MESSAGE_KIND), Some(MESSAGE_HINT)));
        assert_eq!(entry["device_id"], *device);
    }
    // The same bytes again: the same acknowledgment.
    assert_eq!(handle(&store, f.context(), &message).await.unwrap(), acks);
    let mut state = crate::tests::test_state();
    state.accounts = std::sync::Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
        state.knowledge.clone(),
        state.vault.clone(),
        std::sync::Arc::new(crate::remote_api::recovery::tests::TestAccountVerifier),
    ));
    state.recovery = store;
    let app = Router::new().nest("/api/remote/v1", crate::remote_api::routes()).with_state(state);
    let genesis = f.log.genesis_hash().to_hex();
    let get = |login: &str, genesis: &str, device: &str| {
        Request::get(format!("/api/remote/v1/logs/{genesis}/message-hints/{device}"))
            .header("authorization", format!("Bearer {login}"))
            .body(axum::body::Body::empty())
            .unwrap()
    };
    let read = |response: axum::response::Response| async move {
        assert_eq!(response.status(), StatusCode::OK);
        let body: Value = serde_json::from_slice(&to_bytes(response.into_body(), 1 << 20).await.unwrap()).unwrap();
        body["hints"].clone()
    };
    let hints = read(app.clone().oneshot(get("alice", &genesis, "phone")).await.unwrap()).await;
    assert_eq!(hints, json!([text(&phone)]), "the text a provider's r9_hint would carry");
    let first = SignedObject::parse(hints[0].as_str().unwrap().as_bytes()).unwrap();
    let verified = AstationMessageHint::verify(&first, &f.log, f.created, Verifier::Client).unwrap();
    assert_eq!(verified.open(&f.keys, &f.enc_key, "phone").unwrap().message_id, MESSAGE);
    let other = read(app.clone().oneshot(get("alice", &genesis, "tablet")).await.unwrap()).await;
    assert_eq!(other, json!([text(&tablet)]));
    let none = read(app.clone().oneshot(get("alice", &genesis, "laptop")).await.unwrap()).await;
    assert_eq!(none, json!([]));
    // A message's hint is never listed with the task hints.
    let tasks = Request::get(format!("/api/remote/v1/logs/{genesis}/task-hints/phone"))
        .header("authorization", "Bearer alice")
        .body(axum::body::Body::empty())
        .unwrap();
    assert_eq!(read(app.clone().oneshot(tasks).await.unwrap()).await, json!([]));
    assert_eq!(app.clone().oneshot(get("bob", &genesis, "phone")).await.unwrap().status(), StatusCode::NOT_FOUND);
    let upper = genesis.to_uppercase();
    assert_eq!(app.clone().oneshot(get("alice", &upper, "phone")).await.unwrap().status(), StatusCode::BAD_REQUEST);
    let anonymous = Request::get(format!("/api/remote/v1/logs/{genesis}/message-hints/phone"))
        .body(axum::body::Body::empty())
        .unwrap();
    assert_eq!(app.oneshot(anonymous).await.unwrap().status(), StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn a_manager_reads_its_astation_message_hints_from_the_station() {
    astation_message_reads(RecoveryStore::memory()).await;
}

#[tokio::test]
#[ignore = "requires a local isolated Postgres test database"]
async fn postgres_astation_message_hints_are_served_from_the_root() {
    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    astation_message_reads(RecoveryStore::postgres(db.pool.clone())).await;
    let events: i64 = sqlx::query_scalar("SELECT jsonb_array_length(state#>'{push,events}')::bigint FROM remote_recovery_roots")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(events, 2);
    // The provider queue takes outcome alerts only.
    let queued: i64 = sqlx::query_scalar("SELECT count(*) FROM station_outcome_push_outbox").fetch_one(&db.pool).await.unwrap();
    assert_eq!(queued, 0);
    db.cleanup().await;
}
