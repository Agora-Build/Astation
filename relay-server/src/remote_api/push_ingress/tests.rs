use super::*;
use crate::remote_api::recovery::{Operation, RecoveryStore};
use atem_client::{
    membership::{sign_entry, Entry, Head, HostNow, Member, MemberKind, Role},
    push::{self, AlertKey, AlertPlain, ApprovalKey, DeviceClass, HintPlain, RecipientInfo},
    KeyId, KeyProvider, SoftwareKeys,
};
use axum::http::StatusCode;

pub(crate) mod keys;
pub(crate) mod messages;
mod pending_seens;
pub(crate) mod tasks;
pub(crate) mod unlocks;

pub(crate) struct Fixture {
    pub keys: SoftwareKeys,
    pub host_key: KeyId,
    pub enc_key: KeyId,
    pub log: Membership,
    pub created: u64,
    pub key: ApprovalKey,
}

impl Fixture {
    pub fn new(created: u64) -> Self {
        let mut keys = SoftwareKeys::new();
        let manager = KeyId::new("manager");
        let enc_key = KeyId::new("push-recipient");
        let host_key = KeyId::new("host");
        let recovery = KeyId::new("recovery");
        keys.insert_p256(manager.clone(), &[1; 32]).unwrap();
        keys.insert_x25519(enc_key.clone(), &[2; 32]);
        keys.insert_ed25519(host_key.clone(), &[3; 32]);
        keys.insert_ed25519(recovery.clone(), &[4; 32]);
        let sign = |body| {
            Entry::parse_bytes(
                &SignedObject::sign(&keys, &manager, body)
                    .unwrap()
                    .to_json()
                    .to_string()
                    .into_bytes(),
            )
            .unwrap()
        };
        let genesis = sign(
            json!({"type":"atem-membership-entry","v":1,"action":"genesis",
            "account_id":"account-test","seq":1,"prev_hash":"0".repeat(64),"signed_at":created,"signer":"phone",
            "member":{"device_id":"phone","kind":"native","roles":["control","manage","view"],
                "auth_key":keys.public_key(&manager).unwrap().to_json(),"enc_key":keys.public_key(&enc_key).unwrap().to_json()},
            "recovery_key":keys.public_key(&recovery).unwrap().to_json()}),
        );
        let hash = genesis.hash();
        let host = sign(
            json!({"type":"atem-membership-entry","v":1,"action":"add_host","account_id":"account-test",
            "genesis_hash":hash.to_hex(),"seq":2,"prev_hash":hash.to_hex(),"signed_at":created,"signer":"phone",
            "host":{"host_id":"host-a","host_trust_gen":1,"host_key":keys.public_key(&host_key).unwrap().to_json()}}),
        );
        let log = Membership::verify_chain(
            "account-test",
            &hash,
            &[genesis, host],
            &HostNow {
                wall_ms: created,
                mono_ms: 0,
                boot_id: "test".into(),
            },
        )
        .unwrap()
        .membership;
        let key = ApprovalKey::new(
            &log,
            "host-a",
            1,
            "session-a",
            "22222222-2222-4222-8222-222222222222",
            "11111111-1111-4111-8111-111111111111",
        );
        Self {
            keys,
            host_key,
            enc_key,
            log,
            created,
            key,
        }
    }

