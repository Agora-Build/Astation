use super::super::tests::{OWNER, PRINCIPAL};
use super::*;

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_builtin_verifier_inventory_rechecks_policy_before_delivery() {
    use crate::integration_checkpoint::PortalCheckpoint;
    use crate::integration_feed::PolicyStore;
    use crate::remote_api::recovery::verifier_replicas::InventoryError;

    let origin = "https://station-dev.agora.build";
    let (db, runtime, f) = super::super::tests::fixture_at_station("https://auth.example", None, origin).await;
    let recovery = &runtime.app.recovery;
    recovery.configure_delegated(origin, 1).await.unwrap();
    recovery.configure_verifier_replicas(r#"{"generation":1,"replica":"a","replicas":["a"]}"#).await.unwrap();
    let registry = recovery.verifier_replicas().unwrap();
    let genesis = f.log.genesis_hash().to_hex();
    let binding = &runtime.binding;
    let replicas = || registry.snapshot_for(&genesis, PRINCIPAL, Some(binding));
    assert_eq!(replicas().await, Err(InventoryError::Suspended));
    assert_eq!(registry.snapshot_for(&genesis, "foreign", Some(binding)).await.unwrap(), None);

    let peer = PolicyStore(db.reconnect(2).await);
    let prev = peer.load(binding).await.unwrap();
    let row = json!({"account":OWNER,"accountId":f.log.account_id(),"genesisHash":genesis,
        "bindingId":"binding-1","version":1,"bindingState":"bound"});
    let cut = json!({"cursor":0,"changes":[],"checkpoint":{"at":"2026-11-23T00:00:00.000Z",
        "integrations":[],"accounts":{"complete":true,"disabled":[]},"bindings":[row],"pendingReleases":[]}});
    let observed = PortalCheckpoint::parse(&serde_json::to_vec(&cut).unwrap(), binding).unwrap();
    let now = chrono::Utc::now().timestamp_millis();
    let mut stale = prev.apply_checkpoint(observed.clone(), now / 1000).unwrap();
    stale.record_completed_read(now - 60_000, now);
    peer.commit(&prev, &stale).await.unwrap();
    assert_eq!(replicas().await, Err(InventoryError::Suspended));
    let mut current = stale.apply_checkpoint(observed, now / 1000).unwrap();
    current.record_completed_read(now, now);
    peer.commit(&stale, &current).await.unwrap();
    assert!(replicas().await.unwrap().is_some());

    let release = json!({"changes":[{"id":1,"kind":"binding_released","integrationId":null,
        "state":null,"reason":"agora_build","at":"2026-11-23T00:00:00.000Z","releaseId":"release-1",
        "account":OWNER,"binding":{"accountId":f.log.account_id(),"genesisHash":genesis,
        "bindingId":"binding-1","version":1}}],"cursor":1,"integrations":[]});
    let mut rotated = binding.clone();
    rotated.report_client_id = "s-11234567890123456789012345".into();
    let empty = peer.load(&rotated).await.unwrap();
    let released = empty.apply(0, serde_json::from_value(release).unwrap(), now / 1000).unwrap();
    // Hold the root after the inventory transaction has taken its repeatable-read snapshot.
    let mut root_lock = db.pool.begin().await.unwrap();
    sqlx::query("SELECT 1 FROM remote_recovery_roots WHERE genesis_hash=$1 FOR UPDATE")
        .bind(&genesis).execute(&mut *root_lock).await.unwrap();
    let blocker: i32 = sqlx::query_scalar("SELECT pg_backend_pid()").fetch_one(&mut *root_lock).await.unwrap();
    let release_during_reads = async {
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            loop {
                let readers: i64 = sqlx::query_scalar(
                    "SELECT count(*) FROM pg_stat_activity WHERE $1=ANY(pg_blocking_pids(pid))"
                ).bind(blocker).fetch_one(&peer.0).await.unwrap();
                if readers >= 1 { break; }
                tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            }
        }).await.unwrap();
        peer.commit(&empty, &released).await.unwrap();
        root_lock.commit().await.unwrap();
    };
    let (replica_read, ()) = tokio::join!(replicas(), release_during_reads);
    assert_eq!(replica_read, Err(InventoryError::Suspended));
    assert_eq!(peer.load(binding).await.unwrap(), current);
    assert_eq!(replicas().await, Err(InventoryError::Suspended));
    assert_eq!(registry.snapshot_for(&genesis, "foreign", Some(binding)).await.unwrap(), None);
    peer.0.close().await;
    drop(runtime);
    db.cleanup().await;
}
