use super::*;
use crate::{
    account_identity::{VerifiedIdentity, LEGACY_ISSUER},
    account_store::AccountIdentityVerifier,
    remote_api::push_ingress::tests::Fixture,
    test_database::TestDatabase,
};
use atem_client::{
    encoding::{dec, enc},
    membership::{entry::HostRecord, Action, Role},
    KeyId, KeyProvider,
};
use axum::{
    body::to_bytes as body_bytes,
    http::{Method, Request},
    Router,
};
use tower::ServiceExt;

pub(crate) const ENV: &str = "RECOVERY_TEST_DATABASE_URL";
const LABEL: &[u8] = b"atem-host-lock-v1";

/// A stand-in signature: 64 bytes that name the signer.
fn signed_by(signer: &str) -> [u8; 64] {
    let mut signature = [0; 64];
    signature[..signer.len()].copy_from_slice(signer.as_bytes());
    signature
}

/// A statement in the core's form,
/// `enc(["atem-host-lock-v1", account, signer, host_id, u64(counter), locked, auto, u64(time)])`.
pub(crate) fn statement(
    account: &str,
    signer: &str,
    host: &str,
    counter: u64,
    locked: bool,
    auto: bool,
) -> Value {
    let fields: [&[u8]; 8] = [
        LABEL,
        account.as_bytes(),
        signer.as_bytes(),
        host.as_bytes(),
        &counter.to_be_bytes(),
        &[locked as u8],
        &[auto as u8],
        &1_793_264_007_000u64.to_be_bytes(),
    ];
    json!(SignedWire::of(&enc(&fields), &signed_by(signer)))
}

/// Stands in for the core's `verify_host_lock` until the pin: its answers in its
/// order (the parse, the signer, the signature, the account), without the signature check.
pub(crate) fn fake_check(
    log: &Membership,
    statement: &[u8],
    signature: &[u8],
) -> Result<Checked, Refusal> {
    use atem_client::membership::MemberStatus;
    let fields = dec(statement).map_err(|_| Refusal::Invalid)?;
    let &[label, account, signer, host, counter, locked, auto, time] = fields.as_slice() else {
        return Err(Refusal::Invalid);
    };
    let text = |field: &[u8]| String::from_utf8(field.to_vec()).map_err(|_| Refusal::Invalid);
    let number = |field: &[u8]| {
        field
            .try_into()
            .map(u64::from_be_bytes)
            .map_err(|_| Refusal::Invalid)
    };
    let flag = |field: &[u8]| match field {
        [0] => Ok(false),
        [1] => Ok(true),
        _ => Err(Refusal::Invalid),
    };
    if label != LABEL {
        return Err(Refusal::Invalid);
    }
    let (signer, host_id) = (text(signer)?, text(host)?);
    let (counter, locked, auto, time) =
        (number(counter)?, flag(locked)?, flag(auto)?, number(time)?);
    let standing = match log.member(&signer) {
        Some(state) if state.member.is_manager() && state.status == MemberStatus::Active => {
            Standing::Current
        }
        Some(state) if state.member.is_manager() && state.status == MemberStatus::Removed => {
            Standing::Former
        }
        _ => return Err(Refusal::Refused),
    };
    if signature != signed_by(&signer) {
        return Err(Refusal::Refused);
    }
    if account != log.account_id().as_bytes() {
        return Err(Refusal::Invalid);
    }
    Ok(Checked {
        host_id,
        counter,
        locked,
        auto,
        time,
        signer: standing,
    })
}

struct Verifier;
#[async_trait::async_trait]
impl AccountIdentityVerifier for Verifier {
    async fn verify(&self, token: &str) -> Result<VerifiedIdentity, VerifyError> {
        match token {
            "rejected" => Err(VerifyError::Rejected),
            "unscoped" => Err(VerifyError::InsufficientScope),
            _ => Ok(VerifiedIdentity {
                issuer: LEGACY_ISSUER.into(),
                subject: token.into(),
                authenticated_at: None,
            }),
        }
    }
}

pub(crate) fn state(store: Arc<RecoveryStore>) -> AppState {
    let mut state = crate::tests::test_state();
    state.accounts = Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
        state.knowledge.clone(),
        state.vault.clone(),
        Arc::new(Verifier),
    ));
    state.recovery = store;
    state
}

