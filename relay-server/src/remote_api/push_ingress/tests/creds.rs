use super::tasks::{now, vector_ingress, vector_log, vectors};
use super::*;
use crate::push_delivery::PushNotice;
use atem_client::{
    credentials::{request::REQUEST_LIFETIME_MS, CredRequest},
    push::{
        AstationMessageHint, CredRequestHint, CredRequestReason, EpisodeKey, Hint, KeyHint, TaskHint, UnlockHint,
        Verifier,
    },
};

pub(crate) const REQUEST: &str = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const HOUR: u64 = 3_600_000;

impl Fixture {
    fn cred_key(&self) -> EpisodeKey {
        EpisodeKey::new(&self.log, "host-a", 1, REQUEST)
    }

    /// One `cred_requested` open of the request `REQUEST` to `device`, signed at `created`.
    pub(crate) fn cred_open(&self, device: &str, created: u64) -> SignedObject {
        let enc = self.keys.public_key(&self.enc_key).unwrap();
        let request = CredRequest {
            request_id: REQUEST.into(),
            reference: "FISH_AUDIO_DEMO_KEY".into(),
            why: "Run the audio test".into(),
            session_id: Some("ses-aaaaaaaaaaaa".into()),
            project_id: None,
            repo: None,
            created_at: self.created,
            expires_at: self.created + REQUEST_LIFETIME_MS,
        };
        let key = self.cred_key();
        CredRequestHint::sign_open(&self.keys, &self.host_key, &key, created, created + 900_000, device, &enc, &request)
            .unwrap()
    }

    pub(crate) fn cred_resolved(&self, created: u64) -> SignedObject {
        let (key, reason) = (self.cred_key(), CredRequestReason::Approved);
        CredRequestHint::sign_resolved(&self.keys, &self.host_key, &key, created, created + 900_000, reason, created)
            .unwrap()
    }
}

fn text(object: &SignedObject) -> String {
    object.to_json().to_string()
}

#[test]
fn cred_request_and_unlock_hint_acks_and_sequences_follow_the_shared_vectors() {
    let (v, log, now) = (vectors(), vector_log(), now());
    for kind in ["cred_requested", "unlock_requested"] {
        let hints = v[kind].as_array().unwrap();
        for (index, hint) in hints.iter().enumerate() {
            let mut state = PushState::default();
            let receipt = state.receive(&vector_ingress(&log, hint).unwrap(), &log, now).unwrap();
            assert_eq!(receipt["code"], "accepted");
            assert_eq!(receipt["ack"], v[format!("{kind}_acks")][index]);
        }
        for sequence in v[format!("{kind}_sequences")].as_array().unwrap() {
            let mut state = PushState::default();
            for (step, index) in sequence["hints"].as_array().unwrap().iter().enumerate() {
                let hint = &hints[index.as_u64().unwrap() as usize];
                let receipt = state.receive(&vector_ingress(&log, hint).unwrap(), &log, now).unwrap();
                assert_eq!(receipt["code"], sequence["verdicts"][step], "{kind} {} step {step}", sequence["name"]);
            }
        }
    }
}

