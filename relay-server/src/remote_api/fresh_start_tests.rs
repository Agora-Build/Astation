//! Migration 0068, the fresh start of v0.20.0: what it ends, what it keeps, and
//! what a device that still holds an earlier list is told afterwards.
use super::{one_list_tests::first_entry, HostRouteError, Operation, RecoveryStore};
use crate::{
    cluster::ConnRef,
    remote_api::{host_route_tests::proof, push_ingress::tests::Fixture},
    test_database::TestDatabase,
};
use atem_client::host_route::HostChallenge;
use axum::http::StatusCode;

/// Bound to an earlier list, its account key or an earlier message shape, under the
/// names the tables had then.
const ENDED: &[&str] = &[
    "cred_devices",
    "cred_directory",
    "cred_fetch_log",
    "cred_grants",
    "cred_manifests",
    "cred_rows",
    "data_account_encryption",
    "memories",
    "project_repos",
    "remote_recovery_roots",
    "session_bindings",
    "skill_versions",
    "station_applied_binding_releases",
    "station_binding_challenges",
    "station_binding_release_requests",
    "station_binding_room_consents",
    "station_custody_challenges",
    "station_custody_slots",
    "station_delegated_copy_reservations",
    "station_delegated_native_recovery",
    "station_delegated_observed_reservations",
    "station_delegated_recovered_stops",
    "station_delegated_recovery_memberships",
    "station_delegated_recovery_plans",
    "station_delegated_recovery_signatures",
    "station_delegated_replacement_feeds",
    "station_delegated_service_components",
    "station_delegated_service_drafts",
    "station_delegated_signer_challenges",
    "station_delegated_signer_reports",
    "station_delegated_snapshot_stops",
    "station_host_links",
    "station_host_locks",
    "station_host_mail",
    "station_host_mailboxes",
    "station_integration_provisioning",
    "station_manager_account_states",
    "station_manager_accounts",
    "station_manager_handoffs",
    "station_manager_offers",
    "station_manager_presence",
    "station_manager_requests",
    "station_native_binding_transitions",
    "station_outcome_push_outbox",
    "station_outcome_push_stages",
    "station_pending_seens",
    "station_proved_room_owners",
    "station_room_proofs",
    "station_service_keys",
    "station_verifier_replicas",
    "station_verifier_rosters",
    "vault_entries",
    "vaults",
];

/// The Station's own state, sign-in and device identity, and what Portal provisioned.
const KEPT: &[&str] = &[
    "account_identities",
    "account_merge_requests",
    "astation_accounts",
    "astation_keys",
    "device_push_tokens",
    "station_delegated_availability_fences",
    "station_delegated_recovery",
    "station_delegated_report_resumptions",
    "station_delegated_reporting",
    "station_delegated_reporting_history",
    "station_integration_feed_poll",
    "station_integration_policy",
    "station_integration_quota",
    "station_link_key",
];

pub(super) async fn rows(pool: &sqlx::PgPool, table: &str) -> i64 {
    sqlx::query_scalar(&format!("SELECT count(*) FROM {table}")).fetch_one(pool).await.unwrap()
}

