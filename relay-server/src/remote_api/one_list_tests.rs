//! One device list per account, and an operator ending a list so its account can start over.
use super::{fresh_start_tests::rows, HostBinding, HostRouteError, Operation, RecoveryStore, Reply};
use crate::{
    cluster::ConnRef,
    remote_api::{host_route_tests::proof, push_ingress::tests::Fixture},
    test_database::TestDatabase,
};
use atem_client::{host_route::HostChallenge, membership::Head, Hash32};
use axum::http::StatusCode;
use serde_json::{json, Value};

const ANOTHER: (StatusCode, Option<&str>) = (StatusCode::CONFLICT, Some("account_has_device_list"));
const ENDED: (StatusCode, Option<&str>) = (StatusCode::CONFLICT, Some("device_list_ended"));
const STORED: (StatusCode, Option<&str>) = (StatusCode::OK, None);
const UNKNOWN: (StatusCode, Option<&str>) = (StatusCode::NOT_FOUND, Some("recovery_record_not_found"));

pub(super) fn first_entry(f: &Fixture) -> Operation {
    let entry = f.log.entry(1).unwrap().clone();
    Operation::Append { entry, expected: Head { seq: 0, hash: Hash32([0; 32]) } }
}

fn answer(reply: &Reply) -> (StatusCode, Option<&str>) {
    (reply.0, reply.1 .0["error"]["code"].as_str())
}

async fn start(store: &RecoveryStore, f: &Fixture, login: &str) -> Reply {
    store.perform(&f.log.genesis_hash().to_hex(), login, first_entry(f)).await
}

async fn read(store: &RecoveryStore, f: &Fixture, login: &str) -> Reply {
    store.perform(&f.log.genesis_hash().to_hex(), login, Operation::Entries { after: 0 }).await
}

async fn a_second_list_is_refused(store: &RecoveryStore) {
    let list = Fixture::new(1_700_000_000_000);
    list.publish_for(store, "alice").await;
    assert_eq!(answer(&start(store, &list, "alice").await), STORED, "the same first entry again");

    let same_account = Fixture::new(1_700_000_001_000);
    let other_account = Fixture::for_account("account-other", 1_700_000_001_000);
    assert_eq!(answer(&start(store, &other_account, "alice").await), ANOTHER, "the same login");
    assert_eq!(answer(&start(store, &same_account, "bob").await), ANOTHER, "another login, the same data account");
    for (refused, login) in [(&other_account, "alice"), (&same_account, "bob")] {
        assert_eq!(answer(&read(store, refused, login).await), UNKNOWN);
    }
    assert_eq!(answer(&start(store, &other_account, "bob").await), STORED, "another login and data account");
    assert_eq!(read(store, &list, "alice").await.1 .0["head"]["seq"], 2);
}

#[tokio::test]
async fn an_account_has_one_list_in_memory() {
    a_second_list_is_refused(&RecoveryStore::memory()).await;
}

#[tokio::test]
#[ignore = "requires a local isolated Postgres test database"]
async fn postgres_an_account_has_one_list() {
    let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    a_second_list_is_refused(&RecoveryStore::postgres(database.pool.clone())).await;
    database.cleanup().await;
}

#[tokio::test]
#[ignore = "requires a local isolated Postgres test database"]
async fn postgres_of_two_first_entries_at_once_one_is_stored() {
    let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let list = |account: &str, created| Fixture::for_account(account, created);
    let pairs = [
        ("one login", (list("account-a", 1), "alice"), (list("account-b", 2), "alice")),
        ("one data account", (list("account-c", 1), "bob"), (list("account-c", 2), "carol")),
    ];
    for (case, (first, first_login), (second, second_login)) in pairs {
        let replicas = [RecoveryStore::postgres(database.pool.clone()), RecoveryStore::postgres(database.reconnect(1).await)];
        // Neither can look for other lists until both have arrived.
        let mut hold = database.pool.begin().await.unwrap();
        sqlx::query("LOCK TABLE ended_device_lists IN ACCESS EXCLUSIVE MODE").execute(&mut *hold).await.unwrap();
        let release = async {
            tokio::time::sleep(std::time::Duration::from_millis(300)).await;
            hold.rollback().await.unwrap();
        };
        let (a, b, ()) = tokio::join!(start(&replicas[0], &first, first_login), start(&replicas[1], &second, second_login), release);
        let mut answers = [answer(&a), answer(&b)];
        answers.sort();
        assert_eq!(answers, [STORED, ANOTHER], "{case}");
    }
    assert_eq!(rows(&database.pool, "remote_recovery_roots").await, 2);
    database.cleanup().await;
}

