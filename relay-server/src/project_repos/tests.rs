use super::*;
use crate::identity_store::SessionHost;
use crate::remote_api::push_ingress::tests::Fixture;
use crate::remote_api::recovery::{tests::TestAccountVerifier, RecoveryStore};
use crate::scopes::{signing, Directory};
use atem_client::membership::{sign_entry, Action, Head};
use atem_client::{Hash32, KeyId};
use axum::http::Request;
use axum::routing::put;
use axum::Router;
use std::sync::Arc;
use tower::ServiceExt;

const GENESIS: &str = "abababababababababababababababababababababababababababababababab";
const DIGEST: &str = "5f2c0e9a7b1d4c3e8f6a5b4c3d2e1f0a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e";

fn state(recovery: Arc<RecoveryStore>) -> AppState {
    let vault = Arc::new(crate::vault_store::InMemoryVaultStore::new());
    let knowledge = Arc::new(crate::knowledge_store::InMemoryKnowledgeStore::new());
    AppState {
        recovery,
        sessions: crate::session_store::SessionStore::new(),
        relay: crate::relay::RelayHub::new(),
        rtc_sessions: crate::rtc_session::RtcSessionStore::new(),
        identity: Arc::new(crate::identity_store::InMemoryIdentityStore::new()),
        accounts: Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
            knowledge.clone(),
            vault.clone(),
            Arc::new(TestAccountVerifier),
        )),
        vault,
        knowledge,
    }
}

/// A list of account `mac-1`, owned by login `alice`: manager `mac-1`, host `host-1`.
fn listed() -> AppState {
    let state = state(RecoveryStore::disabled());
    state.recovery.set_directory(
        GENESIS,
        "alice",
        Directory {
            account: "mac-1".into(),
            hosts: ["host-1".to_string()].into(),
            managers: ["mac-1".to_string()].into(),
            members: Default::default(),
            keys: [("mac-1".to_string(), signing::key("mac-1"))].into(),
        },
    );
    state
}

/// A session the Astation `astation` bound to `host` of the list at `genesis`.
async fn session(state: &AppState, astation: &str, host: &str, genesis: &str) -> String {
    let id = uuid::Uuid::new_v4().to_string();
    let host = SessionHost { host: host.into(), genesis: genesis.into() };
    state.identity.bind(&id, astation, &host, chrono::Utc::now().timestamp()).await.unwrap();
    format!("session {id}")
}

fn app(state: &AppState) -> Router {
    Router::new()
        .route("/api/project-repos/:repos_hash", put(put_handler).get(get_handler))
        .with_state(state.clone())
}

fn sealed(len: usize) -> String {
    use base64::Engine;
    let head = "e1.0a1b2c3d.";
    let payload = base64::engine::general_purpose::STANDARD.encode(vec![7u8; 48]);
    let text = format!("{head}{payload}");
    assert!(len == 0 || len >= text.len());
    // Padding stays inside the base64 payload: groups of four characters.
    let fill = if len == 0 { 0 } else { len - text.len() };
    assert_eq!(fill % 4, 0);
    format!("{text}{}", "AAAA".repeat(fill / 4))
}

async fn call(state: &AppState, method: &str, uri: &str, auth: Option<&str>, body: &str) -> (StatusCode, String) {
    let mut request = Request::builder().method(method).uri(uri);
    if let Some(auth) = auth {
        request = request.header("authorization", auth);
    }
    let response = app(state).oneshot(signing::request(request, body)).await.unwrap();
    let status = response.status();
    let bytes = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap();
    (status, String::from_utf8(bytes.to_vec()).unwrap())
}

/// An app names its list and its device signs the call; a host's session already names its list.
fn uri(id: &str) -> String {
    format!("/api/project-repos/{DIGEST}?id={id}&genesis={GENESIS}")
}

