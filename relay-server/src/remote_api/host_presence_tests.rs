use super::*;
use crate::{
    account_identity::{VerifiedIdentity, LEGACY_ISSUER},
    account_store::{AccountIdentityVerifier, VerifyError},
    cluster::{health::ClusterHealth, ratelimit::SharedRateLimiter, ConnRef},
    relay::{
        tests::{connect_atem, next_client_json, send_json, spawn_relay, verified_astation, TestKey},
        RelayHub,
    },
    remote_api::{
        host_route_tests::{proof, prove},
        push_ingress::tests::Fixture,
    },
};
use atem_client::{
    host_route::HostChallenge,
    membership::entry::HostRecord,
    KeyId, KeyProvider,
};
use axum::{body::{to_bytes, Body}, http::Request, Router};
use std::{
    sync::{atomic::{AtomicBool, Ordering}, Arc},
    time::Duration,
};
use tower::ServiceExt;

struct Verifier;
#[async_trait::async_trait]
impl AccountIdentityVerifier for Verifier {
    async fn verify(&self, token: &str) -> Result<VerifiedIdentity, VerifyError> {
        match token {
            "rejected" => Err(VerifyError::Rejected),
            "unscoped" => Err(VerifyError::InsufficientScope),
            _ => Ok(VerifiedIdentity { issuer: LEGACY_ISSUER.into(), subject: token.into(), authenticated_at: None }),
        }
    }
}

fn state(store: Arc<RecoveryStore>, relay: RelayHub) -> AppState {
    let mut state = crate::tests::test_state();
    state.recovery = store;
    state.relay = relay;
    state.accounts = Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
        state.knowledge.clone(), state.vault.clone(), Arc::new(Verifier)));
    state
}

/// A list of `host-a` (proved by the fixture's key) and `host-b`, which never
/// connects, owned by a subject of its own: the local limit window is per process.
async fn two_hosts(store: &RecoveryStore) -> (Fixture, String) {
    let mut f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    let key = KeyId::new("host-b");
    f.keys.insert_ed25519(key.clone(), &[9; 32]);
    let host = HostRecord { host_id: "host-b".into(), host_trust_gen: 1, host_key: f.keys.public_key(&key).unwrap(), machine: None };
    f.append("manager", "phone", Action::AddHost { host });
    let owner = format!("owner-{}", uuid::Uuid::new_v4().simple());
    f.publish_for(store, &owner).await;
    (f, owner)
}

async fn get(state: &AppState, uri: &str, token: Option<&str>) -> (StatusCode, HeaderMap, Value) {
    let mut request = Request::builder().uri(uri);
    if let Some(token) = token {
        request = request.header("authorization", format!("Bearer {token}"));
    }
    let response = Router::new()
        .nest("/api/remote/v1", crate::remote_api::routes())
        .with_state(state.clone())
        .oneshot(request.body(Body::empty()).unwrap())
        .await
        .unwrap();
    let (status, headers) = (response.status(), response.headers().clone());
    let body = to_bytes(response.into_body(), 65_536).await.unwrap();
    (status, headers, serde_json::from_slice(&body).unwrap_or(Value::Null))
}

async fn ask(state: &AppState, genesis: &str, token: &str) -> (StatusCode, Value) {
    let (status, _, body) = get(state, &format!("/api/remote/v1/hosts/presence?genesis={genesis}"), Some(token)).await;
    (status, body)
}

async fn listed(state: &AppState, f: &Fixture, owner: &str) -> Value {
    let (status, body) = ask(state, &f.log.genesis_hash().to_hex(), owner).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body["connected"].clone()
}