async fn admit(store: &RecoveryStore, f: &Fixture) -> Result<(HostBinding, Value), HostRouteError> {
    let challenge = HostChallenge::new("phone");
    let text = proof(&f.keys, &f.host_key, &f.log, &challenge, "host-a").to_string();
    store.admit_host(&text, challenge.nonce, "phone", "host-a", ConnRef::new("connection-1", "local")).await
}

/// The operator's statement, as DEPLOY.md gives it.
fn end_list(genesis: &str) -> String {
    let deploy = include_str!("../../../DEPLOY.md");
    let start = deploy.find("WITH ended AS (").unwrap();
    let statement = &deploy[start..start + deploy[start..].find("```").unwrap()];
    assert_eq!(statement.matches("<genesis hash>").count(), 1);
    statement.replace("<genesis hash>", genesis)
}

#[tokio::test]
#[ignore = "requires a local isolated Postgres test database"]
async fn postgres_an_account_whose_list_an_operator_ended_starts_over() {
    let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let pool = &database.pool;
    let store = RecoveryStore::postgres(pool.clone());
    let lost = Fixture::new(1_700_000_000_000);
    let genesis = lost.log.genesis_hash().to_hex();
    lost.publish_for(&store, "alice").await;
    let kept = Fixture::for_account("account-other", 1_700_000_000_000);
    kept.publish_for(&store, "bob").await;
    let (route, _) = admit(&store, &lost).await.unwrap();
    for account in ["account-test", "account-other"] {
        sqlx::query("INSERT INTO data_account_encryption (data_account, mode, kid, updated_at) VALUES ($1, 'on', '0123abcd', 1)")
            .bind(account).execute(pool).await.unwrap();
    }
    for list in [&lost, &kept] {
        let genesis = list.log.genesis_hash().to_hex();
        sqlx::query("INSERT INTO station_integration_provisioning (binding, integration_id, context) VALUES ('portal', $1, $2)")
            .bind(&genesis).bind(json!({"genesis": genesis}).to_string()).execute(pool).await.unwrap();
    }

    assert_eq!(sqlx::query(&end_list(&genesis)).execute(pool).await.unwrap().rows_affected(), 1);

    // Its devices are answered as for a list that doesn't exist.
    assert_eq!(answer(&read(&store, &lost, "alice").await), UNKNOWN);
    assert!(store.directory(&genesis).await.unwrap().is_none());
    assert!(store.with_host_route(&route, || async {}).await.is_none());
    let refused = admit(&store, &lost).await;
    assert!(matches!(&refused, Err(HostRouteError::Refused(reply)) if reply["code"] == "unknown_host"), "{refused:?}");
    // It can't start again, from any login.
    for login in ["alice", "bob", "carol"] {
        assert_eq!(answer(&start(&store, &lost, login).await), ENDED);
    }

    // The account starts a new list, under a new account key.
    let fresh = Fixture::new(1_700_000_001_000);
    fresh.publish_for(&store, "alice").await;
    assert_eq!(read(&store, &fresh, "alice").await.1 .0["head"]["seq"], 2);
    let keyed: Vec<String> = sqlx::query_scalar("SELECT data_account FROM data_account_encryption").fetch_all(pool).await.unwrap();
    assert_eq!(keyed, ["account-other"]);
    assert_eq!(answer(&start(&store, &lost, "alice").await), ENDED);
    // The other account keeps its list.
    assert_eq!(read(&store, &kept, "bob").await.1 .0["head"]["seq"], 2);
    let provisioned: Vec<String> =
        sqlx::query_scalar("SELECT integration_id FROM station_integration_provisioning").fetch_all(pool).await.unwrap();
    assert_eq!(provisioned, [kept.log.genesis_hash().to_hex()]);
    assert_eq!(sqlx::query(&end_list(&genesis)).execute(pool).await.unwrap().rows_affected(), 0, "nothing left to end");
    database.cleanup().await;
}
