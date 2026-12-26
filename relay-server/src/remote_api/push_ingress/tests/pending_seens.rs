use super::*;
use crate::test_database::TestDatabase;
use atem_client::push::MAX_PENDING_SEENS;

fn approval_id(number: usize) -> String {
    format!("aaaaaaaa-aaaa-4aaa-8aaa-{number:012x}")
}

fn historical_seen(f: &Fixture, number: usize, created: u64, received: u64) -> Value {
    let mut key = f.key.clone();
    key.approval_id = approval_id(number);
    let seen = push::seen(&f.keys, &f.host_key, &key, created, "phone", created + 1).unwrap();
    let receipt = Seen::verify(&seen, &f.log).unwrap().identity().to_ack();
    json!({
        "object":seen.to_json(), "ack":receipt, "accepted":true, "code":"pending",
        "received_at":received, "retain_until":created + PENDING_SEEN_MS
    })
}

async fn seed(db: &TestDatabase, f: &Fixture, events: Vec<Value>) {
    sqlx::query("UPDATE remote_recovery_roots SET state=jsonb_set(state,'{push,events}',$2) WHERE genesis_hash=$1")
        .bind(f.log.genesis_hash().to_hex()).bind(json!(events)).execute(&db.pool).await.unwrap();
}

async fn indexed(db: &TestDatabase, owner: &str) -> Vec<String> {
    sqlx::query_scalar("SELECT receipt->>'approval_id' FROM station_pending_seens WHERE account_subject=$1 ORDER BY arrival")
        .bind(owner).fetch_all(&db.pool).await.unwrap()
}

