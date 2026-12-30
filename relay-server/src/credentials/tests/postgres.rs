//! The routes end to end on PostgreSQL: a manager on one replica, a host on
//! another, both on one database, and the host's own checks over every answer.
use super::*;
use crate::cluster::ratelimit::{RateDecision, SharedRateLimiter};
use crate::identity_store::{IdentityStore, PgIdentityStore, SessionHost};
use crate::remote_api::recovery::RecoveryStore;
use crate::test_database::TestDatabase;
use atem_client::credentials::read::{check_read, ReadInput, Signed as ReadSigned};
use atem_client::credentials::verify::verify_grant;
use atem_client::credentials::{grant::open_grant_with_secret, open_value, Floor, IndexKeys, SealedGrant};
use axum::{
    body::{to_bytes, Body},
    http::{HeaderMap, Method, Request},
    routing::{get, post},
    Router,
};
use std::collections::BTreeSet;
use std::sync::Arc;
use tower::ServiceExt;

const ENV: &str = "RECOVERY_TEST_DATABASE_URL";
const HOST: &str = "6f0c2a9e-3b1d-4c8e-9a7f-2d5e1b3c4a6f";
const REMOVED: &str = "2c4e6a8b-0d1f-4a3c-9e5b-7d9f1b3d5f7a";
const MANAGER: &str = "3d5f7b9c-1e2a-4b4d-8f6c-8e0a2c4e6a8b";
const SERVICE: &str = "4e6a8c0d-2f3b-4c5e-9a7d-9f1b3d5f7b9c";
const OTHER_ACCOUNT: &str = "5f7b9d1e-3a4c-4d6f-8b8e-0a2c4e6a8c0d";

fn replica_with(pool: sqlx::PgPool, relay: Option<crate::relay::RelayHub>) -> Router {
    let mut state = crate::tests::test_state();
    state.accounts = Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
        state.knowledge.clone(),
        state.vault.clone(),
        Arc::new(crate::remote_api::recovery::tests::TestAccountVerifier),
    ));
    state.identity = Arc::new(PgIdentityStore::new(pool.clone()));
    state.recovery = RecoveryStore::postgres(pool);
    if let Some(relay) = relay {
        state.relay = relay;
    }
    Router::new()
        .route("/api/cred/v1/device", get(host::device))
        .route("/api/cred/v1/read", post(host::read))
        .nest("/api/remote/v1", crate::remote_api::routes())
        .with_state(state)
}

fn replica(pool: sqlx::PgPool) -> Router {
    replica_with(pool, None)
}

struct Reply {
    status: StatusCode,
    headers: HeaderMap,
    body: Value,
}

async fn call(app: &Router, method: Method, uri: &str, auth: Option<&str>, content_type: Option<&str>, body: Vec<u8>) -> Reply {
    let mut request = Request::builder().method(method).uri(uri);
    if let Some(auth) = auth {
        request = request.header("authorization", auth);
    }
    if let Some(content_type) = content_type {
        request = request.header("content-type", content_type);
    }
    let response = app.clone().oneshot(request.body(Body::from(body)).unwrap()).await.unwrap();
    let status = response.status();
    let headers = response.headers().clone();
    let bytes = to_bytes(response.into_body(), 64 << 20).await.unwrap();
    Reply { status, headers, body: serde_json::from_slice(&bytes).unwrap_or(Value::Null) }
}

async fn manage(app: &Router, genesis: &str, method: Method, path: &str, body: Option<Value>) -> Reply {
    let uri = format!("/api/remote/v1/logs/{genesis}/cred{path}");
    let content_type = body.is_some().then_some("application/json");
    call(app, method, &uri, Some("Bearer alice"), content_type, body.map(|b| serde_json::to_vec(&b).unwrap()).unwrap_or_default()).await
}

async fn device(app: &Router, session: &str, id: &str) -> Reply {
    call(app, Method::GET, &format!("/api/cred/v1/device?id={id}"), Some(&format!("session {session}")), None, vec![]).await
}

async fn read(app: &Router, session: &str, id: &str, body: Value) -> Reply {
    let uri = format!("/api/cred/v1/read?id={id}");
    call(app, Method::POST, &uri, Some(&format!("session {session}")), Some("application/json"), serde_json::to_vec(&body).unwrap()).await
}

/// The vectors' device list as the Station holds it for the login "alice", and
/// sessions bound by its managers (one by an old client, naming no host).
async fn setup(database: &TestDatabase) -> String {
    let list = device_list();
    let genesis = list.genesis_hash().to_hex();
    sqlx::query("INSERT INTO remote_recovery_roots (genesis_hash, account_subject, state) VALUES ($1, 'alice', $2)")
        .bind(&genesis)
        .bind(json!({"account": "acct-1", "membership": list.to_stored(), "blobs": {}}))
        .execute(&database.pool)
        .await
        .unwrap();
    let identity = PgIdentityStore::new(database.pool.clone());
    let now = chrono::Utc::now().timestamp();
    for (session, astation, host) in [
        (HOST, "acct-1", "dev-1"),
        (REMOVED, "acct-1", "host-old"),
        (MANAGER, "acct-1", "mgr-1"),
        (SERVICE, "acct-1", "svc-1"),
        (OTHER_ACCOUNT, "acct-2", "dev-1"),
    ] {
        let host = SessionHost { host: host.into(), genesis: genesis.clone() };
        identity.bind(session, astation, &host, now).await.unwrap();
    }
    genesis
}

fn hexs(v: &Value, key: &str) -> BTreeSet<String> {
    v[key].as_object().map(|o| o.keys().cloned().collect()).unwrap_or_default()
}

fn wire_bytes(signed: &Value) -> ReadSigned {
    ReadSigned { statement: base64(s(&signed["statement"])).unwrap(), signature: base64(s(&signed["signature"])).unwrap() }
}

