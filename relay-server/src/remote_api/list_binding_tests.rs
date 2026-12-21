use super::state;
use crate::{
    integration_checkpoint::Binding,
    integration_feed::{FeedBinding, PolicyCheckpoint, PolicyStore},
    remote_api::{push_ingress::tests::Fixture, recovery::RecoveryStore},
    station_integrations::tests::{attach_test_room_owner, OWNER},
};
use axum::{
    body::{to_bytes, Body},
    http::{header::CACHE_CONTROL, Request, StatusCode},
    Router,
};
use serde_json::{json, Value};
use std::sync::Arc;
use tower::ServiceExt;

const ORIGIN: &str = "https://station-dev.agora.build";
const OTHER: &str = "ab00000000000000000000000002";

fn app(store: Arc<RecoveryStore>) -> Router {
    Router::new().nest("/api/remote/v1", crate::remote_api::routes()).with_state(state(store))
}

async fn read(app: &Router, genesis: &str, login: Option<&str>) -> (StatusCode, Value) {
    let mut request = Request::get(format!("/api/remote/v1/logs/{genesis}/binding"));
    if let Some(login) = login {
        request = request.header("authorization", format!("Bearer {login}"));
    }
    let response = app.clone().oneshot(request.body(Body::empty()).unwrap()).await.unwrap();
    assert_eq!(response.headers()[CACHE_CONTROL], "no-store");
    let status = response.status();
    let body = to_bytes(response.into_body(), 4096).await.unwrap();
    (status, serde_json::from_slice(&body).unwrap())
}

fn binding(state: &str, version: Option<u64>) -> (StatusCode, Value) {
    (StatusCode::OK, json!({"binding": state, "version": version}))
}

#[tokio::test]
async fn only_the_lists_owner_reads_its_binding_and_a_station_without_policy_needs_none() {
    let store = RecoveryStore::memory();
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    f.publish(&store).await;
    let app = app(store);
    let genesis = f.log.genesis_hash().to_hex();
    assert_eq!(read(&app, &genesis, Some("alice")).await, binding("not_required", None));
    let (status, body) = read(&app, &genesis, None).await;
    assert_eq!((status, &body["error"]["code"]), (StatusCode::UNAUTHORIZED, &json!("account_login_required")));
    let (status, body) = read(&app, &genesis, Some("bob")).await;
    assert_eq!((status, &body["error"]["code"]), (StatusCode::NOT_FOUND, &json!("recovery_record_not_found")));
    let (status, _) = read(&app, &genesis.to_uppercase(), Some("alice")).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    let (status, _) = read(&app, &"0".repeat(64), Some("alice")).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}

async fn commit(policy: &PolicyStore, previous: &mut PolicyCheckpoint, row: Option<Binding>, fresh: bool) {
    let now = chrono::Utc::now().timestamp_millis();
    let mut snapshot = previous.portal_snapshot.clone().unwrap();
    snapshot.bindings = Some(row.into_iter().collect());
    let mut next = previous.apply_checkpoint(snapshot, now / 1000).unwrap();
    next.record_completed_read(if fresh { now } else { now - 61_000 }, now);
    policy.commit(previous, &next).await.unwrap();
    *previous = next;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_list_binding_is_bound_only_to_the_signed_in_owners_account() {
    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    store.configure_delegated(ORIGIN, 1).await.unwrap();
    attach_test_room_owner(&store, ORIGIN).await;
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    f.publish(&store).await;
    let genesis = f.log.genesis_hash().to_hex();
    let station = app(store);

    assert_eq!(read(&station, &genesis, Some("alice")).await, binding("never_bound", None));
    assert_eq!(read(&station, &genesis, Some("bob")).await.0, StatusCode::NOT_FOUND);
    assert_eq!(read(&station, &genesis, None).await.0, StatusCode::UNAUTHORIZED);

    let portal = FeedBinding {
        issuer: "https://auth.example".into(),
        portal_origin: "https://portal.example".into(),
        station_origin: ORIGIN.into(),
        report_client_id: "s-01234567890123456789012345".into(),
    };
    let policy = PolicyStore(db.pool.clone());
    let mut previous = policy.load(&portal).await.unwrap();
    let row = |account: &str, state: &str, version: u64| Binding {
        account: account.into(),
        account_id: f.log.account_id().into(),
        genesis_hash: genesis.clone(),
        binding_id: format!("binding-{version}"),
        binding_state: state.into(),
        version,
    };
    for (account, state, version, fresh, expected) in [
        (OWNER, "bound", 1, true, binding("bound", Some(1))),
        (OTHER, "bound", 2, true, binding("other_account", Some(2))),
        (OTHER, "released", 3, true, binding("unbound", Some(3))),
        (OWNER, "bound", 4, false, binding("unavailable", None)),
    ] {
        commit(&policy, &mut previous, Some(row(account, state, version)), fresh).await;
        assert_eq!(read(&station, &genesis, Some("alice")).await, expected, "{state} to {account}");
        assert_eq!(read(&station, &genesis, Some("bob")).await.0, StatusCode::NOT_FOUND);
    }
    commit(&policy, &mut previous, Some(row(OWNER, "bound", 5)), true).await;
    assert_eq!(read(&station, &genesis, Some("alice")).await, binding("bound", Some(5)));

    // The same storage served by a Station without the built-in route policy.
    let plain = app(RecoveryStore::postgres(db.pool.clone()));
    assert_eq!(read(&plain, &genesis, Some("alice")).await, binding("not_required", None));
    assert_eq!(read(&plain, &genesis, Some("bob")).await.0, StatusCode::NOT_FOUND);
    db.cleanup().await;
}