fn app(store: Arc<RecoveryStore>) -> Router {
    Router::new()
        .nest("/api/remote/v1", crate::remote_api::routes())
        .with_state(state(store))
}

/// `authorization` as given; a body is sent as JSON.
pub(crate) async fn call(
    app: &Router,
    method: Method,
    uri: &str,
    authorization: Option<&str>,
    headers: &[(&str, &str)],
    body: Option<&Value>,
) -> (StatusCode, Value) {
    let mut request = Request::builder().method(method).uri(uri);
    if let Some(authorization) = authorization {
        request = request.header("authorization", authorization);
    }
    for (name, value) in headers {
        request = request.header(*name, *value);
    }
    let body = body.map_or_else(Body::empty, |body| Body::from(body.to_string()));
    let response = app
        .clone()
        .oneshot(request.body(body).unwrap())
        .await
        .unwrap();
    let status = response.status();
    let bytes = body_bytes(response.into_body(), 1 << 20).await.unwrap();
    (
        status,
        serde_json::from_slice(&bytes).unwrap_or(Value::Null),
    )
}

pub(crate) fn code(body: &Value) -> &str {
    body["error"]["code"].as_str().unwrap_or_default()
}

/// The list's routes for one login.
struct Client<'a> {
    app: &'a Router,
    genesis: String,
    login: &'a str,
}

impl Client<'_> {
    fn uri(&self, host: &str) -> String {
        format!("/api/remote/v1/logs/{}/hosts/{host}/lock", self.genesis)
    }

    async fn put(&self, host: &str, body: &Value) -> (StatusCode, Value) {
        let login = format!("Bearer {}", self.login);
        call(
            self.app,
            Method::PUT,
            &self.uri(host),
            Some(&login),
            &[],
            Some(body),
        )
        .await
    }

    async fn get(&self, host: &str) -> (StatusCode, Value) {
        call(
            self.app,
            Method::GET,
            &self.uri(host),
            Some(&format!("Bearer {}", self.login)),
            &[],
            None,
        )
        .await
    }
}

/// Appends `action`, signed by the fixture's manager, to the fixture and the store.
pub(crate) async fn change(store: &RecoveryStore, f: &mut Fixture, action: Action) {
    let head = f.log.head();
    let entry = f.append("manager", "phone", action);
    let genesis = f.log.genesis_hash().to_hex();
    assert_eq!(
        store
            .append_test_entry(&genesis, "alice", entry, head)
            .await,
        StatusCode::OK
    );
}

pub(crate) fn host_record(f: &mut Fixture, id: &str, generation: u64) -> HostRecord {
    let key = KeyId::new(format!("{id}-{generation}"));
    f.keys
        .insert_ed25519(key.clone(), &[generation as u8 + 20; 32]);
    HostRecord {
        host_id: id.into(),
        host_trust_gen: generation,
        host_key: f.keys.public_key(&key).unwrap(),
        machine: None,
    }
}

/// The fixture's list for "alice": the manager `phone`, the member `viewer`
/// without `manage`, the removed manager `old-desk`, and the hosts `host-a` and `host-b`.
async fn published(store: &RecoveryStore) -> Fixture {
    let mut f = Fixture::new(now().wall_ms);
    f.add_native("viewer", &[11; 32], &[Role::View]);
    f.add_native(
        "old-desk",
        &[12; 32],
        &[Role::Control, Role::Manage, Role::View],
    );
    f.append(
        "manager",
        "phone",
        Action::Remove {
            device_id: "old-desk".into(),
        },
    );
    let host = host_record(&mut f, "host-b", 1);
    f.append("manager", "phone", Action::AddHost { host });
    f.publish(store).await;
    f
}

fn lock(signer: &str, host: &str, counter: u64, locked: bool) -> Value {
    statement("account-test", signer, host, counter, locked, true)
}

#[test]
fn until_the_pin_the_production_check_refuses_every_statement() {
    let f = Fixture::new(1_700_000_000_000);
    let sent: SignedWire = serde_json::from_value(lock("phone", "host-a", 1, false)).unwrap();
    let (statement, signature) = sent.decode().unwrap();
    assert_eq!(
        unverified(&f.log, &statement, &signature),
        Err(Refusal::Unavailable)
    );
    assert_eq!(
        fake_check(&f.log, &statement, &signature).map(|checked| checked.counter),
        Ok(1)
    );
}