#[tokio::test]
#[ignore = "requires a local isolated Postgres test database"]
async fn postgres_fresh_start_ends_every_earlier_list_and_a_new_list_starts() {
    let database = TestDatabase::new("RECOVERY_TEST_DATABASE_URL", 4).await;
    let pool = &database.pool;
    let migrations = sqlx::migrate!("./migrations");
    let fresh_start = migrations.iter().find(|m| m.version == 68).unwrap();
    for migration in migrations.iter().filter(|m| m.version < 68) {
        sqlx::raw_sql(&migration.sql).execute(pool).await.unwrap();
    }
    let store = RecoveryStore::postgres(pool.clone());
    let now = chrono::Utc::now().timestamp_millis() as u64;
    let earlier = Fixture::new(now - 1000);
    earlier.insert_for(pool, "alice").await;
    let genesis = earlier.log.genesis_hash().to_hex();
    sqlx::raw_sql(&include_str!("fixtures/fresh-start-rows.sql").replace("{genesis}", &genesis))
        .execute(pool)
        .await
        .unwrap();

    // Every table is ended or kept, and holds a row for the migration to meet.
    let tables: Vec<String> =
        sqlx::query_scalar("SELECT tablename::text FROM pg_tables WHERE schemaname = current_schema() ORDER BY 1")
            .fetch_all(pool)
            .await
            .unwrap();
    let mut listed: Vec<&str> = ENDED.iter().chain(KEPT).copied().collect();
    listed.sort_unstable();
    assert_eq!(tables, listed);
    for table in &tables {
        assert!(rows(pool, table).await > 0, "{table} holds no row before the migration");
    }

    sqlx::raw_sql(&fresh_start.sql).execute(pool).await.unwrap();

    for table in ENDED {
        assert_eq!(rows(pool, table).await, 0, "{table}");
    }
    for table in KEPT {
        assert!(rows(pool, table).await > 0, "{table}");
    }
    let ended: Vec<String> = sqlx::query_scalar("SELECT genesis_hash FROM ended_device_lists").fetch_all(pool).await.unwrap();
    assert_eq!(ended, [genesis.clone()]);
    // The list's promoted manager is back in its own data account; a merged group stays.
    let accounts: Vec<(String, String)> =
        sqlx::query_as("SELECT astation_id, data_account FROM astation_accounts ORDER BY 1").fetch_all(pool).await.unwrap();
    let accounts: Vec<_> = accounts.iter().map(|(device, account)| (device.as_str(), account.as_str())).collect();
    assert_eq!(
        accounts,
        [("account-test", "account-test"), ("desk-a", "desk-a"), ("desk-b", "desk-a"), ("tablet", "tablet")]
    );

    // An app that still holds the earlier list reads 404, and can neither append to it nor start it again.
    let read = store.perform(&genesis, "alice", Operation::Entries { after: 0 }).await;
    assert_eq!((read.0, read.1 .0["error"]["code"].as_str()), (StatusCode::NOT_FOUND, Some("recovery_record_not_found")));
    let head = earlier.log.head();
    let last = earlier.log.entry(head.seq).unwrap().clone();
    let previous = earlier.log.entry(head.seq - 1).unwrap();
    let expected = atem_client::membership::Head { seq: previous.seq, hash: last.prev_hash };
    let append = store.perform(&genesis, "alice", Operation::Append { entry: last, expected }).await;
    assert_eq!((append.0, append.1 .0["error"]["code"].as_str()), (StatusCode::BAD_REQUEST, Some("invalid_recovery_record")));
    let first = store.perform(&genesis, "alice", first_entry(&earlier)).await;
    assert_eq!((first.0, first.1 .0["error"]["code"].as_str()), (StatusCode::CONFLICT, Some("device_list_ended")));
    // Its host's route proof is refused as an unknown host.
    let challenge = HostChallenge::new("phone");
    let refused = store
        .admit_host(
            &proof(&earlier.keys, &earlier.host_key, &earlier.log, &challenge, "host-a").to_string(),
            challenge.nonce,
            "phone",
            "host-a",
            ConnRef::new("connection-1", "local"),
        )
        .await;
    assert!(
        matches!(&refused, Err(HostRouteError::Refused(reply))
            if reply["op"] == "host_route_refused" && reply["code"] == "unknown_host"),
        "{refused:?}"
    );

    // A new list starts, and its host is admitted.
    let fresh = Fixture::new(now);
    let fresh_genesis = fresh.log.genesis_hash().to_hex();
    assert_ne!(fresh_genesis, genesis);
    fresh.publish(&store).await;
    let read = store.perform(&fresh_genesis, "alice", Operation::Entries { after: 0 }).await;
    assert_eq!((read.0, &read.1 .0["head"]["seq"]), (StatusCode::OK, &serde_json::json!(2)));
    let challenge = HostChallenge::new("phone");
    store
        .admit_host(
            &proof(&fresh.keys, &fresh.host_key, &fresh.log, &challenge, "host-a").to_string(),
            challenge.nonce,
            "phone",
            "host-a",
            ConnRef::new("connection-2", "local"),
        )
        .await
        .unwrap();
    database.cleanup().await;
}