async fn eventually(state: &AppState, f: &Fixture, owner: &str, expected: Value) {
    let result = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            if listed(state, f, owner).await == expected {
                return;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await;
    assert!(result.is_ok(), "presence never became {expected}: {}", listed(state, f, owner).await);
}

#[tokio::test]
async fn lists_a_listed_host_only_while_its_proved_link_is_open() {
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    let store = RecoveryStore::memory();
    let (f, owner) = two_hosts(&store).await;
    let app = state(store, RelayHub::new());
    let genesis = f.log.genesis_hash().to_hex();
    let (base, server) = spawn_relay(app.clone()).await;
    // No host is marked for a second copy; the mark is kept in PostgreSQL only.
    let unmarked = json!({"connected": [], "copies": []});
    assert_eq!(ask(&app, &genesis, &owner).await.1, unmarked);

    let mut host = connect_atem(&base, "phone", "host-a").await;
    prove(&mut host, &f.keys, &f.host_key, &f.log, "host-a").await;
    assert_eq!(listed(&app, &f, &owner).await, json!(["host-a"]));
    // A channel opened now reaches it.
    let url = base.replace("/ws", &format!("/api/remote/v1/channels?genesis={genesis}&host=host-a"));
    let mut request = url.into_client_request().unwrap();
    request.headers_mut().insert("authorization", format!("Bearer {owner}").parse().unwrap());
    let mut client = tokio_tungstenite::connect_async(request).await.unwrap().0;
    send_json(&mut client, json!({"type":"channel","event":"open","channel":"native_1","transport":"relay"})).await;
    assert_eq!(next_client_json(&mut host).await["event"], "open");

    // The proved binding stays in storage and still resolves; only the open link counts.
    host.close(None).await.unwrap();
    eventually(&app, &f, &owner, json!([])).await;
    let (_, _, binding, _) = host_target(&app, &genesis, &owner, "host-a").await.unwrap();
    assert!(binding.is_some());

    let mut host = connect_atem(&base, "phone", "host-a").await;
    prove(&mut host, &f.keys, &f.host_key, &f.log, "host-a").await;
    assert_eq!(listed(&app, &f, &owner).await, json!(["host-a"]));
    let removed = f.remove_host();
    assert_eq!(app.recovery.append_test_entry(&genesis, &owner, removed, f.log.head()).await, StatusCode::OK);
    assert_eq!(listed(&app, &f, &owner).await, json!([]));
    server.abort();
}

struct Peer(AtomicBool);
#[async_trait::async_trait]
impl ClusterHealth for Peer {
    async fn redis_status(&self) -> &'static str { "ok" }
    fn replicas(&self) -> usize { 2 }
    fn is_live(&self, replica: &str) -> bool { replica != "peer" || self.0.load(Ordering::Relaxed) }
    async fn withdraw(&self) -> Result<(), StoreError> { Ok(()) }
}

#[tokio::test]
async fn a_binding_counts_only_while_the_shared_directory_holds_its_connection_on_a_live_replica() {
    let store = RecoveryStore::memory();
    let (f, owner) = two_hosts(&store).await;
    let health = Arc::new(Peer(AtomicBool::new(true)));
    let app = state(store.clone(), RelayHub::with_health(health.clone()));
    let admit = |connection: ConnRef| {
        let challenge = HostChallenge::new("phone");
        let message = proof(&f.keys, &f.host_key, &f.log, &challenge, "host-a").to_string();
        let store = store.clone();
        async move { store.admit_host(&message, challenge.nonce, "phone", "host-a", connection).await.unwrap() }
    };
    let peer = ConnRef::new("peer-socket", "peer");
    admit(peer.clone()).await;
    app.relay.ensure_room("phone", "identity", chrono::Utc::now().timestamp()).await.unwrap();
    // Stored, never published: no link holds it.
    assert_eq!(listed(&app, &f, &owner).await, json!([]));

    // Another replica's link, known only from the shared directory.
    app.relay.directory().join_atem("phone", "host-a", &peer).await.unwrap();
    assert_eq!(listed(&app, &f, &owner).await, json!(["host-a"]));
    health.0.store(false, Ordering::Relaxed);
    assert_eq!(listed(&app, &f, &owner).await, json!([]));
    health.0.store(true, Ordering::Relaxed);

    // An unproved reconnect displaced the proved socket in the directory.
    app.relay.directory().join_atem("phone", "host-a", &ConnRef::new("unproved", "peer")).await.unwrap();
    assert_eq!(listed(&app, &f, &owner).await, json!([]));

    // This replica's own entry with its socket already gone.
    let here = ConnRef::new("closed-socket", app.relay.replica_id());
    admit(here.clone()).await;
    app.relay.directory().join_atem("phone", "host-a", &here).await.unwrap();
    assert_eq!(listed(&app, &f, &owner).await, json!([]));
}

#[tokio::test]
async fn an_unproved_host_counts_only_while_the_room_owner_is_present() {
    let store = RecoveryStore::memory();
    let (f, owner) = two_hosts(&store).await;
    let app = state(store, RelayHub::new());
    let (base, server) = spawn_relay(app.clone()).await;
    let mut mac = verified_astation(&base, "phone", &TestKey::generate(), "registered").await;
    let mut host = connect_atem(&base, "phone", "host-a").await;
    assert_eq!(next_client_json(&mut host).await["op"], "host_challenge");
    assert_eq!(next_client_json(&mut mac).await["relay_event"], "connected");
    // In the same room but never on the list.
    let mut stranger = connect_atem(&base, "phone", "stranger").await;
    assert_eq!(next_client_json(&mut stranger).await["op"], "host_challenge");
    assert_eq!(next_client_json(&mut mac).await["atem_id"], "stranger");
    assert_eq!(listed(&app, &f, &owner).await, json!(["host-a"]));

    mac.close(None).await.unwrap();
    eventually(&app, &f, &owner, json!([])).await;
    let reply = host_target(&app, &f.log.genesis_hash().to_hex(), &owner, "host-a").await.unwrap_err();
    assert_eq!(reply.1.0["error"]["code"], "host_unreachable");
    server.abort();
}

#[tokio::test]
async fn foreign_unknown_and_malformed_lists_answer_as_other_recovery_reads() {
    let store = RecoveryStore::memory();
    let (f, owner) = two_hosts(&store).await;
    let app = state(store, RelayHub::new());
    let genesis = f.log.genesis_hash().to_hex();
    let unknown = "0".repeat(64);
    for (list, token, status) in [
        (genesis.as_str(), "mallory", StatusCode::NOT_FOUND),
        (unknown.as_str(), owner.as_str(), StatusCode::NOT_FOUND),
        ("not-a-genesis", owner.as_str(), StatusCode::BAD_REQUEST),
    ] {
        let read = get(&app, &format!("/api/remote/v1/logs/{list}/entries"), Some(token)).await;
        let answer = ask(&app, list, token).await;
        assert_eq!(read.0, status);
        assert_eq!((answer.0, &answer.1), (status, &read.2));
    }
    assert_eq!(ask(&app, &genesis, "mallory").await.1["error"]["code"], "recovery_record_not_found");
    assert_eq!(listed(&app, &f, &owner).await, json!([]));
}

#[tokio::test]
async fn auth_failures_answer_as_the_channels_endpoint() {
    let store = RecoveryStore::memory();
    let (f, _) = two_hosts(&store).await;
    let app = state(store, RelayHub::new());
    let uri = format!("/api/remote/v1/hosts/presence?genesis={}", f.log.genesis_hash().to_hex());
    for (token, status, code) in [
        (None, StatusCode::UNAUTHORIZED, "account_login_required"),
        (Some(""), StatusCode::UNAUTHORIZED, "account_login_required"),
        (Some("rejected"), StatusCode::UNAUTHORIZED, "account_login_required"),
        (Some("unscoped"), StatusCode::FORBIDDEN, "insufficient_scope"),
    ] {
        let (answer, _, body) = get(&app, &uri, token).await;
        assert_eq!((answer, body["error"]["code"].as_str()), (status, Some(code)), "{token:?}");
    }
}

#[tokio::test]
async fn each_subject_gets_its_own_limit_then_429() {
    let app = state(RecoveryStore::memory(), RelayHub::new());
    let unknown = "0".repeat(64);
    let uri = format!("/api/remote/v1/hosts/presence?genesis={unknown}");
    // A minute boundary inside the loop opens a fresh window; try again in the next.
    for _ in 0..2 {
        let (subject, other) = (format!("limit-{}", uuid::Uuid::new_v4().simple()), format!("other-{}", uuid::Uuid::new_v4().simple()));
        let minute = chrono::Utc::now().timestamp().div_euclid(60);
        for _ in 0..LIMIT_PER_MINUTE {
            assert_eq!(ask(&app, &unknown, &subject).await.0, StatusCode::NOT_FOUND);
        }
        let (status, headers, body) = get(&app, &uri, Some(&subject)).await;
        let other = ask(&app, &unknown, &other).await.0;
        if chrono::Utc::now().timestamp().div_euclid(60) != minute {
            continue;
        }
        assert_eq!(status, StatusCode::TOO_MANY_REQUESTS);
        assert_eq!(body["error"]["code"], "rate_limited");
        assert!(headers[RETRY_AFTER].to_str().unwrap().parse::<u64>().unwrap() >= 1);
        assert_eq!(other, StatusCode::NOT_FOUND);
        return;
    }
    panic!("two minute boundaries in one test run");
}

#[derive(Default)]
struct Shared(std::sync::Mutex<Vec<(String, String, u64)>>, AtomicBool);
#[async_trait::async_trait]
impl SharedRateLimiter for Shared {
    fn backend_name(&self) -> &'static str { "redis" }
    async fn hit(&self, bucket: &str, key: &str, limit: u64, _: i64) -> Result<RateDecision, StoreError> {
        self.0.lock().unwrap().push((bucket.into(), key.into(), limit));
        if self.1.load(Ordering::Relaxed) {
            return Err(StoreError::Unavailable("down".into()));
        }
        Ok(RateDecision::Limited { retry_after_secs: 7 })
    }
}

#[tokio::test]
async fn the_shared_limit_counts_the_subject_on_every_replica() {
    let limiter = Arc::new(Shared::default());
    let app = state(RecoveryStore::memory(), RelayHub::with_rate_limiter(limiter.clone()));
    let uri = format!("/api/remote/v1/hosts/presence?genesis={}", "0".repeat(64));
    let subject = format!("shared-{}", uuid::Uuid::new_v4().simple());
    let (status, headers, _) = get(&app, &uri, Some(&subject)).await;
    assert_eq!(status, StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(headers[RETRY_AFTER], "7");
    assert_eq!(limiter.0.lock().unwrap().as_slice(), &[(BUCKET.to_owned(), subject.clone(), LIMIT_PER_MINUTE)]);
    // Redis down: this replica's own window decides.
    limiter.1.store(true, Ordering::Relaxed);
    assert_eq!(get(&app, &uri, Some(&subject)).await.0, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn draining_answers_503_before_auth() {
    let store = RecoveryStore::memory();
    let (f, owner) = two_hosts(&store).await;
    let app = state(store, RelayHub::new());
    app.relay.drain(Duration::ZERO).await;
    let uri = format!("/api/remote/v1/hosts/presence?genesis={}", f.log.genesis_hash().to_hex());
    for token in [None, Some(owner.as_str())] {
        assert_eq!(get(&app, &uri, token).await.0, StatusCode::SERVICE_UNAVAILABLE);
    }
}

#[tokio::test]
#[ignore = "requires RECOVERY_TEST_DATABASE_URL"]
async fn postgres_presence_reads_the_stored_list_and_bindings() {
    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    let (f, owner) = two_hosts(&store).await;
    let app = state(store.clone(), RelayHub::new());
    let genesis = f.log.genesis_hash().to_hex();
    assert_eq!(listed(&app, &f, &owner).await, json!([]));
    let peer = ConnRef::new("peer-socket", "peer");
    let challenge = HostChallenge::new("phone");
    let message = proof(&f.keys, &f.host_key, &f.log, &challenge, "host-a").to_string();
    store.admit_host(&message, challenge.nonce, "phone", "host-a", peer.clone()).await.unwrap();
    app.relay.ensure_room("phone", "identity", chrono::Utc::now().timestamp()).await.unwrap();
    app.relay.directory().join_atem("phone", "host-a", &peer).await.unwrap();
    assert_eq!(listed(&app, &f, &owner).await, json!(["host-a"]));
    assert_eq!(ask(&app, &genesis, "mallory").await.0, StatusCode::NOT_FOUND);
    let removed = f.remove_host();
    assert_eq!(store.append_test_entry(&genesis, &owner, removed, f.log.head()).await, StatusCode::OK);
    assert_eq!(listed(&app, &f, &owner).await, json!([]));
    db.cleanup().await;
}
