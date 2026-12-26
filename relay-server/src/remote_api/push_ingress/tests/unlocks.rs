use super::*;
use atem_client::{
    push::{
        DeviceClass, EpisodeKey, RecipientInfo, UnlockHint, UnlockPlain, UnlockReason, Verifier,
    },
    Hash32,
};

pub(crate) const UNLOCK: &str = "33333333-3333-4333-8333-333333333333";

impl Fixture {
    pub(crate) fn unlock_key(&self) -> EpisodeKey {
        EpisodeKey::new(&self.log, "host-a", 1, UNLOCK)
    }

    pub(crate) fn unlock_open(&self, device: &str, created: u64, expires: u64) -> SignedObject {
        let enc = self.keys.public_key(&self.enc_key).unwrap();
        let plain = UnlockPlain { request_hash: Hash32([5; 32]) };
        UnlockHint::sign_open(&self.keys, &self.host_key, &self.unlock_key(), created, expires, device, &enc, &plain)
            .unwrap()
    }

    pub(crate) fn unlock_resolved(&self) -> SignedObject {
        let (created, expires) = (self.created, self.created + 300_000);
        let key = self.unlock_key();
        let (reason, at) = (UnlockReason::Denied, created + 5_000);
        UnlockHint::sign_resolved(&self.keys, &self.host_key, &key, created, expires, reason, at).unwrap()
    }
}

fn device(class: DeviceClass, connected: bool) -> impl Fn(&str) -> RecipientInfo {
    move |_| RecipientInfo { class, connected, immediate_mobile: false }
}

/// The unlock's provider stages due at `at`.
fn due(state: &PushState, f: &Fixture, at: u64, recipient: &dyn Fn(&str) -> RecipientInfo) -> Vec<push::Push> {
    let mut due = state.ledger(&f.log).due(at, recipient);
    due.retain(|push| push.collapse_id == UNLOCK);
    due
}

#[test]
fn unlock_hints_are_acknowledged_by_the_core_and_scheduled_desktop_first() {
    let f = Fixture::new(900_000);
    let mut state = PushState::default();
    // An access request with other times is another identity, never a mismatch.
    let request = f.cred_open("phone", f.created - 5_000);
    assert_eq!(state.receive(&f.ingress(request), &f.log, f.created).unwrap()["code"], "accepted");
    let open = f.unlock_open("phone", f.created, f.created + 300_000);
    let receipt = state.receive(&f.ingress(open.clone()), &f.log, f.created).unwrap();
    assert_eq!(receipt["code"], "accepted");
    let identity = UnlockHint::verify(&open, &f.log, f.created, Verifier::Relay).unwrap().identity();
    assert_eq!(receipt["ack"], identity.to_ack());
    assert_eq!((receipt["ack"]["kind"].as_str(), receipt["ack"]["device_id"].as_str()), (Some(EpisodeKind::Unlock.as_str()), Some("phone")));
    assert_eq!(state.receive(&f.ingress(open.clone()), &f.log, f.created + 1).unwrap()["code"], "idempotent");
    let resealed = f.unlock_open("phone", f.created, f.created + 300_000);
    assert_eq!(state.receive(&f.ingress(resealed), &f.log, f.created + 1).unwrap()["code"], "duplicate");

    // Desktop first: an unconnected desktop's OS push at once, a connected
    // one's in-app card only, a phone's push at 60 s.
    assert_eq!(due(&state, &f, f.created, &device(DeviceClass::Desktop, false))[0].kind, "desktop_os");
    assert!(due(&state, &f, f.created, &device(DeviceClass::Desktop, true)).is_empty());
    assert!(due(&state, &f, f.created + 59_999, &device(DeviceClass::Mobile, false)).is_empty());
    let mobile = due(&state, &f, f.created + 60_000, &device(DeviceClass::Mobile, false));
    assert_eq!((mobile.len(), mobile[0].kind, mobile[0].collapse_id.as_str()), (1, "mobile", UNLOCK));

    // A custodian promoted while it is open: its own created_at, the unlock's expires_at.
    let promoted = f.unlock_open("tablet", f.created + 1_000, f.created + 300_000);
    assert_eq!(state.receive(&f.ingress(promoted.clone()), &f.log, f.created + 1_000).unwrap()["code"], "accepted");
    let other_window = f.unlock_open("laptop", f.created + 1_000, f.created + 301_000);
    assert_eq!(state.receive(&f.ingress(other_window), &f.log, f.created + 1_000).unwrap()["code"], "invalid_times");

    // The resolved hint ends it: replace what went, ignore later opens.
    let resolved = f.unlock_resolved();
    assert_eq!(state.receive(&f.ingress(resolved.clone()), &f.log, f.created + 5_000).unwrap()["code"], "accepted");
    assert!(due(&state, &f, f.created + 5_000, &device(DeviceClass::Mobile, false)).iter().all(|p| p.kind == "replace"));
    assert_eq!(state.receive(&f.ingress(open.clone()), &f.log, f.created + 5_001).unwrap()["code"], "ignored_after_resolved");
    let late = f.unlock_open("watch", f.created + 6_000, f.created + 300_000);
    assert_eq!(state.receive(&f.ingress(late), &f.log, f.created + 6_000).unwrap()["code"], "ignored_after_resolved");

    // Each custodian's in-app list: its own opens and the resolved hint.
    let text = |o: &SignedObject| o.to_json().to_string();
    assert_eq!(state.episode_hints(EpisodeKind::Unlock, "phone", f.created + 6_000), vec![text(&open), text(&resolved)]);
    assert_eq!(state.episode_hints(EpisodeKind::Unlock, "tablet", f.created + 6_000), vec![text(&resolved), text(&promoted)]);
    assert!(state.episode_hints(EpisodeKind::Unlock, "phone", f.created + 600_000).is_empty());
}