#[tokio::test]
async fn lock_routes_answer_only_an_account_login_and_need_the_database() {
    let app = app(RecoveryStore::disabled());
    let uri = format!("/api/remote/v1/logs/{}/hosts/host-a/lock", "a".repeat(64));
    let body = lock("phone", "host-a", 1, false);
    for (authorization, status, error) in [
        (None, StatusCode::UNAUTHORIZED, "account_login_required"),
        // A host's own login is its pairing session, never an account login.
        (
            Some("session 6f0c2a9e-3b1d-4c8e-9a7f-2d5e1b3c4a6f"),
            StatusCode::UNAUTHORIZED,
            "account_login_required",
        ),
        (
            Some("Bearer rejected"),
            StatusCode::UNAUTHORIZED,
            "account_login_required",
        ),
        (
            Some("Bearer unscoped"),
            StatusCode::FORBIDDEN,
            "insufficient_scope",
        ),
        (
            Some("Bearer alice"),
            StatusCode::SERVICE_UNAVAILABLE,
            "lock_unavailable",
        ),
    ] {
        for (method, body) in [(Method::PUT, Some(&body)), (Method::GET, None)] {
            let (answer, reply) = call(&app, method.clone(), &uri, authorization, &[], body).await;
            assert_eq!(
                (answer, code(&reply)),
                (status, error),
                "{method} {authorization:?}"
            );
        }
    }
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_lock_stores_the_next_counter_and_serves_the_bytes_it_was_given() {
    let db = TestDatabase::migrated(ENV, 4).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    store.set_host_lock_check(fake_check);
    let f = published(&store).await;
    let app = app(store.clone());
    let alice = Client {
        app: &app,
        genesis: f.log.genesis_hash().to_hex(),
        login: "alice",
    };

    assert_eq!(
        alice.get("host-a").await,
        (StatusCode::OK, json!({"lock": null}))
    );
    let first = lock("phone", "host-a", 1, false);
    assert_eq!(
        alice.put("host-a", &first).await,
        (StatusCode::OK, json!({"counter": 1}))
    );
    assert_eq!(
        alice.get("host-a").await,
        (StatusCode::OK, json!({"lock": first}))
    );
    // A retry of the stored bytes.
    assert_eq!(
        alice.put("host-a", &first).await,
        (StatusCode::OK, json!({"counter": 1}))
    );

    // A counter that skips, and one that repeats with other bytes: the reply carries the stored statement.
    for refused in [
        lock("phone", "host-a", 3, false),
        lock("phone", "host-a", 1, true),
    ] {
        let (status, body) = alice.put("host-a", &refused).await;
        assert_eq!(
            (status, code(&body)),
            (StatusCode::CONFLICT, "lock_conflict")
        );
        assert_eq!(body["lock"], first);
    }
    let second = lock("phone", "host-a", 2, true);
    assert_eq!(
        alice.put("host-a", &second).await,
        (StatusCode::OK, json!({"counter": 2}))
    );
    // The first statement is no longer the stored one.
    let (status, body) = alice.put("host-a", &first).await;
    assert_eq!((status, &body["lock"]), (StatusCode::CONFLICT, &second));

    // Each host id has its own counter, and a first statement starts at 1.
    let (status, body) = alice
        .put("host-b", &lock("phone", "host-b", 2, false))
        .await;
    assert_eq!(
        (status, &body["lock"]),
        (StatusCode::CONFLICT, &Value::Null)
    );
    let other = lock("phone", "host-b", 1, false);
    assert_eq!(
        alice.put("host-b", &other).await,
        (StatusCode::OK, json!({"counter": 1}))
    );

    let third = lock("phone", "host-a", 3, false);
    let mut forged = third.clone();
    forged["signature"] = lock("viewer", "host-a", 3, false)["signature"].clone();
    let mut extra = third.clone();
    extra["extra"] = json!(1);
    for (body, status, error) in [
        (
            statement("account-other", "phone", "host-a", 3, false, true),
            StatusCode::BAD_REQUEST,
            "invalid_lock",
        ),
        // Another host's statement.
        (
            lock("phone", "host-b", 2, false),
            StatusCode::BAD_REQUEST,
            "invalid_lock",
        ),
        (
            json!({"statement": third["statement"]}),
            StatusCode::BAD_REQUEST,
            "invalid_lock",
        ),
        (extra, StatusCode::BAD_REQUEST, "invalid_lock"),
        (
            json!({"statement": "not base64", "signature": third["signature"]}),
            StatusCode::BAD_REQUEST,
            "invalid_lock",
        ),
        (
            json!({"statement": "", "signature": third["signature"]}),
            StatusCode::BAD_REQUEST,
            "invalid_lock",
        ),
        (json!([third]), StatusCode::BAD_REQUEST, "invalid_lock"),
        // A member's device without `manage`, a removed manager, a stranger, another signer's signature.
        (
            lock("viewer", "host-a", 3, false),
            StatusCode::FORBIDDEN,
            "lock_refused",
        ),
        (
            lock("old-desk", "host-a", 3, false),
            StatusCode::FORBIDDEN,
            "lock_refused",
        ),
        (
            lock("nobody", "host-a", 3, false),
            StatusCode::FORBIDDEN,
            "lock_refused",
        ),
        (forged, StatusCode::FORBIDDEN, "lock_refused"),
    ] {
        let (answer, reply) = alice.put("host-a", &body).await;
        assert_eq!((answer, code(&reply)), (status, error), "{body}");
        assert!(reply.get("lock").is_none(), "{body}");
    }
    assert_eq!(alice.get("host-a").await.1, json!({"lock": second}));
    assert_eq!(alice.get("host-b").await.1, json!({"lock": other}));

    // A host id the list doesn't hold, another login, an unknown and a malformed list.
    let (status, body) = alice
        .put("host-z", &lock("phone", "host-z", 1, false))
        .await;
    assert_eq!(
        (status, code(&body)),
        (StatusCode::NOT_FOUND, "host_not_found")
    );
    assert_eq!(
        alice.get("host-z").await,
        (StatusCode::OK, json!({"lock": null}))
    );
    let unknown = "0".repeat(64);
    for (genesis, login) in [
        (alice.genesis.as_str(), "bob"),
        (unknown.as_str(), "alice"),
        ("not-a-genesis", "alice"),
    ] {
        let client = Client {
            app: &app,
            genesis: genesis.into(),
            login,
        };
        for (status, body) in [
            client.put("host-a", &third).await,
            client.get("host-a").await,
        ] {
            assert_eq!(
                (status, code(&body)),
                (StatusCode::NOT_FOUND, "recovery_record_not_found"),
                "{genesis} {login}"
            );
        }
    }
    assert_eq!(
        alice.put("host-a", &third).await,
        (StatusCode::OK, json!({"counter": 3}))
    );
    drop(app);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_lock_of_a_removed_host_is_kept_and_its_counter_goes_on_when_it_is_paired_again(
) {
    let db = TestDatabase::migrated(ENV, 4).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    store.set_host_lock_check(fake_check);
    let mut f = published(&store).await;
    let app = app(store.clone());
    let alice = Client {
        app: &app,
        genesis: f.log.genesis_hash().to_hex(),
        login: "alice",
    };
    let locked = lock("phone", "host-a", 2, true);
    assert_eq!(
        alice
            .put("host-a", &lock("phone", "host-a", 1, false))
            .await
            .0,
        StatusCode::OK
    );
    assert_eq!(alice.put("host-a", &locked).await.0, StatusCode::OK);

    change(
        &store,
        &mut f,
        Action::RemoveHost {
            host_id: "host-a".into(),
        },
    )
    .await;
    assert_eq!(
        alice.get("host-a").await,
        (StatusCode::OK, json!({"lock": locked}))
    );
    // No new statement, and not the stored one again, while the host id isn't current.
    for body in [lock("phone", "host-a", 3, false), locked.clone()] {
        let (status, reply) = alice.put("host-a", &body).await;
        assert_eq!(
            (status, code(&reply)),
            (StatusCode::NOT_FOUND, "host_not_found")
        );
    }
    assert_eq!(alice.get("host-a").await.1, json!({"lock": locked}));

    let host = host_record(&mut f, "host-a", 2);
    change(&store, &mut f, Action::AddHost { host }).await;
    let (status, body) = alice
        .put("host-a", &lock("phone", "host-a", 1, false))
        .await;
    assert_eq!((status, &body["lock"]), (StatusCode::CONFLICT, &locked));
    // The pairing manager clears the lock left on the host id with the next counter.
    let cleared = lock("phone", "host-a", 3, false);
    assert_eq!(
        alice.put("host-a", &cleared).await,
        (StatusCode::OK, json!({"counter": 3}))
    );
    assert_eq!(alice.get("host-a").await.1, json!({"lock": cleared}));
    drop(app);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_lock_stores_nothing_until_the_pin_brings_the_check() {
    let db = TestDatabase::migrated(ENV, 4).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    let f = published(&store).await;
    let app = app(store.clone());
    let alice = Client {
        app: &app,
        genesis: f.log.genesis_hash().to_hex(),
        login: "alice",
    };
    let (status, body) = alice
        .put("host-a", &lock("phone", "host-a", 1, false))
        .await;
    assert_eq!(
        (status, code(&body)),
        (StatusCode::SERVICE_UNAVAILABLE, "lock_unavailable")
    );
    assert_eq!(
        alice.get("host-a").await,
        (StatusCode::OK, json!({"lock": null}))
    );
    drop(app);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_lock_reaches_the_host_in_its_device_answer() {
    use crate::identity_store::{IdentityStore, PgIdentityStore, SessionHost};
    const SESSION: &str = "6f0c2a9e-3b1d-4c8e-9a7f-2d5e1b3c4a6f";
    let db = TestDatabase::migrated(ENV, 4).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    store.set_host_lock_check(fake_check);
    let f = published(&store).await;
    let genesis = f.log.genesis_hash().to_hex();
    let mut state = state(store.clone());
    let identity = PgIdentityStore::new(db.pool.clone());
    let bound = SessionHost {
        host: "host-a".into(),
        genesis: genesis.clone(),
    };
    identity
        .bind(
            SESSION,
            "account-test",
            &bound,
            chrono::Utc::now().timestamp(),
        )
        .await
        .unwrap();
    state.identity = Arc::new(identity);
    let app = Router::new()
        .route(
            "/api/cred/v1/device",
            axum::routing::get(crate::credentials::host::device),
        )
        .nest("/api/remote/v1", crate::remote_api::routes())
        .with_state(state);
    let alice = Client {
        app: &app,
        genesis,
        login: "alice",
    };
    let device = || async {
        let session = format!("session {SESSION}");
        call(
            &app,
            Method::GET,
            "/api/cred/v1/device?id=host-a",
            Some(&session),
            &[],
            None,
        )
        .await
    };

    assert_eq!(
        device().await,
        (
            StatusCode::OK,
            json!({"v": 1, "directory": null, "grants": [], "lock": null})
        )
    );
    // Another host's statement is never this host's.
    assert_eq!(
        alice
            .put("host-b", &lock("phone", "host-b", 1, true))
            .await
            .0,
        StatusCode::OK
    );
    assert_eq!(device().await.1["lock"], Value::Null);
    let mine = lock("phone", "host-a", 1, true);
    assert_eq!(alice.put("host-a", &mine).await.0, StatusCode::OK);
    assert_eq!(device().await.1["lock"], mine);
    drop(app);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_lock_two_replicas_store_one_statement_for_a_counter() {
    let db = TestDatabase::migrated(ENV, 4).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    let other = RecoveryStore::postgres(db.reconnect(4).await);
    store.set_host_lock_check(fake_check);
    other.set_host_lock_check(fake_check);
    let f = published(&store).await;
    let (one, two) = (app(store.clone()), app(other.clone()));
    let genesis = f.log.genesis_hash().to_hex();
    let here = Client {
        app: &one,
        genesis: genesis.clone(),
        login: "alice",
    };
    let there = Client {
        app: &two,
        genesis,
        login: "alice",
    };
    let (open, locked) = (
        lock("phone", "host-a", 1, false),
        lock("phone", "host-a", 1, true),
    );
    let (first, second) = tokio::join!(here.put("host-a", &open), there.put("host-a", &locked));
    let (won, lost) = match (first.0, second.0) {
        (StatusCode::OK, StatusCode::CONFLICT) => (open, second.1),
        (StatusCode::CONFLICT, StatusCode::OK) => (locked, first.1),
        other => panic!("{other:?}"),
    };
    assert_eq!(lost["lock"], won);
    assert_eq!(here.get("host-a").await.1, json!({"lock": won}));
    assert_eq!(there.get("host-a").await.1, json!({"lock": won}));
    drop((one, two));
    db.cleanup().await;
}
