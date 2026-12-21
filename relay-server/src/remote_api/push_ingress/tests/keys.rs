use super::tasks::{now, vector_ingress, vector_log, vectors};
use super::*;
use crate::push_delivery::PushNotice;
use atem_client::{
    account_key::KeyNeed,
    push::{
        key_hint, key_resolved_hint, AlertHint, Hint, KeyHint, KeyNeedKey, KeyPlain, KeyReason, TaskHint,
        UnlockHint, Verifier,
    },
};

pub(crate) const NEED: &str = "77777777-7777-4777-8777-777777777777";
const NEXT: &str = "88888888-8888-4888-8888-888888888888";

impl Fixture {
    pub(crate) fn need_key(&self, need_id: &str) -> KeyNeedKey {
        KeyNeedKey::new(&self.log, "host-a", 1, need_id)
    }

    pub(crate) fn key_open(&self, need_id: &str, device: &str, created: u64, expires: u64) -> SignedObject {
        let enc = self.keys.public_key(&self.enc_key).unwrap();
        let plain = KeyPlain { kid: "7a3c9e10".into(), need: KeyNeed::Grant };
        key_hint(&self.keys, &self.host_key, &self.need_key(need_id), created, expires, device, &enc, &plain).unwrap()
    }

    pub(crate) fn key_resolved(&self, need_id: &str, created: u64, expires: u64) -> SignedObject {
        let key = self.need_key(need_id);
        key_resolved_hint(&self.keys, &self.host_key, &key, created, expires, KeyReason::Applied, created + 5_000).unwrap()
    }
}

fn text(object: &SignedObject) -> String {
    object.to_json().to_string()
}

#[test]
fn key_hint_acks_and_sequences_follow_the_shared_vectors() {
    let (v, log, now) = (vectors(), vector_log(), now());
    let hints = v["key_needed"].as_array().unwrap();
    for (index, hint) in hints.iter().enumerate() {
        let mut state = PushState::default();
        let receipt = state.receive(&vector_ingress(&log, hint).unwrap(), &log, now).unwrap();
        assert_eq!(receipt["code"], "accepted");
        assert_eq!(receipt["ack"], v["key_needed_acks"][index]);
        let fields = if hint["body"]["state"] == "open" { 8 } else { 7 };
        assert_eq!(receipt["ack"].as_object().unwrap().len(), fields);
    }
    for sequence in v["key_needed_sequences"].as_array().unwrap() {
        let mut state = PushState::default();
        for (step, index) in sequence["hints"].as_array().unwrap().iter().enumerate() {
            let hint = &hints[index.as_u64().unwrap() as usize];
            let receipt = state.receive(&vector_ingress(&log, hint).unwrap(), &log, now).unwrap();
            assert_eq!(receipt["code"], sequence["verdicts"][step], "{} step {step}", sequence["name"]);
        }
    }
}

#[test]
fn invalid_key_hints_get_the_relays_verdict_or_no_ack() {
    let (v, log) = (vectors(), vector_log());
    let hints = v["key_needed"].as_array().unwrap();
    for case in v["key_needed_invalid"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let now = case["now"].as_u64().unwrap();
        let mut state = PushState::default();
        for index in case["book"].as_array().unwrap() {
            let earlier = &hints[index.as_u64().unwrap() as usize];
            state.receive(&vector_ingress(&log, earlier).unwrap(), &log, now).unwrap();
        }
        let expected = case["relay"].as_str().unwrap();
        let Some(ingress) = vector_ingress(&log, &case["hint"]) else {
            assert_eq!(expected, "malformed", "{name}");
            continue;
        };
        match state.receive(&ingress, &log, now) {
            Ok(receipt) => assert_eq!(receipt["code"], expected, "{name}"),
            // No identity to acknowledge: the relay's dispatch names none either.
            Err(()) => {
                let refused = PushNotice::verify_reporting(&ingress.object, &log, now).err();
                let refused = refused.as_ref().map(|(r, identity)| (r.code(), identity.is_some()));
                assert_eq!(refused, Some((expected, false)), "{name}");
            }
        }
    }
}

