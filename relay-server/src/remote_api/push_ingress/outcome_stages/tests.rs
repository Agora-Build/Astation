use super::*;
use crate::{
    push_tokens::{PushPlatform, PushRegistration},
    remote_api::push_ingress::tests::Fixture,
    test_database::TestDatabase,
};
use atem_client::push::DeviceClass;
use serde_json::json;

fn mobile(generation: &str) -> Destination {
    Destination {
        token: RegisteredPushToken {
            device_id: "phone".into(),
            generation: generation.into(),
            registration: PushRegistration {
                platform: PushPlatform::Fcm,
                token: "t".repeat(64),
            },
        },
        availability: RecipientInfo {
            class: DeviceClass::Mobile,
            connected: false,
            immediate_mobile: true,
        },
    }
}

const ALERT: &str = "70000000-1111-4111-8111-111111111111";

#[cfg(feature = "delegated-host-work")]
#[tokio::test]
#[ignore = "requires an isolated Postgres database"]
async fn postgres_delegated_outcome_stages_stop_for_transfer_disable_and_restored_generation() {
    use crate::{
        integration_checkpoint::Binding,
        integration_feed::{FeedBinding, PolicyStore},
        station_integrations::tests::{attach_test_room_owner, OWNER},
    };
    let db = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let store = recovery::RecoveryStore::postgres(db.pool.clone());
    let station = "https://station-dev.agora.build";
    store.configure_delegated(station, 1).await.unwrap();
    attach_test_room_owner(&store, station).await;
    let f = Fixture::new(recovery::now().wall_ms);
    f.publish(&store).await;
    store
        .push(f.ingress(f.alert(ALERT, f.created, "phone")))
        .await
        .unwrap();
    let candidate = page(&db.pool, None).await.unwrap().pop().unwrap();
    let binding = FeedBinding {
        issuer: "https://auth.example".into(),
        portal_origin: "https://portal.example".into(),
        station_origin: station.into(),
        report_client_id: "s-01234567890123456789012345".into(),
    };
    let policies = PolicyStore(db.pool.clone());
    let mut policy = policies.load(&binding).await.unwrap();
    let other = "ab11111111111111111111111111";
    for (version, owner, disabled, allowed) in [
        (1, OWNER, false, true),
        (2, other, false, false),
        (3, OWNER, true, false),
    ] {
        let mut snapshot = policy.portal_snapshot.clone().unwrap();
        snapshot.bindings = Some(vec![Binding {
            account: owner.into(),
            account_id: f.log.account_id().into(),
            genesis_hash: candidate.genesis_hash.clone(),
            binding_id: "binding-a".into(),
            binding_state: "bound".into(),
            version,
        }]);
        snapshot.accounts.as_mut().unwrap().disabled =
            if disabled { vec![OWNER.into()] } else { vec![] };
        let now = chrono::Utc::now().timestamp_millis();
        let mut next = policy.apply_checkpoint(snapshot, now / 1000).unwrap();
        next.record_completed_read(now, now);
        policies.commit(&policy, &next).await.unwrap();
        let mut tx = db.pool.begin().await.unwrap();
        assert_eq!(
            authorized_alert(&store, &mut tx, &candidate, None)
                .await
                .unwrap()
                .is_some(),
            allowed
        );
        tx.commit().await.unwrap();
        policy = next;
    }
    sqlx::query("UPDATE station_delegated_recovery SET generation=generation+1, ready=false WHERE origin=$1")
        .bind(station).execute(&db.pool).await.unwrap();
    let mut tx = db.pool.begin().await.unwrap();
    assert!(authorized_alert(&store, &mut tx, &candidate, None)
        .await
        .is_err());
    tx.rollback().await.unwrap();
    drop(store);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires an isolated Postgres database"]
async fn postgres_outcome_stages_fence_concurrent_claims_retries_and_late_settlement() {
    let db = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let replica = db.reconnect(3).await;
    let store = recovery::RecoveryStore::postgres(db.pool.clone());
    // The immediate and delayed mobile stages are both due at first receipt.
    let f = Fixture::new(recovery::now().wall_ms - 65_000);
    f.publish(&store).await;
    let envelope = f.alert(ALERT, f.created, "phone");
    assert_eq!(
        store.push(f.ingress(envelope)).await.unwrap()["code"],
        "accepted"
    );
    let candidates = page(&db.pool, None).await.unwrap();
    assert_eq!(candidates.len(), 1);
    let key = &candidates[0];
    assert!(page(&db.pool, Some(key)).await.unwrap().is_empty());
    let current = current_alert(&db.pool, key, None).await.unwrap().unwrap();
    assert_eq!(current.owner, "alice");
    let hint = current.hint;
    let old = mobile("first");
    let (a, b) = tokio::join!(
        claim_due(&db.pool, key, &hint, &old),
        claim_due(&replica, key, &hint, &old)
    );
    let (a, b) = (a.unwrap().unwrap(), b.unwrap().unwrap());
    assert_ne!(a.stage, b.stage);
    assert!(claim_due(&replica, key, &hint, &old)
        .await
        .unwrap()
        .is_none());
    assert!(settle(&replica, key, &a, "first", PushDeliveryResult::Sent)
        .await
        .unwrap());
    assert!(
        !settle(&db.pool, key, &a, "first", PushDeliveryResult::Retry)
            .await
            .unwrap()
    );
    // A crashed worker loses its lease; a new process retries the same stage.
    sqlx::query("UPDATE station_outcome_push_stages SET available_at=clock_timestamp() WHERE state='leased'")
        .execute(&db.pool).await.unwrap();
    let replacement = claim_due(&replica, key, &hint, &old)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(b.stage, replacement.stage);
    assert_ne!(b.attempt, replacement.attempt);
    assert!(
        !settle(&db.pool, key, &b, "first", PushDeliveryResult::Sent)
            .await
            .unwrap()
    );
    assert!(settle(
        &db.pool,
        key,
        &replacement,
        "first",
        PushDeliveryResult::InvalidToken
    )
    .await
    .unwrap());
    assert!(claim_due(&replica, key, &hint, &old)
        .await
        .unwrap()
        .is_none());
    let new = mobile("rotated");
    let last = claim_due(&replica, key, &hint, &new)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(last.stage, b.stage);
    assert!(
        !settle(&replica, key, &last, "first", PushDeliveryResult::Sent)
            .await
            .unwrap()
    );
    assert!(
        settle(&replica, key, &last, "rotated", PushDeliveryResult::Sent)
            .await
            .unwrap()
    );
    assert!(claim_due(&db.pool, key, &hint, &new)
        .await
        .unwrap()
        .is_none());
    sqlx::query("DELETE FROM remote_recovery_roots")
        .execute(&db.pool)
        .await
        .unwrap();
    let remaining: i64 = sqlx::query_scalar("SELECT count(*) FROM station_outcome_push_stages")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(remaining, 0);
    drop(store);
    replica.close().await;
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires an isolated Postgres database"]
async fn postgres_outcome_stage_rechecks_signed_source_recipient_and_current_host() {
    let db = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 3).await;
    let store = recovery::RecoveryStore::postgres(db.pool.clone());
    let f = Fixture::new(recovery::now().wall_ms);
    f.publish(&store).await;
    for (id, device) in [
        (ALERT, "phone"),
        ("80000000-1111-4111-8111-111111111111", "other"),
    ] {
        assert_eq!(
            store
                .push(f.ingress(f.alert(id, f.created, device)))
                .await
                .unwrap()["code"],
            "accepted"
        );
    }
    let mut eligible = Vec::new();
    for candidate in page(&db.pool, None).await.unwrap() {
        if let Some(alert) = current_alert(&db.pool, &candidate, None).await.unwrap() {
            eligible.push((candidate, alert.hint));
        }
    }
    assert_eq!(eligible.len(), 1);
    let (candidate, hint) = eligible.pop().unwrap();
    assert_eq!(hint.device_id(), "phone");
    let mut late_only = mobile("first");
    late_only.availability.immediate_mobile = false;
    assert!(claim_due(&db.pool, &candidate, &hint, &late_only)
        .await
        .unwrap()
        .is_none());
    let claim = claim_due(&db.pool, &candidate, &hint, &mobile("first"))
        .await
        .unwrap()
        .unwrap();
    let mut delivery = db.pool.begin().await.unwrap();
    assert!(
        current_alert(&mut *delivery, &candidate, Some(&claim.attempt))
            .await
            .unwrap()
            .is_some()
    );
    // A second replica cannot remove the member between this read and the
    // bounded provider send. It can proceed as soon as settlement finishes.
    let blocked = sqlx::query_scalar::<_, String>(
        "SELECT genesis_hash FROM remote_recovery_roots WHERE genesis_hash=$1 FOR UPDATE NOWAIT",
    )
    .bind(&candidate.genesis_hash)
    .fetch_one(&db.pool)
    .await
    .unwrap_err();
    assert_eq!(
        blocked.as_database_error().unwrap().code().as_deref(),
        Some("55P03")
    );
    delivery.commit().await.unwrap();
    let entry = f.remove_host();
    let head = f.log.head();
    assert_eq!(
        store
            .append_test_entry(&f.log.genesis_hash().to_hex(), "alice", entry, head)
            .await,
        axum::http::StatusCode::OK
    );
    assert!(current_alert(&db.pool, &candidate, Some(&claim.attempt))
        .await
        .unwrap()
        .is_none());
    let states: Vec<Value> =
        sqlx::query_scalar("SELECT to_jsonb(state) FROM station_outcome_push_stages")
            .fetch_all(&db.pool)
            .await
            .unwrap();
    assert_eq!(states, vec![json!("leased")]);
    drop(store);
    db.cleanup().await;
}