    pub fn open(&self) -> SignedObject {
        push::open_hint(
            &self.keys,
            &self.host_key,
            &self.key,
            self.created,
            self.created + 300_000,
            "phone",
            &self.keys.public_key(&self.enc_key).unwrap(),
            &HintPlain {
                tool: "Bash".into(),
                summary: "npm test".into(),
            },
        )
        .unwrap()
    }
    pub fn resolved(&self) -> SignedObject {
        push::resolved_hint(
            &self.keys,
            &self.host_key,
            &self.key,
            self.created,
            self.created + 300_000,
            "answered",
            self.created + 1000,
        )
        .unwrap()
    }
    pub(crate) fn alert(&self, alert_id: &str, created: u64, recipient: &str) -> SignedObject {
        let key = AlertKey::new(&self.log, "host-a", 1, alert_id);
        push::alert_hint(
            &self.keys,
            &self.host_key,
            &key,
            created,
            created + 300_000,
            recipient,
            &self.keys.public_key(&self.enc_key).unwrap(),
            &AlertPlain {
                task_id: "44444444-4444-4444-8444-444444444444".into(),
                session_id: "ses-aaaaaaaaaaaa".into(),
                sender: "service:svc-test".into(),
                reason: "test agent exited".into(),
            },
        )
        .unwrap()
    }
    pub fn seen(&self) -> SignedObject {
        push::seen(
            &self.keys,
            &self.host_key,
            &self.key,
            self.created,
            "phone",
            self.created + 1000,
        )
        .unwrap()
    }
    pub fn ingress(&self, object: SignedObject) -> Ingress {
        Ingress {
            context: self.context(),
            seen: object.body_type() == "atem-seen",
            object,
        }
    }
    pub fn context(&self) -> HostContext {
        HostContext {
            room: "phone".into(),
            host: "host-a".into(),
            connection: "accepted-socket".into(),
        }
    }
    pub async fn publish(&self, store: &RecoveryStore) {
        self.publish_for(store, "alice").await;
    }

    pub(crate) async fn publish_for(&self, store: &RecoveryStore, principal: &str) {
        for entry in self.log.entries() {
            assert_eq!(
                store
                    .perform(
                        &self.log.genesis_hash().to_hex(),
                        principal,
                        Operation::Append {
                            entry: entry.clone(),
                            expected: Head {
                                seq: entry.seq - 1,
                                hash: entry.prev_hash
                            }
                        }
                    )
                    .await
                    .0,
                StatusCode::OK
            );
        }
    }

    /// Signs `action` as `signer` with the key `key` and moves the list to it.
    pub(crate) fn append(&mut self, key: &str, signer: &str, action: Action) -> Entry {
        let entry = sign_entry(&self.keys, &KeyId::new(key), self.log.draft(signer, self.created, &action)).unwrap();
        let now = HostNow { wall_ms: self.created, mono_ms: 0, boot_id: "test".into() };
        let next = self.log.evaluate_objects(&[entry.object().clone()], &now);
        assert_eq!(next.appended, 1, "{:?}", next.stop);
        self.log = next.next;
        entry
    }

    /// The phone adds a native device `id` whose P-256 key (key id `id`) has the secret `secret`.
    pub(crate) fn add_native(&mut self, id: &str, secret: &[u8; 32], roles: &[Role]) -> Entry {
        let (auth, encryption) = (KeyId::new(id), KeyId::new(format!("{id}-encryption")));
        self.keys.insert_p256(auth.clone(), secret).unwrap();
        self.keys.insert_x25519(encryption.clone(), secret);
        let member = Member {
            device_id: id.into(),
            auth_key: self.keys.public_key(&auth).unwrap(),
            kind: MemberKind::Native {
                enc_key: self.keys.public_key(&encryption).unwrap(),
                roles: roles.iter().copied().collect(),
            },
        };
        self.append("manager", "phone", Action::Add { member })
    }

    pub(crate) fn remove_host(&self) -> Entry {
        let head = self.log.head();
        let object = SignedObject::sign(&self.keys, &KeyId::new("manager"), json!({
            "type":"atem-membership-entry", "v":1, "action":"remove_host", "account_id":"account-test",
            "genesis_hash":self.log.genesis_hash().to_hex(), "seq":head.seq+1, "prev_hash":head.hash.to_hex(),
            "signed_at":self.created, "signer":"phone", "host_id":"host-a"
        })).unwrap();
        Entry::parse_bytes(object.to_json().to_string().as_bytes()).unwrap()
    }
}

fn mobile(_: &str) -> RecipientInfo {
    RecipientInfo {
        class: DeviceClass::Mobile,
        connected: false,
        immediate_mobile: false,
    }
}