#[test]
fn each_kinds_verifier_refuses_the_others_and_the_relay_dispatches_key_hints() {
    let (v, log, now) = (vectors(), vector_log(), now());
    for case in v["key_cross_kind"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let hint = &v[case["from"].as_str().unwrap()][case["index"].as_u64().unwrap() as usize];
        let object = SignedObject::parse(hint.to_string().as_bytes()).unwrap();
        let refused = match case["verifier"].as_str().unwrap() {
            "approval" => Hint::verify(&object, &log, now, Verifier::Relay).err(),
            "alert" => AlertHint::verify(&object, &log, now, Verifier::Relay).err(),
            "unlock" => UnlockHint::verify(&object, &log, now, Verifier::Relay).err(),
            "task" => TaskHint::verify(&object, &log, now, Verifier::Relay).err(),
            "key" => KeyHint::verify(&object, &log, now, Verifier::Relay).err(),
            other => panic!("{name}: verifier {other}"),
        };
        assert_eq!(refused.map(|r| r.code()), case["code"].as_str(), "{name}");
    }
    for hint in v["key_needed"].as_array().unwrap() {
        let object = SignedObject::parse(hint.to_string().as_bytes()).unwrap();
        assert!(matches!(PushNotice::verify_reporting(&object, &log, now), Ok(PushNotice::Key(_))));
    }
}

/// Stored acks are read back to judge windows and resolutions.
#[test]
fn key_hint_acks_read_back_exactly() {
    let v = vectors();
    for ack in v["key_needed_acks"].as_array().unwrap() {
        assert_eq!(&Identity::from_ack(ack).unwrap().to_ack(), ack);
    }
    for case in v["key_needed_invalid_acks"].as_array().unwrap() {
        assert!(Identity::from_ack(&case["ack"]).is_err(), "{}", case["name"]);
    }
}

#[test]
fn key_hints_keep_an_episodes_window_and_are_served_per_custodian() {
    let f = Fixture::new(900_000);
    let end = f.created + 900_000;
    let mut state = PushState::default();
    // An unlock with another window is another identity, never a mismatch.
    let unlock = f.unlock_open("phone", f.created, f.created + 300_000);
    assert_eq!(state.receive(&f.ingress(unlock.clone()), &f.log, f.created).unwrap()["code"], "accepted");
    let open = f.key_open(NEED, "phone", f.created, end);
    let receipt = state.receive(&f.ingress(open.clone()), &f.log, f.created).unwrap();
    assert_eq!(receipt["code"], "accepted");
    assert_eq!(receipt["ack"], KeyHint::verify(&open, &f.log, f.created, Verifier::Relay).unwrap().identity().to_ack());
    assert_eq!(state.receive(&f.ingress(open.clone()), &f.log, f.created + 1).unwrap()["code"], "idempotent");
    assert_eq!(state.unlock_hints("phone", f.created + 1), vec![text(&unlock)]);
    assert_eq!(state.key_hints("phone", f.created + 1), vec![text(&open)]);
    let resealed = f.key_open(NEED, "phone", f.created, end);
    assert_eq!(state.receive(&f.ingress(resealed), &f.log, f.created + 1).unwrap()["code"], "duplicate");

    // A custodian promoted during the episode: its own created_at, the episode's expires_at.
    let promoted = f.key_open(NEED, "tablet", f.created + 1_000, end);
    assert_eq!(state.receive(&f.ingress(promoted.clone()), &f.log, f.created + 1_000).unwrap()["code"], "accepted");
    let other_window = f.key_open(NEED, "laptop", f.created + 1_000, end + 1_000);
    assert_eq!(state.receive(&f.ingress(other_window), &f.log, f.created + 1_000).unwrap()["code"], "invalid_times");

    // The next episode starts as the window ends, a need of its own; its
    // resolved hint must carry its window.
    let next = f.key_open(NEXT, "phone", end, end + 900_000);
    assert_eq!(state.receive(&f.ingress(next.clone()), &f.log, end).unwrap()["code"], "accepted");
    let moved = f.key_resolved(NEXT, end, end + 899_999);
    assert_eq!(state.receive(&f.ingress(moved), &f.log, end).unwrap()["code"], "invalid_times");

    // The resolved hint ends the episode's opens, a resend of one included.
    let resolved = f.key_resolved(NEED, f.created, end);
    assert_eq!(state.receive(&f.ingress(resolved.clone()), &f.log, end).unwrap()["code"], "accepted");
    assert_eq!(state.receive(&f.ingress(open.clone()), &f.log, end + 1).unwrap()["code"], "ignored_after_resolved");
    let late = f.key_open(NEED, "watch", f.created + 2_000, end);
    assert_eq!(state.receive(&f.ingress(late), &f.log, f.created + 2_000).unwrap()["code"], "ignored_after_resolved");

    // Each custodian's list: its own opens and every resolved hint, oldest first.
    let at = end + 1;
    assert_eq!(state.key_hints("phone", at), vec![text(&open), text(&resolved), text(&next)]);
    assert_eq!(state.key_hints("tablet", at), vec![text(&resolved), text(&promoted)]);
    assert_eq!(state.key_hints("watch", at), vec![text(&resolved)], "an ignored open is never served");
    assert!(state.task_hints("phone", at).is_empty());
    assert_eq!(state.key_hints("phone", end + CLIENT_SKEW_MS), vec![text(&next)]);
    // Survives a reload of the durable state.
    let reloaded: PushState = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
    assert_eq!(reloaded.key_hints("tablet", at), state.key_hints("tablet", at));
}