#[test]
fn invalid_cred_request_hints_get_the_relays_verdict_or_no_ack() {
    let (v, log) = (vectors(), vector_log());
    let hints = v["cred_requested"].as_array().unwrap();
    for case in v["cred_requested_invalid"].as_array().unwrap() {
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
fn each_kinds_verifier_refuses_the_others_and_the_relay_dispatches_cred_requests() {
    let (v, log, now) = (vectors(), vector_log(), now());
    for case in v["cred_cross_kind"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let hint = &v[case["from"].as_str().unwrap()][case["index"].as_u64().unwrap() as usize];
        let object = SignedObject::parse(hint.to_string().as_bytes()).unwrap();
        let refused = match case["verifier"].as_str().unwrap() {
            "approval" => Hint::verify(&object, &log, now, Verifier::Relay).err(),
            "unlock" => UnlockHint::verify(&object, &log, now, Verifier::Relay).err(),
            "task" => TaskHint::verify(&object, &log, now, Verifier::Relay).err(),
            "key" => KeyHint::verify(&object, &log, now, Verifier::Relay).err(),
            "astation_message" => AstationMessageHint::verify(&object, &log, now, Verifier::Relay).err(),
            "cred" => CredRequestHint::verify(&object, &log, now, Verifier::Relay).err(),
            other => panic!("{name}: verifier {other}"),
        };
        assert_eq!(refused.map(|r| r.code()), case["code"].as_str(), "{name}");
    }
    for hint in v["cred_requested"].as_array().unwrap() {
        let object = SignedObject::parse(hint.to_string().as_bytes()).unwrap();
        assert!(matches!(PushNotice::verify_reporting(&object, &log, now), Ok(PushNotice::CredRequest(_))));
    }
}

/// Stored acks are read back to judge resolutions.
#[test]
fn cred_request_acks_read_back_exactly() {
    let v = vectors();
    for ack in v["cred_requested_acks"].as_array().unwrap() {
        assert_eq!(&Identity::from_ack(ack).unwrap().to_ack(), ack);
    }
    for case in v["cred_requested_invalid_acks"].as_array().unwrap() {
        assert!(Identity::from_ack(&case["ack"]).is_err(), "{}", case["name"]);
    }
}

#[test]
fn a_requests_hints_each_have_their_own_window_and_are_served_per_custodian() {
    let f = Fixture::new(900_000);
    let mut state = PushState::default();
    let send = |state: &mut PushState, hint: &SignedObject, at: u64| {
        state.receive(&f.ingress(hint.clone()), &f.log, at).unwrap()["code"].as_str().unwrap().to_owned()
    };
    let open = f.cred_open("phone", f.created);
    assert_eq!(send(&mut state, &open, f.created), "accepted");
    assert_eq!(send(&mut state, &open, f.created + 1), "idempotent");
    assert_eq!(send(&mut state, &f.cred_open("phone", f.created), f.created + 1), "duplicate");
    // A custodian promoted later, and an answer signed later still: the request
    // lasts a day, so neither shares the first hint's window.
    let promoted = f.cred_open("tablet", f.created + 60_000);
    assert_eq!(send(&mut state, &promoted, f.created + 60_000), "accepted");
    let at = f.created + 61_000;
    assert_eq!(state.episode_hints(EpisodeKind::CredRequest, "phone", at), vec![text(&open)]);
    assert_eq!(state.episode_hints(EpisodeKind::CredRequest, "tablet", at), vec![text(&promoted)]);
    // Pushed as an unlock is: a phone's push at 60 s of its own hint.
    let mobile = |state: &PushState, at: u64| {
        let mut due = state.ledger(&f.log).due(at, &super::mobile);
        due.retain(|push| push.collapse_id == REQUEST);
        due.into_iter().map(|push| (push.device_id, push.kind)).collect::<Vec<_>>()
    };
    assert_eq!(mobile(&state, at), vec![("phone".to_owned(), "mobile")]);
    let resolved = f.cred_resolved(f.created + 120_000);
    assert_eq!(send(&mut state, &resolved, f.created + 120_000), "accepted");
    assert_eq!(send(&mut state, &open, f.created + 120_001), "ignored_after_resolved");
    let late = f.cred_open("watch", f.created + 121_000);
    assert_eq!(send(&mut state, &late, f.created + 121_000), "ignored_after_resolved");
    let at = f.created + 122_000;
    assert!(mobile(&state, at).iter().all(|(_, kind)| *kind == "replace"));
    assert_eq!(state.episode_hints(EpisodeKind::CredRequest, "phone", at), vec![text(&open), text(&resolved)]);
    assert_eq!(state.episode_hints(EpisodeKind::CredRequest, "tablet", at), vec![text(&promoted), text(&resolved)]);
    assert_eq!(state.episode_hints(EpisodeKind::CredRequest, "watch", at), vec![text(&resolved)]);
    assert!(state.episode_hints(EpisodeKind::Unlock, "phone", at).is_empty());
    // Survives a reload of the durable state; nothing of the request is in it.
    let saved = serde_json::to_vec(&state).unwrap();
    let reloaded: PushState = serde_json::from_slice(&saved).unwrap();
    assert_eq!(reloaded.episode_hints(EpisodeKind::CredRequest, "phone", at), vec![text(&open), text(&resolved)]);
    let saved = String::from_utf8(saved).unwrap();
    assert!(!saved.contains("FISH_AUDIO_DEMO_KEY") && !saved.contains("Run the audio test"));

    // Hours later the first hints are gone, and the answer's own window still holds.
    let mut state = PushState::default();
    let later = f.cred_resolved(f.created + 6 * HOUR);
    assert_eq!(send(&mut state, &later, f.created + 6 * HOUR), "accepted");
    assert_eq!(state.episode_hints(EpisodeKind::CredRequest, "phone", f.created + 6 * HOUR), vec![text(&later)]);
}

async fn cred_request_reads(store: std::sync::Arc<RecoveryStore>) {
    use axum::{body::to_bytes, http::Request, Router};
    use tower::ServiceExt;
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    f.publish(&store).await;
    let open = f.cred_open("phone", f.created);
    let resolved = f.cred_resolved(f.created + 1);
    let message = push::push_hint_message(&[open.clone(), resolved.clone()]).to_string();
    let acks = handle(&store, f.context(), &message).await.unwrap();
    let ack: Value = serde_json::from_str(&acks[0]).unwrap();
    assert_eq!(ack["acks"].as_array().unwrap().len(), 2);
    assert_eq!((ack["acks"][0]["kind"].as_str(), ack["acks"][0]["request_id"].as_str()), (Some("cred_requested"), Some(REQUEST)));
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
        Request::get(format!("/api/remote/v1/logs/{genesis}/cred-request-hints/{device}"))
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
    let verified = CredRequestHint::verify(&first, &f.log, f.created, Verifier::Client).unwrap();
    assert_eq!(verified.open(&f.keys, &f.enc_key, "phone").unwrap().reference, "FISH_AUDIO_DEMO_KEY");
    let other = read(app.clone().oneshot(get("alice", &genesis, "tablet")).await.unwrap()).await;
    assert_eq!(other, json!([text(&resolved)]));
    assert_eq!(app.clone().oneshot(get("bob", &genesis, "phone")).await.unwrap().status(), StatusCode::NOT_FOUND);
    let upper = genesis.to_uppercase();
    assert_eq!(app.clone().oneshot(get("alice", &upper, "phone")).await.unwrap().status(), StatusCode::BAD_REQUEST);
    let anonymous = Request::get(format!("/api/remote/v1/logs/{genesis}/cred-request-hints/phone"))
        .body(axum::body::Body::empty())
        .unwrap();
    assert_eq!(app.oneshot(anonymous).await.unwrap().status(), StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn a_custodian_reads_its_cred_request_hints_from_the_station() {
    cred_request_reads(RecoveryStore::memory()).await;
}

#[tokio::test]
#[ignore = "requires a local isolated Postgres test database"]
async fn postgres_cred_request_hints_are_served_from_the_root() {
    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    cred_request_reads(RecoveryStore::postgres(db.pool.clone())).await;
    let events: i64 = sqlx::query_scalar("SELECT jsonb_array_length(state#>'{push,events}')::bigint FROM remote_recovery_roots")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(events, 2);
    db.cleanup().await;
}
