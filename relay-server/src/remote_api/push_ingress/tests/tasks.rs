use super::*;
use atem_client::{
    membership::Entry,
    push::{task_hint, TaskHint, TaskHintKey, TaskPlain, Verifier},
    session::host_work::WorkState,
    Hash32,
};

pub(crate) const HINT: &str = "55555555-5555-4555-8555-555555555555";
const TASK: &str = "66666666-6666-4666-8666-666666666666";

impl Fixture {
    /// One `task_status` hint of the task `HINT` to `device`, signed at `created`.
    pub(crate) fn task(&self, device: &str, created: u64, state: WorkState) -> SignedObject {
        let key = TaskHintKey::new(&self.log, "host-a", 1, HINT);
        let plain = TaskPlain { task_id: TASK.into(), state, detail: String::new() };
        let enc = self.keys.public_key(&self.enc_key).unwrap();
        task_hint(&self.keys, &self.host_key, &key, created, created + 900_000, device, &enc, &plain).unwrap()
    }
}

pub(super) fn vectors() -> Value {
    serde_json::from_str(include_str!("../../fixtures/delegated/r9-vectors-push-hint.json")).unwrap()
}

/// The vectors' list L (E1–E6, the push-hint vectors' account and genesis).
pub(super) fn vector_log() -> Membership {
    let recovery: Value =
        serde_json::from_str(include_str!("../../fixtures/recovery-public-vectors.json")).unwrap();
    let entries: Vec<Entry> = ["E1", "E2", "E3", "E4", "E5", "E6"]
        .iter()
        .map(|label| Entry::parse_bytes(recovery["entries"][*label].to_string().as_bytes()).unwrap())
        .collect();
    let ack = &vectors()["task_status_acks"][0];
    let genesis = Hash32::from_hex(ack["genesis_hash"].as_str().unwrap()).unwrap();
    let now = HostNow { wall_ms: 1_793_264_000_000, mono_ms: 0, boot_id: "test".into() };
    Membership::verify_chain(ack["account_id"].as_str().unwrap(), &genesis, &entries, &now)
        .unwrap()
        .membership
}

pub(super) fn vector_ingress(log: &Membership, hint: &Value) -> Option<Ingress> {
    let object = SignedObject::parse(hint.to_string().as_bytes()).ok()?;
    let host = object.body()["host_id"].as_str().unwrap_or("host-a").to_owned();
    let room = host_room(log, "host-a").unwrap().to_owned();
    Some(Ingress {
        context: HostContext { room, host, connection: "accepted-socket".into() },
        object,
        seen: false,
    })
}

pub(super) fn now() -> u64 {
    vectors()["verifier_now"].as_u64().unwrap()
}

#[test]
fn task_hint_sequences_and_acks_follow_the_shared_vectors() {
    let (v, log, now) = (vectors(), vector_log(), now());
    let hints = v["task_status"].as_array().unwrap();
    for (index, hint) in hints.iter().enumerate() {
        let mut state = PushState::default();
        let receipt = state.receive(&vector_ingress(&log, hint).unwrap(), &log, now).unwrap();
        assert_eq!(receipt["code"], "accepted");
        // Reading 1: the ack carries the hint's created_at, exactly the shared entry.
        assert_eq!(receipt["ack"], v["task_status_acks"][index]);
    }
    for sequence in v["task_status_sequences"].as_array().unwrap() {
        let mut state = PushState::default();
        let order = sequence["hints"].as_array().unwrap();
        for (step, index) in order.iter().enumerate() {
            let hint = &hints[index.as_u64().unwrap() as usize];
            let receipt = state.receive(&vector_ingress(&log, hint).unwrap(), &log, now).unwrap();
            assert_eq!(receipt["code"], sequence["verdicts"][step], "{} step {step}", sequence["name"]);
        }
    }
}

#[test]
fn invalid_task_hints_get_the_relays_verdict_or_no_ack() {
    let (v, log) = (vectors(), vector_log());
    let hints = v["task_status"].as_array().unwrap();
    for case in v["task_status_invalid"].as_array().unwrap() {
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
            // No identity to acknowledge: the core names none either.
            Err(()) => {
                let refused = TaskHint::verify_reporting(&ingress.object, &log, now, Verifier::Relay);
                assert!(
                    matches!(&refused, Err((r, None)) if r.code() == expected),
                    "{name}: {refused:?}"
                );
            }
        }
    }
}