async fn key_hint_reads(store: std::sync::Arc<RecoveryStore>) {
    use axum::{body::to_bytes, http::Request, Router};
    use tower::ServiceExt;
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    f.publish(&store).await;
    let end = f.created + 900_000;
    let open = f.key_open(NEED, "phone", f.created, end);
    let resolved = f.key_resolved(NEED, f.created, end);
    let message = push::push_hint_message(&[open.clone(), resolved.clone()]).to_string();
    let acks = handle(&store, f.context(), &message).await.unwrap();
    let ack: Value = serde_json::from_str(&acks[0]).unwrap();
    assert_eq!(ack["acks"].as_array().unwrap().len(), 2);
    assert_eq!((ack["acks"][0]["kind"].as_str(), ack["acks"][0]["need_id"].as_str()), (Some(push::KEY_KIND), Some(NEED)));
    assert_eq!(ack["acks"][1]["state"], "resolved");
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
        Request::get(format!("/api/remote/v1/logs/{genesis}/key-hints/{device}"))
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
    assert_eq!(hints, json!([text(&open), text(&resolved)]), "the texts a provider's r9_hint would carry");
    let first = SignedObject::parse(hints[0].as_str().unwrap().as_bytes()).unwrap();
    assert!(KeyHint::verify(&first, &f.log, f.created, Verifier::Client).is_ok());
    let other = read(app.clone().oneshot(get("alice", &genesis, "tablet")).await.unwrap()).await;
    assert_eq!(other, json!([text(&resolved)]));
    assert_eq!(app.clone().oneshot(get("bob", &genesis, "phone")).await.unwrap().status(), StatusCode::NOT_FOUND);
    let upper = genesis.to_uppercase();
    assert_eq!(app.clone().oneshot(get("alice", &upper, "phone")).await.unwrap().status(), StatusCode::BAD_REQUEST);
    let anonymous = Request::get(format!("/api/remote/v1/logs/{genesis}/key-hints/phone"))
        .body(axum::body::Body::empty())
        .unwrap();
    assert_eq!(app.oneshot(anonymous).await.unwrap().status(), StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn a_custodian_reads_its_key_hints_from_the_station() {
    key_hint_reads(RecoveryStore::memory()).await;
}

#[tokio::test]
#[ignore = "requires a local isolated Postgres test database"]
async fn postgres_key_hints_are_served_from_the_root_and_never_queued_for_a_provider() {
    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    key_hint_reads(RecoveryStore::postgres(db.pool.clone())).await;
    let events: i64 = sqlx::query_scalar("SELECT jsonb_array_length(state#>'{push,events}')::bigint FROM remote_recovery_roots")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(events, 2);
    let queued: i64 = sqlx::query_scalar("SELECT count(*) FROM station_outcome_push_outbox").fetch_one(&db.pool).await.unwrap();
    assert_eq!(queued, 0);
    db.cleanup().await;
}