#[test]
fn durable_replay_preserves_the_signed_schedule_and_conflicting_bytes_cannot_replace_it() {
    let f = Fixture::new(900_000);
    let mut state = PushState::default();
    let open = f.open();
    assert_eq!(
        state
            .receive(&f.ingress(open.clone()), &f.log, f.created)
            .unwrap()["code"],
        "accepted"
    );
    let saved = serde_json::to_vec(&state).unwrap();
    assert!(!String::from_utf8_lossy(&saved).contains("npm test"));
    state = serde_json::from_slice(&saved).unwrap();
    assert_eq!(
        state
            .receive(&f.ingress(open.clone()), &f.log, f.created + 180_000)
            .unwrap()["code"],
        "idempotent"
    );
    assert!(state
        .ledger(&f.log)
        .due(f.created + 59_999, &mobile)
        .is_empty());
    assert_eq!(
        state.ledger(&f.log).due(f.created + 60_000, &mobile).len(),
        1
    );
    let other = f.open(); // HPKE resealing changes bytes for the same identity.
    assert_eq!(
        state
            .receive(&f.ingress(other), &f.log, f.created + 1000)
            .unwrap()["code"],
        "duplicate"
    );
    assert_eq!(state.events.len(), 1);
    assert_eq!(state.events[0].object, open.to_json());
}

#[test]
fn independent_outcomes_keep_their_own_signed_times_and_recipient_receipts() {
    let f = Fixture::new(900_000);
    let mut state = PushState::default();
    let first_id = "11111111-1111-4111-8111-111111111111";
    let next_id = "22222222-2222-4222-8222-222222222222";
    let first = f.alert(first_id, f.created, "phone");
    let receipt = state.receive(&f.ingress(first.clone()), &f.log, f.created).unwrap();
    assert_eq!(receipt["code"], "accepted");
    assert_eq!(receipt["ack"]["alert_id"], first_id);
    assert_eq!(receipt["ack"]["kind"], push::ALERT_KIND);
    assert_eq!(receipt["ack"]["device_id"], "phone");
    let later = f.created + 1000;
    let second = f.alert(next_id, later, "phone");
    assert_eq!(state.receive(&f.ingress(second), &f.log, later).unwrap()["code"], "accepted");
    let different_recipient = f.alert(first_id, later, "other");
    assert_eq!(state.receive(&f.ingress(different_recipient), &f.log, later).unwrap()["code"], "invalid_times");
    let resealed = f.alert(first_id, f.created, "phone");
    assert_eq!(state.receive(&f.ingress(resealed), &f.log, later).unwrap()["code"], "duplicate");
    assert_eq!(state.receive(&f.ingress(first), &f.log, later).unwrap()["code"], "idempotent");
    assert_eq!(state.events.iter().filter(|e| e.accepted).count(), 2);
}

#[test]
fn pending_seen_survives_restart_and_resolution_dominates_delayed_open() {
    let f = Fixture::new(900_000);
    let mut state = PushState::default();
    assert_eq!(
        state
            .receive(&f.ingress(f.seen()), &f.log, f.created)
            .unwrap()["code"],
        "pending"
    );
    state = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
    state
        .receive(&f.ingress(f.open()), &f.log, f.created + 1000)
        .unwrap();
    assert!(state
        .ledger(&f.log)
        .due(f.created + 60_000, &mobile)
        .is_empty());
    let mut resolved = PushState::default();
    resolved
        .receive(&f.ingress(f.resolved()), &f.log, f.created)
        .unwrap();
    assert_eq!(
        resolved
            .receive(&f.ingress(f.open()), &f.log, f.created + 1000)
            .unwrap()["code"],
        "ignored_after_resolved"
    );
    assert!(resolved
        .ledger(&f.log)
        .due(f.created + 60_000, &mobile)
        .is_empty());
}

#[test]
fn forged_carriers_generations_and_payloads_cannot_create_acknowledged_work() {
    let f = Fixture::new(900_000);
    let mut state = PushState::default();
    for field in ["host", "room"] {
        let mut ingress = f.ingress(f.open());
        if field == "host" {
            ingress.context.host = "other".into()
        } else {
            ingress.context.room = "other".into()
        }
        assert!(state.receive(&ingress, &f.log, f.created).is_err());
    }
    let mut altered = f.open().to_json();
    altered["body"]["session_id"] = json!("other");
    let object = SignedObject::parse(altered.to_string().as_bytes()).unwrap();
    assert!(state
        .receive(&f.ingress(object), &f.log, f.created)
        .is_err());
    assert!(state.events.is_empty());
    let mut key = f.key.clone();
    key.host_trust_gen = 2;
    let old = push::resolved_hint(
        &f.keys,
        &f.host_key,
        &key,
        f.created,
        f.created + 300_000,
        "answered",
        f.created + 1000,
    )
    .unwrap();
    assert_eq!(
        state.receive(&f.ingress(old), &f.log, f.created).unwrap()["code"],
        "binding"
    );
    assert!(state.events.iter().all(|e| !e.accepted));
}