#[tokio::test]
async fn a_manager_stores_a_copy_and_a_host_or_app_of_the_account_reads_it() {
    let state = listed();
    let host = session(&state, "mac-1", "host-1", GENESIS).await;
    let text = sealed(0);

    assert_eq!(call(&state, "GET", &uri("host-1"), Some(&host), "").await.0, StatusCode::NOT_FOUND);
    let (status, body) = call(&state, "PUT", &uri("mac-1"), Some("Bearer alice"), &text).await;
    assert_eq!((status, body.as_str()), (StatusCode::NO_CONTENT, ""));
    assert_eq!(call(&state, "GET", &uri("host-1"), Some(&host), "").await, (StatusCode::OK, text.clone()));
    assert_eq!(call(&state, "GET", &uri("mac-1"), Some("Bearer alice"), "").await, (StatusCode::OK, text));

    // A second PUT replaces the copy stored for that digest.
    let other = format!("{}AAAA", sealed(0));
    assert_eq!(call(&state, "PUT", &uri("mac-1"), Some("Bearer alice"), &other).await.0, StatusCode::NO_CONTENT);
    assert_eq!(call(&state, "GET", &uri("host-1"), Some(&host), "").await, (StatusCode::OK, other));
}

#[tokio::test]
async fn only_a_managers_app_stores() {
    let state = listed();
    let host = session(&state, "mac-1", "host-1", GENESIS).await;
    assert_eq!(call(&state, "PUT", &uri("host-1"), Some(&host), &sealed(0)).await.0, StatusCode::FORBIDDEN);
    assert_eq!(call(&state, "GET", &uri("host-1"), Some(&host), "").await.0, StatusCode::NOT_FOUND);

    // An app's device that the list names without `manage` reads and can't store.
    let state = self::state(RecoveryStore::disabled());
    let member = Directory {
        account: "phone-2".into(),
        members: ["phone-2".to_string()].into(),
        keys: [("phone-2".to_string(), signing::key("phone-2"))].into(),
        ..Default::default()
    };
    state.recovery.set_directory(GENESIS, "alice", member);
    state.vault.put_project_repos("phone-2", DIGEST, &sealed(0)).await.unwrap();
    assert_eq!(call(&state, "GET", &uri("phone-2"), Some("Bearer alice"), "").await, (StatusCode::OK, sealed(0)));
    let (status, body) = call(&state, "PUT", &uri("phone-2"), Some("Bearer alice"), &sealed(0)).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    assert!(body.contains("only a manager's app stores a repos document"), "{body}");
}

/// The manager's device signs a PUT; a read by an app of the account asks for no signature.
#[tokio::test]
async fn a_put_is_signed_by_the_managers_device() {
    let state = listed();
    let text = sealed(0);
    let put = |sent: Vec<(&'static str, String)>| {
        let mut request = Request::builder().method("PUT").uri(uri("mac-1")).header("authorization", "Bearer alice");
        for (name, value) in sent {
            request = request.header(name, value);
        }
        let (app, request) = (app(&state), request.body(Body::from(text.clone())).unwrap());
        async move {
            let response = app.oneshot(request).await.unwrap();
            let status = response.status();
            let bytes = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap();
            (status, String::from_utf8(bytes.to_vec()).unwrap())
        }
    };
    let sign = |signer: &str, body: &str| {
        signing::headers(&signing::secret(signer), "mac-1", GENESIS, "PUT", &uri("mac-1"), body.as_bytes(), signing::now())
            .to_vec()
    };
    // No signature, another device's key, another body.
    for sent in [vec![], sign("phone-7", &text), sign("mac-1", "e1.0a1b2c3d.AAAA")] {
        let (status, body) = put(sent).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert!(body.contains("isn't signed by a device of this login's device list"), "{body}");
    }
    let unsigned = Request::builder().uri(uri("mac-1")).header("authorization", "Bearer alice");
    let read = |request: axum::http::request::Builder| {
        let app = app(&state);
        async move { app.oneshot(request.body(Body::empty()).unwrap()).await.unwrap().status() }
    };
    assert_eq!(read(unsigned).await, StatusCode::NOT_FOUND);

    assert_eq!(put(sign("mac-1", &text)).await.0, StatusCode::NO_CONTENT);
    let unsigned = Request::builder().uri(uri("mac-1")).header("authorization", "Bearer alice");
    assert_eq!(read(unsigned).await, StatusCode::OK);
}