#[tokio::test]
#[ignore = "requires a local isolated Postgres test database"]
async fn postgres_account_pending_seen_migrates_and_evicts_across_replicas() {
    let db = TestDatabase::new("RECOVERY_TEST_DATABASE_URL", 4).await;
    sqlx::raw_sql(include_str!(
        "../../../../migrations/0009_remote_recovery.sql"
    ))
    .execute(&db.pool)
    .await
    .unwrap();
    let store = RecoveryStore::postgres(db.pool.clone());
    let now = chrono::Utc::now().timestamp_millis() as u64;
    let mut first = Fixture::new(now - 2000);
    let mut second = Fixture::new(now - 1000);
    let other = Fixture::new(now);
    // The Station refuses a login's second list now; this database is from before that.
    first.insert_for(&db.pool, "alice").await;
    second.insert_for(&db.pool, "alice").await;
    // This account even uses the same signed account_id and device name.
    other.insert_for(&db.pool, "bob").await;

    let mut events = vec![historical_seen(
        &first,
        0,
        now - PENDING_SEEN_MS - 1,
        now - 5000,
    )];
    for number in 1..MAX_PENDING_SEENS {
        events.push(historical_seen(
            &first,
            number,
            first.created,
            first.created + number as u64,
        ));
    }
    seed(&db, &first, events).await;
    seed(
        &db,
        &second,
        vec![
            historical_seen(&second, 256, second.created, second.created),
            historical_seen(&second, 257, second.created, second.created + 1),
        ],
    )
    .await;
    seed(
        &db,
        &other,
        vec![historical_seen(&other, 1, other.created, other.created)],
    )
    .await;
    sqlx::raw_sql(include_str!(
        "../../../../migrations/0052_account_pending_seen.sql"
    ))
    .execute(&db.pool)
    .await
    .unwrap();
    assert_eq!(
        indexed(&db, "alice").await,
        (2..=257).map(approval_id).collect::<Vec<_>>()
    );

    let replica = RecoveryStore::postgres(db.reconnect(3).await);
    first.key.approval_id = approval_id(258);
    second.key.approval_id = approval_id(259);
    // Force a write failure on the old root only. The new root, its ACK and
    // the pending index must roll back together.
    let old_root = first.log.genesis_hash().to_hex();
    let reject_eviction = format!(
        "ALTER TABLE remote_recovery_roots ADD CONSTRAINT refuse_eviction CHECK \
         (genesis_hash <> '{old_root}' OR state#>'{{push,events}}' @> \
          '[{{\"ack\":{{\"approval_id\":\"{}\"}}}}]') NOT VALID",
        approval_id(2)
    );
    sqlx::query(&reject_eviction)
        .execute(&db.pool)
        .await
        .unwrap();
    assert!(replica.push(second.ingress(second.seen())).await.is_none());
    assert_eq!(
        indexed(&db, "alice").await,
        (2..=257).map(approval_id).collect::<Vec<_>>()
    );
    sqlx::query("ALTER TABLE remote_recovery_roots DROP CONSTRAINT refuse_eviction")
        .execute(&db.pool)
        .await
        .unwrap();
    let (a, b) = tokio::join!(
        store.push(first.ingress(first.seen())),
        replica.push(second.ingress(second.seen()))
    );
    assert_eq!(a.unwrap()["code"], "pending");
    assert_eq!(b.unwrap()["code"], "pending");
    let retained = indexed(&db, "alice").await;
    assert_eq!(retained.len(), MAX_PENDING_SEENS);
    assert_eq!(retained[0], approval_id(4));
    assert!(retained.contains(&approval_id(258)) && retained.contains(&approval_id(259)));
    assert_eq!(indexed(&db, "bob").await, [approval_id(1)]);

    // Retry from a fresh pool. The old signed bytes must be gone from the root:
    // a late open for the evicted ID has no seen to apply.
    let restarted = RecoveryStore::postgres(db.reconnect(2).await);
    first.key.approval_id = approval_id(1);
    assert_eq!(
        restarted.push(first.ingress(first.open())).await.unwrap()["code"],
        "accepted"
    );
    assert_eq!(
        restarted.push(first.ingress(first.seen())).await.unwrap()["code"],
        "applied"
    );
    // A late open for a retained seen consumes exactly one slot, and its retry
    // through the other replica cannot change the remaining arrival order.
    second.key.approval_id = approval_id(256);
    let open = second.open();
    assert_eq!(
        store.push(second.ingress(open.clone())).await.unwrap()["code"],
        "accepted"
    );
    assert_eq!(
        replica.push(second.ingress(open)).await.unwrap()["code"],
        "idempotent"
    );
    second.key.approval_id = approval_id(257);
    assert_eq!(
        replica
            .push(second.ingress(second.resolved()))
            .await
            .unwrap()["code"],
        "accepted"
    );
    let after = indexed(&db, "alice").await;
    assert_eq!(
        after,
        retained
            .into_iter()
            .filter(|id| id != &approval_id(256) && id != &approval_id(257))
            .collect::<Vec<_>>()
    );
    assert_eq!(indexed(&db, "bob").await, [approval_id(1)]);
    // Simulate collection of the matching open and resolution by a replica
    // using the original root format. Neither settled seen may re-enter.
    sqlx::query("UPDATE remote_recovery_roots SET state=jsonb_set(state,'{push,events}', \
        (SELECT jsonb_agg(e ORDER BY ord) FROM jsonb_array_elements(state#>'{push,events}') \
         WITH ORDINALITY AS events(e, ord) WHERE e#>>'{ack,kind}' <> 'hint')) WHERE genesis_hash=$1")
        .bind(second.log.genesis_hash().to_hex()).execute(&db.pool).await.unwrap();
    assert_eq!(indexed(&db, "alice").await, after);
    let mut owner_lock = db.pool.begin().await.unwrap();
    let lock_owner = "SELECT pg_advisory_xact_lock(hashtextextended('alice', \
                      'remote_recovery_roots'::regclass::oid::bigint))";
    sqlx::query(lock_owner)
        .execute(&mut *owner_lock)
        .await
        .unwrap();
    let legacy_event = historical_seen(&second, 260, second.created, now);
    let legacy_write = "UPDATE remote_recovery_roots SET state=jsonb_set(state,'{push,events}', \
        state#>'{push,events}' || jsonb_build_array($1::jsonb)) WHERE genesis_hash=$2";
    let failed = tokio::time::timeout(
        std::time::Duration::from_secs(2),
        sqlx::query(legacy_write)
            .bind(&legacy_event)
            .bind(second.log.genesis_hash().to_hex())
            .execute(&db.pool),
    )
    .await
    .expect("old replica waited while holding the root")
    .unwrap_err();
    assert_eq!(
        failed.as_database_error().unwrap().code().as_deref(),
        Some("40001")
    );
    owner_lock.rollback().await.unwrap();
    // A second Station schema on the same Postgres instance may use the
    // same account subject without sharing this Station's pending-seen lock.
    let mut isolated = db.pool.begin().await.unwrap();
    sqlx::query("CREATE TEMP TABLE remote_recovery_roots (id integer) ON COMMIT DROP")
        .execute(&mut *isolated)
        .await
        .unwrap();
    sqlx::query(lock_owner)
        .execute(&mut *isolated)
        .await
        .unwrap();
    sqlx::query(legacy_write)
        .bind(legacy_event)
        .bind(second.log.genesis_hash().to_hex())
        .execute(&db.pool)
        .await
        .unwrap();
    isolated.rollback().await.unwrap();
    assert_eq!(indexed(&db, "alice").await.last(), Some(&approval_id(260)));
    drop((store, replica, restarted));
    db.cleanup().await;
}