#[tokio::test]
async fn disabled_storage_and_malformed_or_plaintext_push_never_acknowledge() {
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    let message = push::push_hint_message(&[f.open()]).to_string();
    assert!(handle(&RecoveryStore::disabled(), f.context(), &message)
        .await
        .unwrap()
        .is_empty());
    for text in [
        r#"{"type":"push_approval","tool":"Bash","summary":"secret"}"#,
        r#"{"type":"relay","op":"push_seen","seen":{},"extra":true}"#,
        r#"{"type":"relay","type":"relay","op":"push_hint","hints":[]}"#,
    ] {
        assert!(handle(&RecoveryStore::memory(), f.context(), text)
            .await
            .unwrap()
            .is_empty());
    }
}

#[tokio::test]
async fn two_ingress_workers_ack_one_durable_event_after_the_carrier_disappears() {
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    let store = RecoveryStore::memory();
    f.publish(&store).await;
    let message = push::push_hint_message(&[f.open()]).to_string();
    let (a, b) = tokio::join!(
        handle(&store, f.context(), &message),
        handle(&store, f.context(), &message)
    );
    assert_eq!(a, b);
    let a = a.unwrap();
    assert_eq!(a.len(), 1);
    let ack: Value = serde_json::from_str(&a[0]).unwrap();
    assert_eq!(ack["acks"][0]["process_gen"], f.key.process_gen);
    assert_eq!(ack["acks"][0]["device_id"], "phone");
    // Processing uses the captured context and never looks up a live socket.
    let mut disconnected = f.context();
    disconnected.connection = "already-closed".into();
    assert_eq!(handle(&store, disconnected, &message).await.unwrap(), a);
}

#[tokio::test]
async fn membership_removal_fences_delayed_ingress_and_previously_accepted_retries() {
    for accepted_first in [false, true] {
        let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
        let store = RecoveryStore::memory();
        f.publish(&store).await;
        let message = push::push_hint_message(&[f.open()]).to_string();
        let context = f.context(); // Captured while this host was still enrolled.
        if accepted_first {
            assert_eq!(
                handle(&store, context.clone(), &message)
                    .await
                    .unwrap()
                    .len(),
                1
            )
        }
        assert_eq!(
            store
                .perform(
                    &f.log.genesis_hash().to_hex(),
                    "alice",
                    Operation::Append {
                        entry: f.remove_host(),
                        expected: f.log.head().clone()
                    }
                )
                .await
                .0,
            StatusCode::OK
        );
        assert!(handle(&store, context, &message).await.unwrap().is_empty());
        let mut entries = f.log.entries().to_vec();
        entries.push(f.remove_host());
        let removed = Membership::verify_chain(
            "account-test",
            &f.log.genesis_hash(),
            &entries,
            &HostNow {
                wall_ms: f.created,
                mono_ms: 1,
                boot_id: "test".into(),
            },
        )
        .unwrap()
        .membership;
        let mut state = PushState::default();
        state
            .receive(&f.ingress(f.open()), &f.log, f.created)
            .unwrap();
        assert!(state
            .ledger(&removed)
            .due(f.created + 60_000, &mobile)
            .is_empty());
    }
}