#[tokio::test]
async fn the_text_is_an_e1_envelope_of_at_most_128_kib_under_a_64_hex_digest() {
    let state = listed();
    let put = |uri: String, body: String| {
        let state = state.clone();
        async move { call(&state, "PUT", &uri, Some("Bearer alice"), &body).await.0 }
    };
    assert_eq!(put(uri("mac-1"), sealed(MAX_SEALED)).await, StatusCode::NO_CONTENT);
    assert_eq!(put(uri("mac-1"), sealed(MAX_SEALED + 4)).await, StatusCode::PAYLOAD_TOO_LARGE);
    for body in ["", "plain text", "e1.0a1b2c3d.", "h1.0a1b2c3d.AAAA"] {
        assert_eq!(put(uri("mac-1"), body.into()).await, StatusCode::BAD_REQUEST, "{body}");
    }
    for digest in [&DIGEST[1..], &DIGEST.to_uppercase(), &format!("{DIGEST}0"), "zz"] {
        let uri = format!("/api/project-repos/{digest}?id=mac-1&genesis={GENESIS}");
        assert_eq!(put(uri.clone(), sealed(0)).await, StatusCode::BAD_REQUEST, "{digest}");
        assert_eq!(call(&state, "GET", &uri, Some("Bearer alice"), "").await.0, StatusCode::NOT_FOUND, "{digest}");
    }
    // The refusals stored nothing over the first copy.
    assert_eq!(call(&state, "GET", &uri("mac-1"), Some("Bearer alice"), "").await.1.len(), MAX_SEALED);
}