#[test]
fn a_sender_reads_only_its_tasks_latest_hint_until_it_is_stale() {
    let (v, log, now) = (vectors(), vector_log(), now());
    let hints = v["task_status"].as_array().unwrap();
    let text = |index: usize| SignedObject::parse(hints[index].to_string().as_bytes()).unwrap().to_json().to_string();
    for order in [[0, 1, 2], [1, 0, 2], [2, 1, 0]] {
        let mut state = PushState::default();
        for index in order {
            state.receive(&vector_ingress(&log, &hints[index]).unwrap(), &log, now).unwrap();
        }
        // The relay sends no more of the earlier hint once a later one is in (reading 2).
        assert_eq!(state.task_hints("dev-phone", now), vec![text(1)], "{order:?}");
        assert_eq!(state.task_hints("dev-mac", now), vec![text(2)]);
        assert!(state.task_hints("dev-other", now).is_empty());
        assert!(state.unlock_hints("dev-phone", now).is_empty());
        let end = hints[1]["body"]["expires_at"].as_u64().unwrap() + CLIENT_SKEW_MS;
        assert_eq!(state.task_hints("dev-phone", end - 1).len(), 1);
        assert!(state.task_hints("dev-phone", end).is_empty());
    }
}

#[test]
fn a_tasks_later_hint_is_never_an_invalid_time_for_its_earlier_one() {
    let f = Fixture::new(900_000);
    let mut state = PushState::default();
    // Another kind's identity never shares a task hint's times.
    let alert = f.alert("11111111-1111-4111-8111-111111111111", f.created - 5_000, "phone");
    assert_eq!(state.receive(&f.ingress(alert), &f.log, f.created).unwrap()["code"], "accepted");
    let admitted = f.task("phone", f.created, WorkState::Queued);
    let settled = f.task("phone", f.created + 30_000, WorkState::Completed);
    assert_eq!(state.receive(&f.ingress(admitted.clone()), &f.log, f.created).unwrap()["code"], "accepted");
    let receipt = state.receive(&f.ingress(settled.clone()), &f.log, f.created + 30_000).unwrap();
    assert_eq!(receipt["code"], "accepted");
    assert_eq!(receipt["ack"]["created_at"], f.created + 30_000);
    // A resend of the admission after its settling: still acknowledged, never sent again.
    let resent = state.receive(&f.ingress(admitted.clone()), &f.log, f.created + 31_000).unwrap();
    assert_eq!(resent["code"], "ignored_after_resolved");
    assert_eq!(state.task_hints("phone", f.created + 31_000), vec![settled.to_json().to_string()]);
    // The admission's stages stop; only the settling's mobile stage is left.
    let mobile = |_: &str| RecipientInfo { class: DeviceClass::Mobile, connected: false, immediate_mobile: false };
    let due = state.ledger(&f.log).due(f.created + 90_000, &mobile);
    let tasks: Vec<_> = due.iter().filter(|p| p.collapse_id == HINT).collect();
    assert_eq!(tasks.len(), 1);
    assert_eq!(tasks[0].due_at, f.created + 90_000);
    // Survives a reload of the durable state.
    let reloaded: PushState = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
    assert_eq!(reloaded.task_hints("phone", f.created + 31_000), vec![settled.to_json().to_string()]);
}

#[tokio::test]
async fn a_task_sender_reads_its_task_hints_from_the_station() {
    use axum::{body::to_bytes, http::Request, Router};
    use tower::ServiceExt;
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    let store = RecoveryStore::memory();
    f.publish(&store).await;
    let admitted = f.task("phone", f.created - 2_000, WorkState::Queued);
    let settled = f.task("phone", f.created, WorkState::Failed);
    let message = push::push_hint_message(&[settled.clone(), admitted]).to_string();
    let acks = handle(&store, f.context(), &message).await.unwrap();
    let ack: Value = serde_json::from_str(&acks[0]).unwrap();
    assert_eq!(ack["acks"].as_array().unwrap().len(), 2, "both hints are acknowledged");
    assert_eq!(ack["acks"][0]["kind"], push::TASK_KIND);
    assert_eq!(ack["acks"][0]["hint_id"], HINT);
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
        Request::get(format!("/api/remote/v1/logs/{genesis}/task-hints/{device}"))
            .header("authorization", format!("Bearer {login}"))
            .body(axum::body::Body::empty())
            .unwrap()
    };
    let response = app.clone().oneshot(get("alice", "phone")).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    let body: Value = serde_json::from_slice(&to_bytes(response.into_body(), 1 << 20).await.unwrap()).unwrap();
    assert_eq!(body["hints"], json!([settled.to_json().to_string()]));
    let read = SignedObject::parse(body["hints"][0].as_str().unwrap().as_bytes()).unwrap();
    assert!(TaskHint::verify(&read, &f.log, f.created, Verifier::Client).is_ok());
    let other = app.clone().oneshot(get("alice", "tablet")).await.unwrap();
    let body: Value = serde_json::from_slice(&to_bytes(other.into_body(), 1 << 20).await.unwrap()).unwrap();
    assert_eq!(body["hints"], json!([]));
    assert_eq!(app.clone().oneshot(get("bob", "phone")).await.unwrap().status(), StatusCode::NOT_FOUND);
}