async fn websocket_retry_after_disconnect(store: std::sync::Arc<RecoveryStore>) {
    use crate::relay::tests::{connect_atem, next_client_json, send_json, spawn_relay};
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    f.publish(&store).await;
    let state = crate::AppState {
        recovery: store.clone(),
        ..crate::tests::test_state()
    };
    let (url, server) = spawn_relay(state.clone()).await;
    let approval = f.open();
    let alert_id = "33333333-3333-4333-8333-333333333333";
    let message = push::push_hint_message(&[approval.clone(), f.alert(alert_id, f.created, "phone")]);
    // No Mac is connected. Delivery is accepted independently of its sender's lifetime.
    let mut first = connect_atem(&url, "phone", "host-a").await;
    crate::remote_api::host_route_tests::prove(&mut first, &f.keys, &f.host_key, &f.log, "host-a").await;
    send_json(&mut first, message.clone()).await;
    first.close(None).await.unwrap();
    drop(first);
    // A fresh proof restores the route without fixture-side room creation.
    let mut next = connect_atem(&url, "phone", "host-a").await;
    crate::remote_api::host_route_tests::prove(&mut next, &f.keys, &f.host_key, &f.log, "host-a").await;
    send_json(&mut next, message.clone()).await;
    let ack = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        next_client_json(&mut next),
    )
    .await
    .unwrap();
    assert_eq!(ack["type"], "relay");
    assert_eq!(ack["op"], "push_ack");
    assert_eq!(ack["acks"].as_array().unwrap().len(), 2);
    assert_eq!(ack["acks"][0]["process_gen"], f.key.process_gen);
    assert_eq!(ack["acks"][1]["kind"], push::ALERT_KIND);
    assert_eq!(ack["acks"][1]["alert_id"], alert_id);
    send_json(&mut next, message.clone()).await;
    assert_eq!(next_client_json(&mut next).await, ack);
    // A forged signature never gets an ACK, nor is it forwarded as host content.
    let mut forged = push::push_hint_message(&[approval]);
    forged["hints"][0]["body"]["session_id"] = json!("forged");
    send_json(&mut next, forged).await;
    send_json(
        &mut next,
        json!({"type":"push_approval","tool":"secret","summary":"secret"}),
    )
    .await;
    send_json(&mut next, message.clone()).await;
    assert_eq!(next_client_json(&mut next).await, ack);
    // A room join alone cannot report another host's signed hint.
    let mut imposter = connect_atem(&url, "phone", "imposter").await;
    assert_eq!(next_client_json(&mut imposter).await["op"], "host_challenge");
    send_json(&mut imposter, message.clone()).await;
    assert!(tokio::time::timeout(
        std::time::Duration::from_millis(150),
        next_client_json(&mut imposter)
    )
    .await
    .is_err());
    let mut context = f.context();
    context.connection = state.relay.room("phone").await.unwrap().unwrap().atems["host-a"].conn.clone();
    let saved = handle(&store, context, &message.to_string())
        .await
        .unwrap();
    assert_eq!(serde_json::from_str::<Value>(&saved[0]).unwrap(), ack);
    server.abort();
}

#[tokio::test]
async fn real_websocket_push_works_without_a_mac_and_survives_immediate_disconnect() {
    websocket_retry_after_disconnect(RecoveryStore::memory()).await;
}