#[tokio::test]
async fn a_custodian_reads_its_unlock_hints_from_the_station() {
    use axum::{body::to_bytes, http::Request, Router};
    use tower::ServiceExt;
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    let store = RecoveryStore::memory();
    f.publish(&store).await;
    let open = f.unlock_open("phone", f.created, f.created + 300_000);
    let message = push::push_hint_message(&[open.clone()]).to_string();
    let acks = handle(&store, f.context(), &message).await.unwrap();
    let ack: Value = serde_json::from_str(&acks[0]).unwrap();
    assert_eq!(ack["acks"][0]["unlock_id"], UNLOCK);
    let mut state = crate::tests::test_state();
    state.accounts = std::sync::Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
        state.knowledge.clone(),
        state.vault.clone(),
        std::sync::Arc::new(crate::remote_api::recovery::tests::TestAccountVerifier),
    ));
    state.recovery = store;
    let app = Router::new().nest("/api/remote/v1", crate::remote_api::routes()).with_state(state);
    let genesis = f.log.genesis_hash().to_hex();
    let get = |login: &str, device: &str| {
        Request::get(format!("/api/remote/v1/logs/{genesis}/custody/unlocks/{device}"))
            .header("authorization", format!("Bearer {login}"))
            .body(axum::body::Body::empty())
            .unwrap()
    };
    let response = app.clone().oneshot(get("alice", "phone")).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    let body: Value = serde_json::from_slice(&to_bytes(response.into_body(), 1 << 20).await.unwrap()).unwrap();
    let hints = body["hints"].as_array().unwrap();
    assert_eq!(hints.len(), 1);
    let text = hints[0].as_str().unwrap();
    assert_eq!(text, open.to_json().to_string(), "the text a provider's r9_hint carries");
    let read = SignedObject::parse(text.as_bytes()).unwrap();
    assert!(UnlockHint::verify(&read, &f.log, f.created, Verifier::Client).is_ok());
    let other = app.clone().oneshot(get("alice", "tablet")).await.unwrap();
    let body: Value = serde_json::from_slice(&to_bytes(other.into_body(), 1 << 20).await.unwrap()).unwrap();
    assert_eq!(body["hints"], json!([]));
    assert_eq!(app.clone().oneshot(get("bob", "phone")).await.unwrap().status(), StatusCode::NOT_FOUND);
}