/// What a host asks for. It knows the scope and the reference; the Station sees
/// only their hmacs.
struct Asked {
    scope: Scope,
    scope_hmac: Hash32,
    reference: String,
    name_hmac: Hash32,
}

/// The host's own read (the shared core's `check_read`) over the Station's
/// answers, then the scope grant opened with the device's secret and the sealed
/// value opened under its scope key.
fn host_opens(device_answer: &Value, manifest: &Value, row: &Value, asked: &Asked) -> Content {
    let (scope, name) = (asked.scope_hmac, asked.name_hmac);
    let v = vectors();
    let list = device_list();
    let me = Device { device_id: "dev-1".into(), device_pub: unhex32(s(&v["derived"]["device_pub"])) };
    let grants: Vec<ReadSigned> = device_answer["grants"].as_array().unwrap().iter().map(|g| wire_bytes(&g["signed"])).collect();
    let directory = wire_bytes(&device_answer["directory"]);
    let manifest = wire_bytes(manifest);
    let row_signed = wire_bytes(&row["row"]);
    let outcome = check_read(&list, &ReadInput {
        device: &me,
        floor: Floor::default(),
        grants: &grants,
        directory: &directory,
        refetch: None,
        scope_hmac: scope,
        name_hmac: name,
        manifest: &manifest,
        row: &row_signed,
        value_c1: s(&row["value"]),
        name_c1: s(&row["name"]),
    });
    let read = outcome.result.unwrap();
    let pinned = Directory::parse(&directory.statement).unwrap().pin(&scope).unwrap().kid.clone();
    let grant = device_answer["grants"]
        .as_array()
        .unwrap()
        .iter()
        .find_map(|g| {
            let verified = verify_grant(&list, &me, &wire_bytes(&g["signed"]).statement, &wire_bytes(&g["signed"]).signature).ok()?;
            (verified.scope_hmac == Some(scope) && verified.kid == pinned).then(|| (verified, g.clone()))
        })
        .unwrap();
    let sealed = SealedGrant {
        encapped_key: base64(s(&grant.1["encapped_key"])).unwrap().try_into().unwrap(),
        ciphertext: base64(s(&grant.1["ciphertext"])).unwrap(),
    };
    let key = open_grant_with_secret(&grant.0, &sealed, &unhex32(s(&v["inputs"]["device_x25519_secret"]))).unwrap();
    let binding = TextBinding { account: "acct-1".into(), scope_hmac: scope, kid: read.kid.clone(), name_hmac: name, version: read.version };
    let reference = Reference::parse(&asked.reference).unwrap();
    open_value(&key, &binding, &reference, &asked.scope, s(&row["value"])).unwrap()
}

/// A named value's plain value, as the host reads it.
fn host_reads(device_answer: &Value, manifest: &Value, row: &Value, asked: &Asked) -> String {
    match host_opens(device_answer, manifest, row, asked) {
        Content::Value(named) => named.value().expose().to_string(),
        other => panic!("not a named value: {:?}", other.kind()),
    }
}