#[tokio::test]
#[ignore = "requires a local isolated Postgres test database"]
async fn postgres_real_websocket_push_disconnect_and_retry_commit_each_hint_once() {
    let db = crate::test_database::TestDatabase::new("RECOVERY_TEST_DATABASE_URL", 4).await;
    sqlx::raw_sql(include_str!("../../../migrations/0009_remote_recovery.sql"))
        .execute(&db.pool).await.unwrap();
    websocket_retry_after_disconnect(RecoveryStore::postgres(db.pool.clone())).await;
    let root: Value = sqlx::query_scalar("SELECT state FROM remote_recovery_roots")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(root["push"]["events"].as_array().unwrap().len(), 2);
    // The upgrade must discover the alert acknowledged before this queue existed.
    sqlx::raw_sql(include_str!("../../../migrations/0051_outcome_push_outbox.sql"))
        .execute(&db.pool).await.unwrap();
    let read = "SELECT receipt FROM station_outcome_push_outbox";
    let receipts: Vec<Value> = sqlx::query_scalar(read).fetch_all(&db.pool).await.unwrap();
    assert_eq!(receipts, vec![root["push"]["events"][1]["ack"].clone()]);
    sqlx::query("UPDATE remote_recovery_roots SET state=jsonb_set(state,'{push,events}','[]')")
        .execute(&db.pool).await.unwrap();
    assert!(sqlx::query_scalar::<_, Value>(read).fetch_all(&db.pool).await.unwrap().is_empty());
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires a local isolated Postgres test database"]
async fn postgres_ack_follows_commit_and_survives_replica_restart_and_failed_write() {
    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
    let store = RecoveryStore::postgres(db.pool.clone());
    f.publish(&store).await;
    let second_pool = db.reconnect(4).await;
    let replica = RecoveryStore::postgres(second_pool.clone());
    let alert_id = "33333333-3333-4333-8333-333333333333";
    let alert = f.alert(alert_id, f.created, "phone");
    let alert_message = push::push_hint_message(std::slice::from_ref(&alert)).to_string();
    let message = push::push_hint_message(&[f.open(), alert]).to_string();
    sqlx::query(
        "ALTER TABLE remote_recovery_roots ADD CONSTRAINT push_fail CHECK (false) NOT VALID",
    )
    .execute(&db.pool)
    .await
    .unwrap();
    assert!(handle(&store, f.context(), &message)
        .await
        .unwrap()
        .is_empty());
    sqlx::query("ALTER TABLE remote_recovery_roots DROP CONSTRAINT push_fail")
        .execute(&db.pool)
        .await
        .unwrap();
    // A failed queue write must roll back the accepted event as well as its ACK.
    sqlx::query("ALTER TABLE station_outcome_push_outbox ADD CONSTRAINT fail_test_outbox CHECK (false)")
        .execute(&db.pool).await.unwrap();
    assert!(handle(&store, f.context(), &alert_message).await.unwrap().is_empty());
    let count: i64 = sqlx::query_scalar(
        "SELECT jsonb_array_length(state#>'{push,events}')::bigint FROM remote_recovery_roots",
    ).fetch_one(&second_pool).await.unwrap();
    assert_eq!(count, 0);
    sqlx::query("ALTER TABLE station_outcome_push_outbox DROP CONSTRAINT fail_test_outbox")
        .execute(&db.pool).await.unwrap();
    let (left, right) = tokio::join!(
        handle(&store, f.context(), &message),
        handle(&replica, f.context(), &message)
    );
    assert_eq!(left, right);
    assert_eq!(left.as_ref().unwrap().len(), 1);
    let reply: Value = serde_json::from_str(&left.as_ref().unwrap()[0]).unwrap();
    assert_eq!(reply["acks"].as_array().unwrap().len(), 2);
    assert_eq!(reply["acks"][1]["alert_id"], alert_id);
    let root: Value = sqlx::query_scalar("SELECT state FROM remote_recovery_roots")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(root["push"]["events"].as_array().unwrap().len(), 2);
    assert!(!root.to_string().contains("npm test"));
    assert!(!root.to_string().contains("test agent exited"));
    drop(store);
    drop(replica);
    let restarted = RecoveryStore::postgres(db.reconnect(2).await);
    assert_eq!(handle(&restarted, f.context(), &message).await, left);
    let queued: Vec<(Value, i64, i64)> = sqlx::query_as(
        "SELECT receipt, created_at_ms, expires_at_ms FROM station_outcome_push_outbox",
    ).fetch_all(&second_pool).await.unwrap();
    assert_eq!(queued, vec![(reply["acks"][1].clone(), f.created as i64, f.created as i64 + 300_000)]);
    // A worker holding one candidate must not stall new ingress on the root.
    let mut worker = second_pool.begin().await.unwrap();
    sqlx::query("SELECT 1 FROM station_outcome_push_outbox FOR UPDATE")
        .fetch_one(&mut *worker).await.unwrap();
    let seen = json!({"type":"relay","op":"push_seen","seen":f.seen().to_json()}).to_string();
    let seen_ack = tokio::time::timeout(
        std::time::Duration::from_secs(3), handle(&restarted, f.context(), &seen),
    ).await.expect("an unchanged queue row blocked ingress").unwrap();
    assert_eq!(serde_json::from_str::<Value>(&seen_ack[0]).unwrap()["acks"][0]["kind"], "seen");
    worker.rollback().await.unwrap();
    drop(restarted);
    second_pool.close().await;
    db.cleanup().await;
}
