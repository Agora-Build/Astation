#![cfg(feature = "delegated-host-work")]
use super::*;

#[tokio::test]
#[ignore = "requires an isolated Postgres database"]
async fn postgres_delegated_outcome_stage_rechecks_registration_after_oauth() {
    use crate::remote_api::{
        push_ingress::outcome_stages::*,
        recovery::{now, RecoveryStore},
    };
    use atem_client::push::{AlertKey, DeviceClass, RecipientInfo};

    struct TestDestinations {
        generations: std::sync::Mutex<std::collections::VecDeque<Option<&'static str>>>,
        invalidated: std::sync::Mutex<Vec<String>>,
    }
    #[async_trait::async_trait]
    impl OutcomeDestinations for TestDestinations {
        async fn current(
            &self,
            _db: &mut sqlx::PgConnection,
            owner: &str,
            key: &AlertKey,
            device: &str,
            enc: &str,
        ) -> Result<Option<Destination>, sqlx::Error> {
            assert_eq!(
                (owner, key.alert_id.as_str(), device),
                ("alice", ALERT_ID, "phone")
            );
            assert!(!enc.is_empty());
            Ok(self
                .generations
                .lock()
                .unwrap()
                .pop_front()
                .unwrap()
                .map(|generation| {
                    let mut token = fcm_token();
                    token.generation = generation.into();
                    token.registration.token.push_str(generation);
                    Destination {
                        token,
                        availability: RecipientInfo {
                            class: DeviceClass::Mobile,
                            connected: false,
                            immediate_mobile: true,
                        },
                    }
                }))
        }
        async fn invalidate(
            &self,
            _: &mut sqlx::PgConnection,
            owner: &str,
            key: &AlertKey,
            token: &RegisteredPushToken,
        ) -> Result<(), sqlx::Error> {
            assert_eq!((owner, key.alert_id.as_str()), ("alice", ALERT_ID));
            self.invalidated
                .lock()
                .unwrap()
                .push(token.generation.clone());
            Ok(())
        }
    }
    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    let origin = "https://station-test.example";
    store.configure_delegated(origin, 1).await.unwrap();
    let f = Fixture::new(now().wall_ms);
    f.publish(&store).await;
    let envelope = f.alert(ALERT_ID, f.created, "phone");
    let message = atem_client::push::push_hint_message(std::slice::from_ref(&envelope));
    let frames = crate::remote_api::push_ingress::handle(&store, f.context(), &message.to_string())
        .await
        .unwrap();
    assert_eq!(frames.len(), 1);
    let ack: Value = serde_json::from_str(&frames[0]).unwrap();
    assert_eq!(ack["acks"][0]["alert_id"], ALERT_ID);
    let (delivery, transport, _) = fcm_delivery(vec![
        ProviderResponse {
            status: 200,
            body: json!({"access_token":"synthetic-oauth", "expires_in":3600}),
        },
        ProviderResponse {
            status: 404,
            body: json!({"error":{"details":[{"@type":"type.googleapis.com/google.firebase.fcm.v1.FcmError",
                "errorCode":"UNREGISTERED"}]}}),
        },
        ProviderResponse {
            status: 200,
            body: json!({"name":"messages/test"}),
        },
    ]);
    let registration = TestDestinations {
        generations: std::sync::Mutex::new(
            [
                Some("old"),
                None,
                Some("rejected"),
                Some("rejected"),
                Some("rejected"),
                Some("new"),
                Some("new"),
                Some("new"),
            ]
            .into(),
        ),
        invalidated: Default::default(),
    };
    dispatch_page(&store, None, &registration, &delivery)
        .await
        .unwrap();
    assert_eq!(transport.requests.lock().unwrap().len(), 1);
    let state = "SELECT state FROM station_outcome_push_stages";
    assert_eq!(
        sqlx::query_scalar::<_, String>(state)
            .fetch_one(&db.pool)
            .await
            .unwrap(),
        "retry"
    );
    sqlx::query("UPDATE station_outcome_push_stages SET available_at=clock_timestamp()")
        .execute(&db.pool)
        .await
        .unwrap();
    let restarted = db.reconnect(2).await;
    let replica = RecoveryStore::postgres(restarted.clone());
    replica.configure_delegated(origin, 1).await.unwrap();
    dispatch_page(&replica, None, &registration, &delivery)
        .await
        .unwrap();
    dispatch_page(&store, None, &registration, &delivery)
        .await
        .unwrap();
    assert_eq!(
        sqlx::query_scalar::<_, String>(state)
            .fetch_one(&db.pool)
            .await
            .unwrap(),
        "rejected"
    );
    assert_eq!(
        registration.invalidated.lock().unwrap().as_slice(),
        ["rejected"]
    );
    dispatch_page(&store, None, &registration, &delivery)
        .await
        .unwrap();
    dispatch_page(&replica, None, &registration, &delivery)
        .await
        .unwrap();
    assert_eq!(
        sqlx::query_scalar::<_, String>(state)
            .fetch_one(&restarted)
            .await
            .unwrap(),
        "sent"
    );
    {
        let requests = transport.requests.lock().unwrap();
        assert_eq!(requests.len(), 3);
        assert_eq!(requests[0].url().host_str(), Some("oauth2.googleapis.com"));
        assert_eq!(requests[1].url().host_str(), Some("fcm.googleapis.com"));
        let payload: Value =
            serde_json::from_slice(requests[2].body().unwrap().as_bytes().unwrap()).unwrap();
        let message = &payload["message"];
        assert!(message["token"].as_str().unwrap().ends_with("new"));
        assert_eq!(message["android"]["notification"]["tag"], ALERT_ID);
        assert_eq!(
            serde_json::from_str::<Value>(message["data"]["r9_hint"].as_str().unwrap()).unwrap(),
            envelope.to_json()
        );
    }
    assert!(registration.generations.lock().unwrap().is_empty());
    drop(store);
    restarted.close().await;
    db.cleanup().await;
}