/// Astation's own writes (native-remote `RemoteCredentialRelayFixtureTests`), in order:
/// a first commit with no certified host, the certificate, the grants it then owes,
/// a group scope, an update, a delete and a rotation that re-grants dev-1.
fn astation_writes() -> Value {
    serde_json::from_str(include_str!("../fixtures/astation-writes-v1.json")).unwrap()
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_a_host_reads_what_astation_writes() {
    let database = TestDatabase::migrated(ENV, 4).await;
    let genesis = setup(&database).await;
    let manager = replica(database.pool.clone());
    let host = replica(database.reconnect(4).await);
    let fixture = astation_writes();
    assert_eq!(s(&fixture["genesis"]), genesis);

    let mut counter = 0;
    for step in fixture["steps"].as_array().unwrap() {
        let reply = if let Some(commit) = step.get("commit") {
            manage(&manager, &genesis, Method::POST, "/commit", Some(commit.clone())).await
        } else if let Some(grants) = step.get("grants") {
            manage(&manager, &genesis, Method::POST, "/grants", Some(grants.clone())).await
        } else {
            manage(&manager, &genesis, Method::PUT, &format!("/devices/{}", s(&step["device"])), Some(step["upload"].clone())).await
        };
        assert_eq!(reply.status, StatusCode::OK, "{step}: {}", reply.body);
        if step.get("commit").is_some() {
            let committed = reply.body["counter"].as_u64().unwrap();
            assert!(committed > counter);
            counter = committed;
        }
    }
    let replayed = manage(&manager, &genesis, Method::POST, "/commit", Some(fixture["steps"][0]["commit"].clone())).await;
    assert_eq!(replayed.status, StatusCode::CONFLICT);

    // dev-1 holds grants at the current kids only: the index and both scopes'.
    let answer = device(&host, HOST, "dev-1").await;
    assert_eq!(answer.status, StatusCode::OK);
    assert_eq!(answer.body["grants"].as_array().unwrap().len(), 3);
    let reads = fixture["reads"].as_array().unwrap();
    for wanted in reads {
        let (scope, name) = (wanted["scope_hmac"].clone(), wanted["name_hmac"].clone());
        let manifests = read(&host, HOST, "dev-1", json!({"v": 1, "form": "manifests", "scopes": [scope]})).await;
        let value = read(&host, HOST, "dev-1", json!({"v": 1, "form": "value", "scope": scope, "name": name})).await;
        assert_eq!(value.status, StatusCode::OK, "{}", value.body);
        let row = &value.body["rows"][s(&name)];
        let asked = Asked {
            // `group` is the file's word for the repo's key; null is the global scope.
            scope: wanted["group"].as_str().map_or(Scope::Global, |key| Scope::repo(key).unwrap()),
            scope_hmac: Hash32::from_hex(s(&scope)).unwrap(),
            reference: s(&wanted["name"]).into(),
            name_hmac: Hash32::from_hex(s(&name)).unwrap(),
        };
        let plain = host_reads(&answer.body, &manifests.body["manifests"][s(&scope)], row, &asked);
        assert_eq!(plain, s(&wanted["value"]));
    }
    let fetches = manage(&manager, &genesis, Method::GET, "/fetches", None).await;
    assert_eq!(fetches.body["fetches"].as_array().unwrap().len(), reads.len());
    database.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_a_host_reads_what_a_manager_commits_on_another_replica() {
    let database = TestDatabase::migrated(ENV, 4).await;
    let genesis = setup(&database).await;
    let manager = replica(database.pool.clone());
    let host = replica(database.reconnect(4).await);
    let v = vectors();
    let repo = v["derived"]["scope_hmac_repo"].clone();
    let global = v["derived"]["scope_hmac_global"].clone();

    // Before the first directory: null and no grants, never a 404.
    let first = device(&host, HOST, "dev-1").await;
    assert_eq!((first.status, first.body.clone()), (StatusCode::OK, json!({"v": 1, "directory": null, "grants": [], "lock": null})));
    assert_eq!(first.headers[CACHE_CONTROL], "no-store");
    assert_eq!(read(&host, HOST, "dev-1", json!({"v": 1, "form": "manifests", "scopes": [repo]})).await.body, json!({"v": 1}));

    // Grants need the host's certificate on this Station first.
    let refused = manage(&manager, &genesis, Method::POST, "/commit", Some(vectors_commit(&v))).await;
    assert_eq!((refused.status, refused.body["error"].clone()), (StatusCode::CONFLICT, json!("conflict")));
    let certified = manage(&manager, &genesis, Method::PUT, "/devices/dev-1", Some(Ceremony::dev1(&device_list()).upload())).await;
    assert_eq!(certified.status, StatusCode::OK, "{}", certified.body);
    let devices = manage(&manager, &genesis, Method::GET, "/devices", None).await;
    assert_eq!(hexs(&devices.body, "devices"), BTreeSet::from(["dev-1".to_string()]));
    let committed = manage(&manager, &genesis, Method::POST, "/commit", Some(vectors_commit(&v))).await;
    assert_eq!(committed.status, StatusCode::OK, "{}", committed.body);
    assert_eq!(committed.body["counter"], 7);

    // GET device: the exact directory, and the grants at its pinned kids only.
    let answer = device(&host, HOST, "dev-1").await;
    assert_eq!(answer.status, StatusCode::OK);
    assert_eq!(answer.body["directory"], signed_hex(&v["directory"]));
    let served: BTreeSet<String> = answer.body["grants"].as_array().unwrap().iter().map(|g| g.to_string()).collect();
    let expected: BTreeSet<String> = v["grants"].as_array().unwrap()[..3].iter().map(|g| grant_hex(g).to_string()).collect();
    assert_eq!(served, expected);

    // POST read in its three forms; what isn't served is left out.
    let unknown = "ff".repeat(32);
    let manifests = read(&host, HOST, "dev-1", json!({"v": 1, "form": "manifests", "scopes": [repo, global, unknown]})).await;
    assert_eq!(manifests.status, StatusCode::OK);
    assert_eq!(manifests.body["manifests"][s(&global)], signed_hex(&v["manifests"][0]));
    assert_eq!(manifests.body["manifests"][s(&repo)], signed_hex(&v["manifests"][1]));
    assert_eq!(hexs(&manifests.body, "manifests").len(), 2);
    let ask = &v["reads"][0];
    let names = read(&host, HOST, "dev-1", json!({"v": 1, "form": "names", "scope": repo,
        "names": [ask["name_hmac"], v["rows"][3]["name_hmac"], unknown]})).await;
    assert_eq!(hexs(&names.body, "rows").len(), 2);
    assert!(names.body["rows"].as_object().unwrap().values().all(|r| r.get("value").is_none()));
    let value = read(&host, HOST, "dev-1", json!({"v": 1, "form": "value", "scope": repo, "name": ask["name_hmac"]})).await;
    let row = &value.body["rows"][s(&ask["name_hmac"])];
    assert_eq!(*row, row_hex(&v["rows"][2]));
    let asked = Asked {
        scope: repo_scope(&v),
        scope_hmac: Hash32::from_hex(s(&repo)).unwrap(),
        reference: "ANTHROPIC_API_KEY".into(),
        name_hmac: Hash32::from_hex(s(&ask["name_hmac"])).unwrap(),
    };
    let manifest = &manifests.body["manifests"][s(&repo)];
    assert_eq!(host_reads(&answer.body, manifest, row, &asked), "sk-ant-test-dialf");

    // One fetch logged, for the value read only, visible from the other replica.
    let log = manage(&manager, &genesis, Method::GET, "/fetches", None).await;
    let fetches = log.body["fetches"].as_array().unwrap();
    assert_eq!(fetches.len(), 1);
    assert_eq!((fetches[0]["device_id"].clone(), fetches[0]["scope"].clone(), fetches[0]["name"].clone(), fetches[0]["version"].clone()),
        (json!("dev-1"), repo.clone(), ask["name_hmac"].clone(), json!(3)));
    assert_eq!((fetches[0]["count"].clone(), fetches[0]["first_at"].clone()), (json!(1), fetches[0]["last_at"].clone()));
    let first_seq = fetches[0]["seq"].clone();
    let after = manage(&manager, &genesis, Method::GET, &format!("/fetches?after={first_seq}"), None).await;
    assert_eq!(after.body["fetches"], json!([]));

    // A device-list update holds the list's lock and root row: a host's value read
    // doesn't wait for it, and its log entry commits.
    let mut update = database.pool.begin().await.unwrap();
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))").bind(&genesis).execute(&mut *update).await.unwrap();
    sqlx::query("SELECT 1 FROM remote_recovery_roots WHERE genesis_hash=$1 FOR UPDATE").bind(&genesis).execute(&mut *update).await.unwrap();
    let during = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        read(&host, HOST, "dev-1", json!({"v": 1, "form": "value", "scope": repo, "name": ask["name_hmac"]})),
    )
    .await
    .expect("a value read waited on a list update");
    assert_eq!(during.body["rows"][s(&ask["name_hmac"])], row_hex(&v["rows"][2]));
    update.rollback().await.unwrap();
    // The same version fetched again: one entry, counted, moved past the page's cursor.
    let logged = manage(&manager, &genesis, Method::GET, &format!("/fetches?after={first_seq}"), None).await;
    let again = logged.body["fetches"].as_array().unwrap();
    assert_eq!((again.len(), again[0]["count"].clone(), again[0]["first_at"].clone()), (1, json!(2), fetches[0]["first_at"].clone()));
    // Concurrent reads of one value through both replicas each count in its one entry.
    let ask_value = json!({"v": 1, "form": "value", "scope": repo, "name": ask["name_hmac"]});
    let concurrent = futures_util::future::join_all((0..8).map(|i| {
        let app = if i % 2 == 0 { &host } else { &manager };
        read(app, HOST, "dev-1", ask_value.clone())
    }))
    .await;
    assert!(concurrent.iter().all(|r| r.status == StatusCode::OK), "{:?}", concurrent.iter().map(|r| r.body.clone()).collect::<Vec<_>>());
    let all = manage(&manager, &genesis, Method::GET, "/fetches", None).await;
    assert_eq!((all.body["fetches"].as_array().unwrap().len(), all.body["fetches"][0]["count"].clone()), (1, json!(10)));

    // The manager's own reads: every manifest held, and rows with or without values.
    let state = manage(&manager, &genesis, Method::GET, "", None).await;
    assert_eq!(state.body["directory"], signed_hex(&v["directory"]));
    assert_eq!(hexs(&state.body, "manifests").len(), 2);
    let rows = manage(&manager, &genesis, Method::POST, "/read",
        Some(json!({"v": 1, "form": "values", "scope": repo, "names": [ask["name_hmac"]]}))).await;
    assert_eq!(rows.body["rows"][s(&ask["name_hmac"])], row_hex(&v["rows"][2]));

    // The host's refusals.
    let refusal = |r: &Reply| (r.status, r.body["error"].as_str().unwrap_or("").to_string(), r.body["detail"].as_str().unwrap_or("").to_string());
    let none = call(&host, Method::GET, "/api/cred/v1/device?id=dev-1", None, None, vec![]).await;
    assert_eq!(refusal(&none).0, StatusCode::UNAUTHORIZED);
    assert_eq!(refusal(&device(&host, "a8f1c2d3-0000-4000-8000-000000000000", "dev-1").await).1, "unauthorized");
    assert_eq!(refusal(&device(&host, HOST, "dev-2").await).0, StatusCode::FORBIDDEN);
    assert_eq!(refusal(&device(&host, HOST, "dev%2D1").await).0, StatusCode::OK);
    let missing = call(&host, Method::GET, "/api/cred/v1/device", Some(&format!("session {HOST}")), None, vec![]).await;
    assert_eq!(refusal(&missing).1, "invalid_request");
    let twice = call(&host, Method::GET, "/api/cred/v1/device?id=dev-1&id=dev-1", Some(&format!("session {HOST}")), None, vec![]).await;
    assert_eq!(refusal(&twice).0, StatusCode::BAD_REQUEST);
    for (session, id) in [(REMOVED, "host-old"), (MANAGER, "mgr-1"), (SERVICE, "svc-1"), (OTHER_ACCOUNT, "dev-1")] {
        let r = refusal(&device(&host, session, id).await);
        assert_eq!((r.0, r.1.as_str()), (StatusCode::FORBIDDEN, "forbidden"), "{id}: {}", r.2);
    }
    let body = serde_json::to_vec(&json!({"v": 1, "form": "manifests", "scopes": [repo]})).unwrap();
    let auth = format!("session {HOST}");
    let plain = call(&host, Method::POST, "/api/cred/v1/read?id=dev-1", Some(&auth), Some("text/plain"), body.clone()).await;
    assert_eq!(refusal(&plain).1, "invalid_request");
    let charset = call(&host, Method::POST, "/api/cred/v1/read?id=dev-1", Some(&auth), Some("Application/JSON; charset=utf-8"), body).await;
    assert_eq!(charset.status, StatusCode::OK);
    let large = call(&host, Method::POST, "/api/cred/v1/read?id=dev-1", Some(&auth), Some("application/json"), vec![b' '; (256 << 10) + 1]).await;
    assert_eq!(refusal(&large), (StatusCode::PAYLOAD_TOO_LARGE, "too_large".into(), String::new()));
    let duplicate = format!(r#"{{"v":1,"form":"manifests","scopes":[{repo}],"scopes":[{repo}]}}"#);
    let dup = call(&host, Method::POST, "/api/cred/v1/read?id=dev-1", Some(&auth), Some("application/json"), duplicate.into_bytes()).await;
    assert_eq!(refusal(&dup).1, "invalid_request");

    // A manager's login must own the list, before the Station reads its body.
    let foreign = call(&manager, Method::GET, &format!("/api/remote/v1/logs/{genesis}/cred"), Some("Bearer mallory"), None, vec![]).await;
    assert_eq!(foreign.status, StatusCode::NOT_FOUND);
    for path in ["commit", "grants", "read", "devices/dev-1"] {
        let method = if path.starts_with("devices") { Method::PUT } else { Method::POST };
        let uri = format!("/api/remote/v1/logs/{genesis}/cred/{path}");
        let unread = call(&manager, method, &uri, Some("Bearer mallory"), Some("application/json"), b"not json".to_vec()).await;
        assert_eq!(unread.status, StatusCode::NOT_FOUND, "{path}");
    }
    let anonymous = call(&manager, Method::GET, &format!("/api/remote/v1/logs/{genesis}/cred"), None, None, vec![]).await;
    assert_eq!(anonymous.status, StatusCode::UNAUTHORIZED);
    database.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_commits_race_rotate_delete_and_remove_scopes() {
    let database = TestDatabase::migrated(ENV, 6).await;
    let genesis = setup(&database).await;
    let a = replica(database.pool.clone());
    let b = replica(database.reconnect(4).await);
    let w = Writer::new(device_list());
    let v = w.v.clone();
    assert_eq!(manage(&a, &genesis, Method::PUT, "/devices/dev-1", Some(Ceremony::dev1(&w.list).upload())).await.status, StatusCode::OK);
    let first = manage(&a, &genesis, Method::POST, "/commit", Some(vectors_commit(&v))).await;
    let base = first.body["hash"].clone();
    let manifests: Vec<Value> = v["manifests"].as_array().unwrap().iter().map(signed_hex).collect();
    let pins: Vec<DirectoryPin> = manifests.iter().map(Writer::pin).collect();

    // Two managers commit on one base through two replicas: one wins.
    let (one, two) = tokio::join!(
        manage(&a, &genesis, Method::POST, "/commit", Some(json!({"v": 1, "base": base, "directory": w.directory(8, pins.clone())}))),
        manage(&b, &genesis, Method::POST, "/commit", Some(json!({"v": 1, "base": base, "directory": w.directory(9, pins.clone())}))),
    );
    let mut statuses = [one.status, two.status];
    statuses.sort();
    assert_eq!(statuses, [StatusCode::OK, StatusCode::CONFLICT], "{} {}", one.body, two.body);
    let won = if one.status == StatusCode::OK { one } else { two };
    let counter = won.body["counter"].as_u64().unwrap();

    // A kid rotation: the repo's rows sealed again under its next key, its
    // manifest and the directory pinning the next kid, in one commit. The grant at
    // the next kid (uploaded with the vectors) is served from now on; the old one goes.
    let repo = w.scope("repo");
    let next = &v["inputs"]["next_repo_scope_key"];
    let (kid, key) = (s(&next["kid"]).to_string(), unhex32(s(&next["key"])));
    let (anthropic, e1) = w.row(&repo_scope(&v), &kid, &key, "ANTHROPIC_API_KEY", 4, "sk-ant-rotated");
    let (base_url, e2) = w.row(&repo_scope(&v), &kid, &key, "ANTHROPIC_BASE_URL", 2, "https://gateway.example.com/anthropic");
    let rotated = w.manifest(repo, &kid, 6, vec![e1.clone(), e2]);
    let mut pins2: Vec<DirectoryPin> = pins.iter().filter(|p| p.scope_hmac != repo).cloned().collect();
    pins2.push(Writer::pin(&rotated));
    let rotation = json!({"v": 1, "base": won.body["hash"], "directory": w.directory(counter + 1, pins2.clone()),
        "manifests": [rotated], "rows": [anthropic, base_url]});
    let done = manage(&b, &genesis, Method::POST, "/commit", Some(rotation)).await;
    assert_eq!(done.status, StatusCode::OK, "{}", done.body);
    let answer = device(&a, HOST, "dev-1").await;
    let kids: BTreeSet<String> = answer.body["grants"]
        .as_array()
        .unwrap()
        .iter()
        .map(|g| Grant::parse(&base64(s(&g["signed"]["statement"])).unwrap()).unwrap().kid)
        .collect();
    assert_eq!(kids, BTreeSet::from(["1d2e3f40".into(), "2a3b4c5d".into(), kid.clone()]));
    let stored: i64 = sqlx::query_scalar("SELECT count(*) FROM cred_grants WHERE kid='3c4d5e6f'").fetch_one(&database.pool).await.unwrap();
    assert_eq!(stored, 0, "a grant rotated away stays");
    let name = e1.name_hmac;
    let manifest = read(&a, HOST, "dev-1", json!({"v": 1, "form": "manifests", "scopes": [repo.to_hex()]})).await;
    let value = read(&a, HOST, "dev-1", json!({"v": 1, "form": "value", "scope": repo.to_hex(), "name": name.to_hex()})).await;
    let row = &value.body["rows"][name.to_hex()];
    let asked = Asked { scope: repo_scope(&v), scope_hmac: repo, reference: "ANTHROPIC_API_KEY".into(), name_hmac: name };
    assert_eq!(host_reads(&answer.body, &manifest.body["manifests"][repo.to_hex()], row, &asked), "sk-ant-rotated");

    // A delete: the manifest stops listing a name, and its row goes with it.
    let fewer = w.manifest(repo, &kid, 7, vec![e1]);
    let fewer_pin = Writer::pin(&fewer);
    let mut pins3: Vec<DirectoryPin> = pins2.iter().filter(|p| p.scope_hmac != repo).cloned().collect();
    pins3.push(fewer_pin.clone());
    let deleted = manage(&a, &genesis, Method::POST, "/commit",
        Some(json!({"v": 1, "base": done.body["hash"], "directory": w.directory(counter + 2, pins3), "manifests": [fewer]}))).await;
    assert_eq!(deleted.status, StatusCode::OK, "{}", deleted.body);
    let gone = read(&b, HOST, "dev-1", json!({"v": 1, "form": "names", "scope": repo.to_hex(), "names": [v["rows"][3]["name_hmac"]]})).await;
    assert_eq!(gone.body, json!({"v": 1}));

    // The repo scope removed: its rows go, its manifest stays as the counter's mark.
    let global_only: Vec<DirectoryPin> = pins.iter().filter(|p| p.scope_hmac != repo).cloned().collect();
    let removed = manage(&a, &genesis, Method::POST, "/commit",
        Some(json!({"v": 1, "base": deleted.body["hash"], "directory": w.directory(counter + 3, global_only.clone())}))).await;
    assert_eq!(removed.status, StatusCode::OK, "{}", removed.body);
    let rows: i64 = sqlx::query_scalar("SELECT count(*) FROM cred_rows WHERE scope_hmac=$1")
        .bind(repo.0.to_vec())
        .fetch_one(&database.pool)
        .await
        .unwrap();
    assert_eq!(rows, 0);
    let state = manage(&a, &genesis, Method::GET, "", None).await;
    assert_eq!(hexs(&state.body, "manifests").len(), 2);
    assert_eq!(read(&b, HOST, "dev-1", json!({"v": 1, "form": "manifests", "scopes": [repo.to_hex()]})).await.body, json!({"v": 1}));
    // Its last manifest pinned again without being sent: refused, as its rows are gone.
    let mut repinned = global_only.clone();
    repinned.push(fewer_pin);
    let stale = manage(&a, &genesis, Method::POST, "/commit",
        Some(json!({"v": 1, "base": removed.body["hash"], "directory": w.directory(counter + 4, repinned)}))).await;
    assert_eq!(stale.status, StatusCode::CONFLICT, "{}", stale.body);
    assert!(stale.body["detail"].as_str().unwrap().contains("doesn't hold"), "{}", stale.body);
    // Made again, its manifest counter goes on from the last one.
    let (again, entry) = w.row(&repo_scope(&v), &kid, &key, "ANTHROPIC_API_KEY", 5, "sk-ant-again");
    let restart = w.manifest(repo, &kid, 7, vec![entry.clone()]);
    let mut pins4 = global_only.clone();
    pins4.push(Writer::pin(&restart));
    let refused = manage(&a, &genesis, Method::POST, "/commit", Some(json!({"v": 1, "base": removed.body["hash"],
        "directory": w.directory(counter + 4, pins4), "manifests": [restart], "rows": [again.clone()]}))).await;
    assert_eq!(refused.status, StatusCode::CONFLICT, "{}", refused.body);
    let resumed = w.manifest(repo, &kid, 8, vec![entry]);
    let mut pins5 = global_only;
    pins5.push(Writer::pin(&resumed));
    let accepted = manage(&a, &genesis, Method::POST, "/commit", Some(json!({"v": 1, "base": removed.body["hash"],
        "directory": w.directory(counter + 4, pins5), "manifests": [resumed], "rows": [again]}))).await;
    assert_eq!(accepted.status, StatusCode::OK, "{}", accepted.body);
    database.cleanup().await;
}

/// Atem's own history of writes (the vectors' `commits`, each built by the core's
/// commit builder on the state the one before left), each posted as one commit:
/// rows and manifests of several scopes at once, a row for some sessions only, a
/// scope's new key, a scope and a row deleted, the list of names. The Station
/// sees statements under hmacs, and takes each commit whole or not at all.
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_the_cores_commit_history_is_taken_one_whole_commit_at_a_time() {
    let database = TestDatabase::migrated(ENV, 4).await;
    let genesis = setup(&database).await;
    let app = replica(database.pool.clone());
    let v = vectors();
    assert_eq!(manage(&app, &genesis, Method::PUT, "/devices/dev-1", Some(Ceremony::dev1(&device_list()).upload())).await.status, StatusCode::OK);
    // Three cases are each built on another state than the one the history leaves.
    let (others, history): (Vec<&Value>, Vec<&Value>) = v["commits"]["cases"].as_array().unwrap().iter().partition(|case| {
        ["a_sessions_row_put_for_every_session", "a_new_index_key", "a_host_was_removed"].contains(&s(&case["name"]))
    });
    assert_eq!((history.len(), others.len()), (34, 3));
    let stale = others[0];
    let commit_of = |case: &Value, base: Value, grants: &[Value]| {
        let expect = &case["expect"];
        json!({"v": 1, "base": base, "directory": signed_hex(&expect["directory"]),
            "manifests": expect["manifests"].as_array().unwrap().iter().map(signed_hex).collect::<Vec<_>>(),
            "rows": expect["rows"].as_array().unwrap().iter().map(row_hex).collect::<Vec<_>>(),
            "grants": grants})
    };
    // dev-1's sealed grants: the first commit's three keys, then its own scope's.
    let sealed: Vec<Value> = v["commits"]["grants"].as_array().unwrap().iter().map(grant_hex).collect();
    let at = |row: &Value| (s(&row["scope_hmac"]).to_string(), s(&row["name_hmac"]).to_string());
    // The first commit writes two scopes. Without one of its rows, none of it is taken.
    let mut partial = commit_of(history[0], Value::Null, &sealed[..3]);
    partial["rows"].as_array_mut().unwrap().pop();
    let refused = manage(&app, &genesis, Method::POST, "/commit", Some(partial)).await;
    assert_eq!((refused.status, refused.body["detail"].clone()), (StatusCode::BAD_REQUEST, json!("a manifest lists a name with no row")));
    let nothing = manage(&app, &genesis, Method::GET, "", None).await;
    assert_eq!(nothing.body, json!({"v": 1, "directory": null, "manifests": {}}));
    let mut base = Value::Null;
    let mut left: BTreeMap<(String, String), Value> = BTreeMap::new();
    for &case in &history {
        let grants = match s(&case["name"]) {
            "first" => &sealed[..3],
            "for_two_sessions" => &sealed[3..],
            _ => &[],
        };
        let reply = manage(&app, &genesis, Method::POST, "/commit", Some(commit_of(case, base, grants))).await;
        assert_eq!(reply.status, StatusCode::OK, "{}: {}", case["name"], reply.body);
        base = reply.body["hash"].clone();
        let expect = &case["expect"];
        for row in expect["rows"].as_array().unwrap() {
            left.insert(at(row), row_hex(row));
        }
        for row in expect["deleted_rows"].as_array().unwrap() {
            left.remove(&at(row));
        }
        for scope in expect["deleted_scopes"].as_array().unwrap() {
            left.retain(|(of, _), _| of != s(scope));
        }
    }

    // A commit built on another directory changes nothing.
    let other = Hash32::of(&unhex(s(&stale["directory"]["statement"]))).to_hex();
    let refused = manage(&app, &genesis, Method::POST, "/commit", Some(commit_of(stale, json!(other), &[]))).await;
    assert_eq!((refused.status, refused.body["detail"].clone()), (StatusCode::CONFLICT, json!("the directory moved on; read it again")));
    let state = manage(&app, &genesis, Method::GET, "", None).await;
    assert_eq!(state.body["directory"], signed_hex(&history[33]["expect"]["directory"]));

    // The Station holds exactly the rows the history left, each as committed.
    let stored: i64 = sqlx::query_scalar("SELECT count(*) FROM cred_rows").fetch_one(&database.pool).await.unwrap();
    assert_eq!(stored as usize, left.len());
    for ((scope, name), row) in &left {
        let held = manage(&app, &genesis, Method::POST, "/read", Some(json!({"v": 1, "form": "values", "scope": scope, "names": [name]}))).await;
        assert_eq!(held.body["rows"][name], *row);
    }

    // dev-1 holds grants at the current kids: the index, global and its own scope.
    // The group's went with the key a host's leaving replaced.
    let answer = device(&app, HOST, "dev-1").await;
    let kids: BTreeSet<String> = answer.body["grants"]
        .as_array()
        .unwrap()
        .iter()
        .map(|g| Grant::parse(&base64(s(&g["signed"]["statement"])).unwrap()).unwrap().kid)
        .collect();
    assert_eq!(kids, BTreeSet::from(["1d2e3f40".into(), "2a3b4c5d".into(), "5e6f7081".into()]));
    // It reads the list of names as any row: global's `atem.names`.
    let global = Hash32::from_hex(s(&v["derived"]["scope_hmac_global"])).unwrap();
    let name = IndexKeys::derive(&unhex32(s(&v["inputs"]["index_key"]))).name_hmac(&global, "atem.names").unwrap();
    let asked = Asked { scope: Scope::Global, scope_hmac: global, reference: "atem.names".into(), name_hmac: name };
    let manifests = read(&app, HOST, "dev-1", json!({"v": 1, "form": "manifests", "scopes": [global.to_hex()]})).await;
    let value = read(&app, HOST, "dev-1", json!({"v": 1, "form": "value", "scope": global.to_hex(), "name": name.to_hex()})).await;
    let opened = host_opens(&answer.body, &manifests.body["manifests"][global.to_hex()], &value.body["rows"][name.to_hex()], &asked);
    let Content::Names(list) = opened else { panic!("not the list of names") };
    let written = history
        .iter()
        .rev()
        .find_map(|case| case["changes"].as_array().unwrap().iter().find(|change| change["change"] == "names"))
        .unwrap();
    let listed: Vec<&str> = written["content"]["entries"].as_array().unwrap().iter().map(|e| s(&e["ref"])).collect();
    assert_eq!(list.entries().iter().map(|e| e.reference().as_str()).collect::<Vec<_>>(), listed);
    database.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_grants_follow_the_hosts_certificate() {
    let database = TestDatabase::migrated(ENV, 2).await;
    let genesis = setup(&database).await;
    let app = replica(database.pool.clone());
    let w = Writer::new(device_list());
    let v = w.v.clone();
    let ceremony = Ceremony::dev1(&w.list);
    // No directory yet: nothing to grant against.
    assert_eq!(manage(&app, &genesis, Method::PUT, "/devices/dev-1", Some(ceremony.upload())).await.status, StatusCode::OK);
    let early = manage(&app, &genesis, Method::POST, "/grants", Some(json!({"v": 1, "grants": [grant_hex(&v["grants"][0])]}))).await;
    assert_eq!((early.status, early.body["detail"].clone()), (StatusCode::CONFLICT, json!("no directory yet")));
    // A commit past the remote API's usual 256 KiB.
    let mut without = vectors_commit(&v);
    without["grants"] = json!([]);
    let mut padded = serde_json::to_vec(&without).unwrap();
    padded.extend(std::iter::repeat_n(b' ', 300 << 10));
    let uri = format!("/api/remote/v1/logs/{genesis}/cred/commit");
    let committed = call(&app, Method::POST, &uri, Some("Bearer alice"), Some("application/json"), padded).await;
    assert_eq!(committed.status, StatusCode::OK, "{}", committed.body);
    assert_eq!(device(&app, HOST, "dev-1").await.body["grants"], json!([]));
    // Without a grant at its kid, a scope's manifest and rows aren't served, and nothing is logged.
    let repo = v["derived"]["scope_hmac_repo"].clone();
    let name = v["rows"][2]["name_hmac"].clone();
    assert_eq!(read(&app, HOST, "dev-1", json!({"v": 1, "form": "manifests", "scopes": [repo]})).await.body, json!({"v": 1}));
    assert_eq!(read(&app, HOST, "dev-1", json!({"v": 1, "form": "value", "scope": repo, "name": name})).await.body, json!({"v": 1}));
    assert_eq!(manage(&app, &genesis, Method::GET, "/fetches", None).await.body["fetches"], json!([]));
    // A backfill of the same certificate keeps grants; uploads add them, never lower.
    let all: Vec<Value> = v["grants"].as_array().unwrap().iter().map(grant_hex).collect();
    assert_eq!(manage(&app, &genesis, Method::POST, "/grants", Some(json!({"v": 1, "grants": all}))).await.status, StatusCode::OK);
    assert_eq!(manage(&app, &genesis, Method::PUT, "/devices/dev-1", Some(ceremony.upload())).await.status, StatusCode::OK);
    assert_eq!(device(&app, HOST, "dev-1").await.body["grants"].as_array().unwrap().len(), 3);
    // A certificate no longer bound to the host's newest add_host (it was removed and
    // added again): no grants until it is verified again.
    sqlx::query("UPDATE cred_devices SET host_trust_gen = host_trust_gen + 1 WHERE device_id='dev-1'").execute(&database.pool).await.unwrap();
    assert_eq!(device(&app, HOST, "dev-1").await.body["grants"], json!([]));
    assert_eq!(read(&app, HOST, "dev-1", json!({"v": 1, "form": "manifests", "scopes": [repo]})).await.body, json!({"v": 1}));
    assert_eq!(manage(&app, &genesis, Method::PUT, "/devices/dev-1", Some(ceremony.upload())).await.status, StatusCode::OK);
    assert_eq!(device(&app, HOST, "dev-1").await.body["grants"].as_array().unwrap().len(), 3);
    // Grants sealed to a device key other than the certificate's are never served.
    let set_device_pub = |key: Vec<u8>| sqlx::query("UPDATE cred_devices SET device_pub=$1 WHERE device_id='dev-1'").bind(key).execute(&database.pool);
    set_device_pub(vec![0x44; 32]).await.unwrap();
    assert_eq!(device(&app, HOST, "dev-1").await.body["grants"], json!([]));
    set_device_pub(ceremony.device_pub.to_vec()).await.unwrap();
    assert_eq!(device(&app, HOST, "dev-1").await.body["grants"].as_array().unwrap().len(), 3);
    let empty_upload = manage(&app, &genesis, Method::POST, "/grants", Some(json!({"v": 1, "grants": []}))).await;
    assert_eq!(empty_upload.status, StatusCode::BAD_REQUEST);
    // The host paired again with a new device key: grants sealed to the old one go.
    let renewed = Ceremony { device_pub: [0x33; 32], ..Ceremony::dev1(&w.list) };
    assert_eq!(manage(&app, &genesis, Method::PUT, "/devices/dev-1", Some(renewed.upload())).await.status, StatusCode::OK);
    assert_eq!(device(&app, HOST, "dev-1").await.body["grants"], json!([]));
    let stale = manage(&app, &genesis, Method::POST, "/grants", Some(json!({"v": 1, "grants": [grant_hex(&v["grants"][0])]}))).await;
    assert_eq!(stale.status, StatusCode::CONFLICT);
    let fresh = w.grant(None, s(&v["inputs"]["index_kid"]), &unhex32(s(&v["inputs"]["index_key"])), 7, [0x33; 32]);
    assert_eq!(manage(&app, &genesis, Method::POST, "/grants", Some(json!({"v": 1, "grants": [fresh]}))).await.status, StatusCode::OK);
    assert_eq!(device(&app, HOST, "dev-1").await.body["grants"].as_array().unwrap().len(), 1);
    database.cleanup().await;
}

struct Limited;

#[async_trait::async_trait]
impl SharedRateLimiter for Limited {
    fn backend_name(&self) -> &'static str {
        "test"
    }

    async fn hit(&self, bucket: &str, key: &str, limit: u64, _now: i64) -> Result<RateDecision, crate::cluster::StoreError> {
        assert_eq!((bucket, limit), ("cred-device", host::DEVICE_LIMIT_PER_MINUTE));
        assert!(key.ends_with("/dev-1"), "{key}");
        Ok(RateDecision::Limited { retry_after_secs: 17 })
    }
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_the_per_device_limit_answers_in_json_with_retry_after() {
    let database = TestDatabase::migrated(ENV, 2).await;
    let genesis = setup(&database).await;
    let app = replica_with(database.pool.clone(), Some(crate::relay::RelayHub::with_rate_limiter(Arc::new(Limited))));
    let limited = device(&app, HOST, "dev-1").await;
    assert_eq!((limited.status, limited.body.clone()), (StatusCode::TOO_MANY_REQUESTS, json!({"error": "rate_limited"})));
    assert_eq!(limited.headers["retry-after"], "17");
    // The fetch log keeps an entry a year after its last fetch.
    let now = chrono::Utc::now().timestamp_millis();
    let year = FETCH_LOG_DAYS * 24 * 60 * 60 * 1000;
    for (version, last) in [(1i64, now - year - 1), (2, now - 1000)] {
        sqlx::query("INSERT INTO cred_fetch_log (genesis_hash, device_id, scope_hmac, name_hmac, version, first_at, last_at, count)
                     VALUES ($1,'dev-1',$2,$2,$3,$4,$5,1)")
            .bind(&genesis)
            .bind(vec![1u8; 32])
            .bind(version)
            .bind(now - year - 5000)
            .bind(last)
            .execute(&database.pool)
            .await
            .unwrap();
    }
    collect_fetch_log(&database.pool, now).await.unwrap();
    let left: Vec<i64> = sqlx::query_scalar("SELECT last_at FROM cred_fetch_log").fetch_all(&database.pool).await.unwrap();
    assert_eq!(left, [now - 1000]);
    database.cleanup().await;
}