#[tokio::test]
async fn a_copy_is_kept_per_account() {
    let state = listed();
    state.recovery.set_directory(
        &"cd".repeat(32),
        "bob",
        Directory {
            account: "mac-9".into(),
            hosts: ["host-9".to_string()].into(),
            managers: ["mac-9".to_string()].into(),
            members: Default::default(),
            keys: [("mac-9".to_string(), signing::key("mac-9"))].into(),
        },
    );
    assert_eq!(call(&state, "PUT", &uri("mac-1"), Some("Bearer alice"), &sealed(0)).await.0, StatusCode::NO_CONTENT);
    let other = session(&state, "mac-9", "host-9", &"cd".repeat(32)).await;
    assert_eq!(call(&state, "GET", &uri("host-9"), Some(&other), "").await.0, StatusCode::NOT_FOUND);
    let bob = format!("/api/project-repos/{DIGEST}?id=mac-9&genesis={}", "cd".repeat(32));
    assert_eq!(call(&state, "GET", &bob, Some("Bearer bob"), "").await.0, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn callers_the_device_list_does_not_name_are_refused() {
    let state = listed();
    state.vault.put_project_repos("mac-1", DIGEST, &sealed(0)).await.unwrap();
    let get = |id: &'static str, auth: Option<String>| {
        let state = state.clone();
        async move { call(&state, "GET", &uri(id), auth.as_deref(), "").await }
    };
    let host = session(&state, "mac-1", "host-1", GENESIS).await;

    assert_eq!(get("host-1", None).await.0, StatusCode::UNAUTHORIZED);
    assert_eq!(get("host-1", Some("session unbound".into())).await.0, StatusCode::UNAUTHORIZED);
    let no_id = call(&state, "GET", &format!("/api/project-repos/{DIGEST}"), Some(&host), "").await;
    assert_eq!(no_id.0, StatusCode::BAD_REQUEST);

    // `?id=` is compared with the host the session is bound to.
    let (status, body) = get("host-2", Some(host.clone())).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    assert!(body.contains("?id= isn't this session's host"), "{body}");

    // A host the list doesn't hold as current, a list of another account, no list.
    for (astation, bound, genesis) in
        [("mac-1", "host-old", GENESIS), ("mac-2", "host-1", GENESIS), ("mac-1", "host-1", &"ef".repeat(32))]
    {
        let auth = session(&state, astation, bound, genesis).await;
        let (status, body) = call(&state, "GET", &uri(bound), Some(&auth), "").await;
        assert_eq!(status, StatusCode::FORBIDDEN, "{astation} {bound}");
        assert!(body.contains("isn't current in its device list"), "{body}");
    }

    // An app: another login, a device the list doesn't name, a host's id, a list not on this Station.
    let unknown = format!("/api/project-repos/{DIGEST}?id=mac-1&genesis={}", "ef".repeat(32));
    for (login, uri) in [("mallory", uri("mac-1")), ("alice", uri("phone-7")), ("alice", uri("host-1")), ("alice", unknown)] {
        let (status, body) = call(&state, "GET", &uri, Some(&format!("Bearer {login}")), "").await;
        assert_eq!(status, StatusCode::FORBIDDEN, "{login} {uri}");
        assert!(body.contains("device list doesn't name this device"), "{body}");
        // A PUT gives the one answer of a call that isn't signed by a listed device.
        let (status, body) = call(&state, "PUT", &uri, Some(&format!("Bearer {login}")), &sealed(0)).await;
        assert_eq!(status, StatusCode::FORBIDDEN, "{login} {uri}");
        assert!(body.contains("isn't signed by a device of this login's device list"), "{body}");
    }
    let unnamed = format!("/api/project-repos/{DIGEST}?id=mac-1");
    assert_eq!(call(&state, "GET", &unnamed, Some("Bearer alice"), "").await.0, StatusCode::BAD_REQUEST);
}

/// The same judgment over a signed list the Station stores, before and after a `remove_host`.
#[tokio::test]
async fn a_signed_list_admits_its_current_host_and_refuses_it_once_removed() {
    let f = Fixture::new(1_700_000_000_000);
    let state = state(RecoveryStore::memory());
    let genesis = f.log.genesis_hash().to_hex();
    let mut head = Head { seq: 0, hash: Hash32([0; 32]) };
    for entry in f.log.entries().to_vec() {
        let next = Head { seq: entry.seq, hash: entry.hash() };
        assert_eq!(state.recovery.append_test_entry(&genesis, "alice", entry, head).await, StatusCode::OK);
        head = next;
    }
    state.vault.put_project_repos("account-test", DIGEST, &sealed(0)).await.unwrap();
    let host = session(&state, "account-test", "host-a", &genesis).await;
    assert_eq!(call(&state, "GET", &uri("host-a"), Some(&host), "").await, (StatusCode::OK, sealed(0)));
    // The list's manager is `phone`; a host's session never stores.
    assert_eq!(call(&state, "PUT", &uri("host-a"), Some(&host), &sealed(0)).await.0, StatusCode::FORBIDDEN);
    // `phone` signs with the `auth_key` its genesis entry gave it.
    let phone = format!("/api/project-repos/{}?id=phone&genesis={genesis}", "0".repeat(64));
    assert_eq!(call(&state, "PUT", &phone, Some("Bearer alice"), &sealed(0)).await.0, StatusCode::NO_CONTENT);

    let action = Action::RemoveHost { host_id: "host-a".into() };
    let removal = sign_entry(&f.keys, &KeyId::new("manager"), f.log.draft("phone", f.created, &action)).unwrap();
    assert_eq!(state.recovery.append_test_entry(&genesis, "alice", removal, head).await, StatusCode::OK);
    assert_eq!(call(&state, "GET", &uri("host-a"), Some(&host), "").await.0, StatusCode::FORBIDDEN);
}

/// The Postgres stores: the list is read from its stored root, and a copy is
/// kept per account and digest, through an account merge too.
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_serves_the_copy_to_the_stored_lists_host_and_manager() {
    use crate::account_store::PgAccountStore;
    let database = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let pool = database.pool.clone();
    let f = Fixture::new(1_700_000_000_000);
    let genesis = f.log.genesis_hash().to_hex();
    sqlx::query("INSERT INTO remote_recovery_roots (genesis_hash, account_subject, state) VALUES ($1, 'alice', $2)")
        .bind(&genesis)
        .bind(serde_json::json!({"account": "account-test", "membership": f.log.to_stored(), "blobs": {}}))
        .execute(&pool)
        .await
        .unwrap();
    let state = AppState {
        recovery: RecoveryStore::postgres(pool.clone()),
        identity: Arc::new(crate::identity_store::PgIdentityStore::new(pool.clone())),
        accounts: Arc::new(PgAccountStore::with_verifier(pool.clone(), Arc::new(TestAccountVerifier))),
        vault: Arc::new(crate::vault_store::PgVaultStore::new(pool.clone())),
        ..self::state(RecoveryStore::disabled())
    };
    let host = session(&state, "account-test", "host-a", &genesis).await;
    let phone = format!("/api/project-repos/{DIGEST}?id=phone&genesis={genesis}");

    assert_eq!(call(&state, "GET", &uri("host-a"), Some(&host), "").await.0, StatusCode::NOT_FOUND);
    assert_eq!(call(&state, "PUT", &uri("host-a"), Some(&host), &sealed(0)).await.0, StatusCode::FORBIDDEN);
    assert_eq!(call(&state, "PUT", &phone, Some("Bearer mallory"), &sealed(0)).await.0, StatusCode::FORBIDDEN);
    assert_eq!(call(&state, "PUT", &phone, Some("Bearer alice"), &sealed(0)).await.0, StatusCode::NO_CONTENT);
    let replaced = format!("{}AAAA", sealed(0));
    assert_eq!(call(&state, "PUT", &phone, Some("Bearer alice"), &replaced).await.0, StatusCode::NO_CONTENT);
    assert_eq!(call(&state, "GET", &uri("host-a"), Some(&host), "").await, (StatusCode::OK, replaced.clone()));
    assert_eq!(call(&state, "GET", &phone, Some("Bearer alice"), "").await, (StatusCode::OK, replaced.clone()));
    let stored: i64 = sqlx::query_scalar("SELECT count(*) FROM project_repos").fetch_one(&pool).await.unwrap();
    assert_eq!(stored, 1);

    // A session of another account's Astation reads nothing of this one.
    let other = session(&state, "account-other", "host-a", &genesis).await;
    assert_eq!(call(&state, "GET", &uri("host-a"), Some(&other), "").await.0, StatusCode::FORBIDDEN);

    // An account merge moves the copies with the account's other rows.
    state.vault.put_project_repos("merged-away", DIGEST, &sealed(0)).await.unwrap();
    state.vault.put_project_repos("merged-away", &"0".repeat(64), &sealed(0)).await.unwrap();
    let mut tx = pool.begin().await.unwrap();
    crate::account_store::merge_project_repos(&mut tx, &["merged-away".into(), "account-test".into()], "account-test")
        .await
        .unwrap();
    tx.commit().await.unwrap();
    let kept: Vec<(String, String, String)> =
        sqlx::query_as("SELECT account_id, repos_hash, sealed FROM project_repos ORDER BY repos_hash")
            .fetch_all(&pool)
            .await
            .unwrap();
    assert_eq!(
        kept,
        [
            ("account-test".to_string(), "0".repeat(64), sealed(0)),
            ("account-test".to_string(), DIGEST.to_string(), replaced),
        ]
    );
    database.cleanup().await;
}
