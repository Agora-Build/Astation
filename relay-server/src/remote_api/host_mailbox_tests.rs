use super::*;
use crate::{
    cluster::ConnRef, remote_api::push_ingress::tests::Fixture, test_database::TestDatabase,
};
use atem_client::{
    host_mail::{
        seal_envelope, seal_native_envelope, EnvelopePlain, HostRef, MailFields, MailItem,
        NativeFields, NativePlain,
    },
    host_route::{host_route_message, sign_host_route, HostChallenge, HostRouteBody},
    keys::enc_kid,
    membership::{entry::HostRecord, sign_entry, Action},
    session::items::Kind,
    KeyId, KeyProvider,
};
use uuid::Uuid;

impl RecoveryStore {
    async fn mailbox_exchange(
        &self,
        link: &HostBinding,
        call: Option<&MailboxToStation>,
    ) -> Result<Option<Value>, Error> {
        Ok(self
            .mailbox_transaction(link, call, false)
            .await?
            .map(|reply| match reply {
                MailboxResponse::RelayOnly(frame) | MailboxResponse::Served(frame) => frame,
                MailboxResponse::Stored { receipt, .. } => receipt.to_json().unwrap(),
            }))
    }
}

const ORIGIN: &str = "https://station-dev.agora.build";

async fn checkpoint_binding(store: &RecoveryStore, f: &Fixture, state: &str, version: u64) {
    use crate::integration_checkpoint::PortalCheckpoint;
    use crate::integration_feed::PolicyStore;
    use crate::station_integrations::tests::OWNER;
    let portal = store.verifier_portal.get().unwrap();
    let policies = PolicyStore(store.pool().unwrap());
    let before = policies.load(portal).await.unwrap();
    let body = serde_json::json!({"cursor":before.cursor,"changes":[],"checkpoint":{
        "at":"2026-11-24T10:00:00.000Z","integrations":[],"pendingReleases":[],
        "accounts":{"complete":true,"disabled":[]},"bindings":[{"account":OWNER,
        "accountId":f.log.account_id(),"genesisHash":f.log.genesis_hash().to_hex(),
        "bindingId":"bind-mailbox","version":version,"bindingState":state}]}});
    let snapshot = PortalCheckpoint::parse(body.to_string().as_bytes(), portal).unwrap();
    let now = chrono::Utc::now().timestamp_millis();
    let mut next = before.apply_checkpoint(snapshot, now / 1000).unwrap();
    next.record_completed_read(now, now);
    policies.commit(&before, &next).await.unwrap();
}

#[test]
fn host_mail_quota_keeps_space_for_small_control_objects() {
    let limit = Quotas::default().sender;
    assert!(!exceeds(limit, 119, 0, 4097));
    assert!(exceeds(limit, 120, 0, 4097));
    assert!(!exceeds(limit, 127, limit.bytes as i64 - 4096, 4096));
    assert!(exceeds(limit, 128, 0, 1));
    assert!(exceeds(limit, 1, limit.bytes as i64, 1));
    assert!(exceeds(limit, 1, limit.bytes as i64 - 4097, 4097));
}
fn id() -> String {
    Uuid::new_v4().to_string()
}

fn two_hosts() -> (Fixture, KeyId) {
    let mut f = Fixture::new(now().wall_ms);
    let b = KeyId::new("host-b-key");
    f.keys.insert_ed25519(b.clone(), &[8; 32]);
    let host = HostRecord {
        host_id: "host-b".into(),
        host_trust_gen: 1,
        host_key: f.keys.public_key(&b).unwrap(),
        machine: None,
    };
    let entry = sign_entry(
        &f.keys,
        &KeyId::new("manager"),
        f.log.draft("phone", f.created, &Action::AddHost { host }),
    )
    .unwrap();
    let mut entries = f.log.entries().to_vec();
    entries.push(entry);
    f.log = Membership::verify_chain(f.log.account_id(), &f.log.genesis_hash(), &entries, &now())
        .unwrap()
        .membership;
    (f, b)
}

async fn prove(store: &RecoveryStore, f: &Fixture, host: &str, key: &KeyId) -> HostBinding {
    let challenge = HostChallenge::new("phone");
    let proof = sign_host_route(
        &f.keys,
        key,
        &HostRouteBody::at(&f.log, host, host, &challenge),
    )
    .unwrap();
    store
        .admit_host(
            &host_route_message(&proof).to_string(),
            challenge.nonce,
            "phone",
            host,
            ConnRef::new(&id(), "local"),
        )
        .await
        .unwrap()
        .0
}

fn envelope(f: &Fixture, expiry: u64, object_id: &str) -> MailboxToStation {
    let enc = f.keys.public_key(&f.enc_key).unwrap();
    let fields = MailFields {
        account_id: f.log.account_id().into(),
        genesis_hash: f.log.genesis_hash(),
        sender: HostRef {
            host_id: "host-a".into(),
            host_trust_gen: 1,
        },
        recipient: HostRef {
            host_id: "host-b".into(),
            host_trust_gen: 1,
        },
        enc_kid: enc_kid(&enc).unwrap(),
        id: object_id.into(),
        created_at: f.created,
        expires_at: expiry,
        signed_at_head: f.log.head(),
        item: Some(MailItem {
            kind: Kind::Task,
            project_id: id(),
        }),
    };
    let object = seal_envelope(
        &f.keys,
        &f.host_key,
        &fields,
        &EnvelopePlain::Cancel { id: id() },
        &enc,
    )
    .unwrap();
    MailboxToStation::Put(MailboxPut::new(id(), object))
}

fn native_put(f: &Fixture, object_id: &str) -> MailboxToStation {
    let enc = f.keys.public_key(&f.enc_key).unwrap();
    let fields = NativeFields {
        account_id: f.log.account_id().into(),
        genesis_hash: f.log.genesis_hash(),
        device_id: "phone".into(),
        recipient: HostRef {
            host_id: "host-b".into(),
            host_trust_gen: 1,
        },
        enc_kid: enc_kid(&enc).unwrap(),
        id: object_id.into(),
        created_at: f.created,
        expires_at: f.created + 120_000,
        signed_at_head: f.log.head(),
    };
    let object = seal_native_envelope(
        &f.keys,
        &KeyId::new("manager"),
        &fields,
        &NativePlain::Cancel { task_id: id() },
        &enc,
    )
    .unwrap();
    MailboxToStation::Put(MailboxPut::new(id(), object))
}

// Decode refuses an object of neither kind; only a put built here can carry one.
fn neither_put(f: &Fixture) -> MailboxToStation {
    let MailboxToStation::Put(put) = envelope(f, f.created + 120_000, &id()) else {
        unreachable!()
    };
    let mut object = put.object().to_json();
    object["body"]["sender"] = serde_json::json!({"device_id": "dev phone"});
    let object = SignedObject::parse(object.to_string().as_bytes()).unwrap();
    MailboxToStation::Put(MailboxPut::new(id(), object))
}

#[test]
fn host_mail_refuses_each_kinds_put_naming_its_id() {
    let (f, _) = two_hosts();
    let (host_id, native_id) = (id(), id());
    for (put, object_id) in [
        (envelope(&f, f.created + 120_000, &host_id), &host_id),
        (native_put(&f, &native_id), &native_id),
    ] {
        let refused = forbidden(&put, false).unwrap();
        assert_eq!(refused["op"], "mailbox_put_refused");
        assert_eq!(refused["code"], "forbidden");
        assert_eq!(refused["id"], object_id.as_str());
        // A put's refusal names its put; the mailbox echo is the sync and done refusals'.
        assert_eq!(forbidden(&put, true).unwrap(), refused);
    }
    assert!(forbidden(&neither_put(&f), false).is_err());
}

#[test]
fn host_mail_sync_and_done_refusals_echo_the_calls_mailbox_only_when_asked() {
    let mailbox_id = id();
    let calls = [
        MailboxToStation::Sync(MailboxSync {
            request_id: id(),
            mailbox_id: mailbox_id.clone(),
            after: 0,
        }),
        MailboxToStation::Done(MailboxDone {
            request_id: id(),
            mailbox_id: mailbox_id.clone(),
            position: 1,
        }),
    ];
    for call in &calls {
        let op = match call {
            MailboxToStation::Sync(_) => "mailbox_sync_refused",
            _ => "mailbox_done_refused",
        };
        let echoed = forbidden(call, true).unwrap();
        assert_eq!(
            echoed,
            serde_json::json!({"type": "relay", "op": op, "code": "forbidden",
                "mailbox_id": mailbox_id})
        );
        let plain = forbidden(call, false).unwrap();
        assert_eq!(
            plain,
            serde_json::json!({"type": "relay", "op": op, "code": "forbidden"})
        );
        let read = |frame: &Value| MailboxToHost::decode(frame.to_string().as_bytes()).unwrap();
        match (call, read(&echoed), read(&plain)) {
            (
                MailboxToStation::Sync(_),
                MailboxToHost::SyncRefused { mailbox_id: echo, .. },
                MailboxToHost::SyncRefused { mailbox_id: None, .. },
            )
            | (
                MailboxToStation::Done(_),
                MailboxToHost::DoneRefused { mailbox_id: echo, .. },
                MailboxToHost::DoneRefused { mailbox_id: None, .. },
            ) => assert_eq!(echo.as_deref(), Some(mailbox_id.as_str())),
            other => panic!("unexpected refusal {other:?}"),
        }
    }
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_mailbox_concurrent_retries_reconnect_and_recipient_isolation() {
    let db = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 6).await;
    let first = RecoveryStore::postgres(db.pool.clone());
    first.configure_delegated(ORIGIN, 1).await.unwrap();
    crate::station_integrations::tests::attach_test_room_owner(&first, ORIGIN).await;
    let second = RecoveryStore::postgres(db.reconnect(4).await);
    second.configure_delegated(ORIGIN, 1).await.unwrap();
    second
        .set_verifier_portal(first.verifier_portal.get().unwrap())
        .unwrap();
    let (f, b_key) = two_hosts();
    f.publish(&first).await;
    checkpoint_binding(&first, &f, "bound", 1).await;
    let a = prove(&first, &f, "host-a", &f.host_key).await;
    let b = prove(&second, &f, "host-b", &b_key).await;
    let msg_id = id();
    let put = envelope(&f, f.created + 120_000, &msg_id);
    let (one, two) = tokio::join!(
        first.mailbox_exchange(&a, Some(&put)),
        second.mailbox_exchange(&a, Some(&put))
    );
    for reply in [one, two] {
        assert_eq!(reply.unwrap().unwrap()["op"], "mailbox_stored");
    }
    let own = second.mailbox_exchange(&b, None).await.unwrap().unwrap()["mailbox"].clone();
    assert_eq!(own["head"], 1);
    let mailbox = own["mailbox_id"].as_str().unwrap().to_owned();
    let sync = MailboxToStation::Sync(MailboxSync {
        request_id: id(),
        mailbox_id: mailbox.clone(),
        after: 0,
    });
    let done = MailboxToStation::Done(MailboxDone {
        request_id: id(),
        mailbox_id: mailbox.clone(),
        position: 1,
    });
    for call in [&sync, &done] {
        assert_eq!(
            first
                .mailbox_exchange(&a, Some(call))
                .await
                .unwrap()
                .unwrap(),
            forbidden(call, false).unwrap()
        );
        let Some(MailboxResponse::Served(echoed)) =
            first.mailbox_transaction(&a, Some(call), true).await.unwrap()
        else {
            panic!("a refusal is served")
        };
        assert_eq!(echoed, forbidden(call, true).unwrap());
        assert_eq!(echoed["mailbox_id"], mailbox.as_str());
    }
    assert_eq!(
        first
            .mailbox_exchange(&b, Some(&put))
            .await
            .unwrap()
            .unwrap()["code"],
        "forbidden"
    );
    // A native's object on a host link is refused and never stored.
    let native = native_put(&f, &id());
    assert_eq!(
        first
            .mailbox_exchange(&a, Some(&native))
            .await
            .unwrap()
            .unwrap(),
        forbidden(&native, false).unwrap()
    );
    assert!(first
        .mailbox_exchange(&a, Some(&neither_put(&f)))
        .await
        .is_err());
    let reused = envelope(&f, f.created + 120_000, &msg_id);
    assert_eq!(
        first
            .mailbox_exchange(&a, Some(&reused))
            .await
            .unwrap()
            .unwrap()["code"],
        "id_reused"
    );
    let expired = envelope(&f, f.created, &id());
    assert_eq!(
        first
            .mailbox_exchange(&a, Some(&expired))
            .await
            .unwrap()
            .unwrap()["code"],
        "expired"
    );
    let replacement = prove(&second, &f, "host-b", &b_key).await;
    assert!(first
        .mailbox_exchange(&b, Some(&done))
        .await
        .unwrap()
        .is_none());
    let page = first
        .mailbox_exchange(&replacement, Some(&sync))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        page["objects"][0]["object"],
        put.to_json().unwrap()["object"]
    );
    assert_eq!(page["through"], 1);
    for _ in 0..2 {
        assert_eq!(
            second
                .mailbox_exchange(&replacement, Some(&done))
                .await
                .unwrap()
                .unwrap()["op"],
            "mailbox_done_result"
        );
    }
    assert_eq!(
        first
            .mailbox_exchange(&a, Some(&put))
            .await
            .unwrap()
            .unwrap()["op"],
        "mailbox_stored"
    );
    let page = first
        .mailbox_exchange(&replacement, Some(&sync))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(page["objects"][0]["position"], 2);
    assert_eq!(page["through"], 2);
    let reset = MailboxToStation::Sync(MailboxSync {
        request_id: id(),
        mailbox_id: mailbox.clone(),
        after: 99,
    });
    let reset = second
        .mailbox_exchange(&replacement, Some(&reset))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(reset["through"], 2);
    assert_eq!(reset["objects"], serde_json::json!([]));
    // Rolled-back writes must never produce a stored receipt or allocate a position.
    sqlx::query("ALTER TABLE station_host_mail ADD CONSTRAINT force_failure CHECK (position<3)")
        .execute(&db.pool)
        .await
        .unwrap();
    let failing = envelope(&f, f.created + 120_000, &id());
    assert!(first.mailbox_exchange(&a, Some(&failing)).await.is_err());
    assert_eq!(
        second
            .mailbox_exchange(&replacement, None)
            .await
            .unwrap()
            .unwrap()["mailbox"]["head"],
        2
    );
    // Restore this isolated mailbox to an earlier committed position on one
    // replica. The other replica must discard a queued pre-restore head but
    // still be able to deliver the genuine lower head.
    let before_restore = MailboxHead {
        mailbox_id: mailbox.clone(),
        head: 2,
    };
    let mut restore = db.pool.begin().await.unwrap();
    sqlx::query("DELETE FROM station_host_mail WHERE mailbox_id=$1")
        .bind(&mailbox)
        .execute(&mut *restore)
        .await
        .unwrap();
    sqlx::query("UPDATE station_host_mailboxes SET head=0 WHERE mailbox_id=$1")
        .bind(&mailbox)
        .execute(&mut *restore)
        .await
        .unwrap();
    restore.commit().await.unwrap();
    let write_head = |text: String| async move {
        Heads::decode_with(
            text.as_bytes(),
            atem_client::control::relay::Accept {
                mailbox: true,
                native_mailbox: false,
            },
        )
        .unwrap()
        .mailbox
        .unwrap()
    };
    assert!(second
        .with_current_mailbox_head(&replacement, &before_restore, write_head)
        .await
        .is_none());
    let rewound = MailboxHead {
        mailbox_id: mailbox.clone(),
        head: 0,
    };
    assert_eq!(
        second
            .with_current_mailbox_head(&replacement, &rewound, write_head)
            .await,
        Some(rewound.clone())
    );
    let new_id = id();
    sqlx::query("UPDATE station_host_mailboxes SET mailbox_id=$2 WHERE mailbox_id=$1")
        .bind(&mailbox)
        .bind(&new_id)
        .execute(&db.pool)
        .await
        .unwrap();
    assert!(second
        .with_current_mailbox_head(&replacement, &rewound, write_head)
        .await
        .is_none());
    let new_history = MailboxHead {
        mailbox_id: new_id,
        head: 0,
    };
    assert_eq!(
        second
            .with_current_mailbox_head(&replacement, &new_history, write_head)
            .await,
        Some(new_history.clone())
    );
    let next = Binding::new(ORIGIN, 2).unwrap();
    assert!(!next.initialize(&db.pool, false).await.unwrap().ready);
    assert!(first.mailbox_exchange(&a, Some(&put)).await.is_err());
    drop(first);
    drop(second);
    db.cleanup().await;
}

/// A host that pairs again starts a new mailbox, and still finishes the mail it took from the one before.
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_mailbox_done_is_taken_for_the_hosts_earlier_mailbox() {
    let db = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 6).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    store.configure_delegated(ORIGIN, 1).await.unwrap();
    crate::station_integrations::tests::attach_test_room_owner(&store, ORIGIN).await;
    let (mut f, b_key) = two_hosts();
    f.publish(&store).await;
    checkpoint_binding(&store, &f, "bound", 1).await;
    let a = prove(&store, &f, "host-a", &f.host_key).await;
    let before = prove(&store, &f, "host-b", &b_key).await;
    let exchange = |link: HostBinding, call: Option<MailboxToStation>| {
        let store = store.clone();
        async move { store.mailbox_exchange(&link, call.as_ref()).await.unwrap() }
    };
    let mailbox = |frame: Option<Value>| {
        frame.unwrap()["mailbox"]["mailbox_id"].as_str().unwrap().to_owned()
    };
    for _ in 0..2 {
        let put = envelope(&f, f.created + 120_000, &id());
        assert_eq!(exchange(a.clone(), Some(put)).await.unwrap()["op"], "mailbox_stored");
    }
    let earlier = mailbox(exchange(before.clone(), None).await);

    let again = KeyId::new("host-b-again");
    f.keys.insert_ed25519(again.clone(), &[9; 32]);
    let host = HostRecord {
        host_id: "host-b".into(),
        host_trust_gen: 2,
        host_key: f.keys.public_key(&again).unwrap(),
        machine: None,
    };
    let expected = f.log.head();
    let entry = f.append("manager", "phone", Action::AddHost { host });
    let genesis = f.log.genesis_hash().to_hex();
    let status = store.append_test_entry(&genesis, "alice", entry, expected).await;
    assert_eq!(status, axum::http::StatusCode::OK);
    let after = prove(&store, &f, "host-b", &again).await;
    let current = mailbox(exchange(after.clone(), None).await);
    assert_ne!(current, earlier);

    let done = |mailbox: &str, position| {
        MailboxToStation::Done(MailboxDone {
            request_id: id(),
            mailbox_id: mailbox.into(),
            position,
        })
    };
    let left = || async {
        sqlx::query_scalar::<_, i64>(
            "SELECT position FROM station_host_mail WHERE mailbox_id=$1 ORDER BY position",
        )
        .bind(&earlier)
        .fetch_all(&db.pool)
        .await
        .unwrap()
    };
    // Its old mail is not read again, and no other host or replaced link finishes it.
    let sync = MailboxToStation::Sync(MailboxSync {
        request_id: id(),
        mailbox_id: earlier.clone(),
        after: 0,
    });
    assert_eq!(exchange(after.clone(), Some(sync)).await.unwrap()["code"], "forbidden");
    let other = done(&earlier, 1);
    assert_eq!(exchange(a.clone(), Some(other)).await.unwrap()["code"], "forbidden");
    assert!(exchange(before, Some(done(&earlier, 1))).await.is_none());
    assert_eq!(left().await, [1, 2]);
    for _ in 0..2 {
        let reply = exchange(after.clone(), Some(done(&earlier, 1))).await.unwrap();
        assert_eq!(reply["op"], "mailbox_done_result");
        assert_eq!(reply["mailbox_id"], earlier.as_str());
        assert_eq!(left().await, [2]);
    }

    // Not a mailbox of a later generation, or one from before the Station was restored.
    for change in ["host_trust_gen=3", "host_trust_gen=1, recovery_generation=9"] {
        sqlx::query(&format!("UPDATE station_host_mailboxes SET {change} WHERE mailbox_id=$1"))
        .bind(&earlier)
        .execute(&db.pool)
        .await
        .unwrap();
        let reply = exchange(after.clone(), Some(done(&earlier, 2))).await.unwrap();
        assert_eq!(reply["code"], "forbidden", "{change}");
    }
    assert_eq!(left().await, [2]);
    drop(store);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_mailbox_two_proved_websockets_recover_the_envelope_and_return_its_reply() {
    use crate::relay::tests::{connect_atem, next_client_json, send_json, spawn_relay, TestSocket};
    use atem_client::host_mail::{seal_result, unseal_envelope, unseal_result, VerifiedMail};
    use atem_client::session::host_work::{digest, result_id, ReplyState, ResultReply};
    use atem_client::session::items::{Receipt, Status};
    async fn routed(socket: &mut TestSocket, f: &Fixture, name: &str, key: &KeyId) {
        let challenge =
            HostChallenge::parse(next_client_json(socket).await.to_string().as_bytes()).unwrap();
        let proof = sign_host_route(
            &f.keys,
            key,
            &HostRouteBody::at(&f.log, name, name, &challenge),
        )
        .unwrap();
        send_json(socket, host_route_message(&proof)).await;
        assert_eq!(next_client_json(socket).await["op"], "host_route_ok");
        let first = next_client_json(socket).await;
        assert_eq!(first["op"], "heads");
        assert!(first.get("mailbox").is_none());
    }
    async fn wait_for(socket: &mut TestSocket, matches: impl Fn(&Value) -> bool) -> Value {
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            loop {
                let frame = next_client_json(socket).await;
                if matches(&frame) {
                    return frame;
                }
                assert_eq!(frame["op"], "heads", "{frame}");
            }
        })
        .await
        .unwrap()
    }
    async fn put_until(socket: &mut TestSocket, put: &MailboxPut, online: bool) {
        for _ in 0..100 {
            send_json(socket, put.to_json().unwrap()).await;
            if wait_for(socket, |v| v["op"] == "mailbox_stored").await["online"] == online {
                return;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        panic!("the receipt never said online {online}");
    }
    let db = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 6).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    store.configure_delegated(ORIGIN, 1).await.unwrap();
    crate::station_integrations::tests::attach_test_room_owner(&store, ORIGIN).await;
    let (mut f, b_key) = two_hosts();
    let a_enc = KeyId::new("host-a-mail-key");
    f.keys.insert_x25519(a_enc.clone(), &[9; 32]);
    f.publish(&store).await;
    let mut app = crate::tests::test_state();
    app.recovery = store.clone();
    app.relay.configure_recovery(store.clone());
    let hub = app.relay.clone();
    let watcher = app.relay.spawn_delegated_heads();
    let (base, server) = spawn_relay(app).await;
    let mut sender = connect_atem(&base, "phone", "host-a").await;
    routed(&mut sender, &f, "host-a", &f.host_key).await;
    let mut receiver = connect_atem(&base, "phone", "host-b").await;
    let features =
        serde_json::json!({"type":"relay","op":"host_features","v":1,"features":["host.senders"]});
    send_json(&mut receiver, features.clone()).await;
    routed(&mut receiver, &f, "host-b", &b_key).await;
    send_json(&mut receiver, features.clone()).await;
    // Before the first binding, the proved socket keeps its ordinary heads.
    let legacy = wait_for(&mut receiver, |v| v["op"] == "heads").await;
    assert!(legacy.get("mailbox").is_none());
    let test_put = envelope(&f, f.created + 120_000, &id());
    let calls = [
        test_put,
        MailboxToStation::Sync(MailboxSync {
            request_id: id(),
            mailbox_id: id(),
            after: 0,
        }),
        MailboxToStation::Done(MailboxDone {
            request_id: id(),
            mailbox_id: id(),
            position: 1,
        }),
    ];
    for call in calls {
        send_json(&mut sender, call.to_json().unwrap()).await;
        let refused = wait_for(&mut sender, |v| v["op"] != "heads").await;
        assert_eq!(refused, forbidden(&call, false).unwrap());
    }
    let count: i64 = sqlx::query_scalar("SELECT count(*) FROM station_host_mailboxes")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(count, 0);
    checkpoint_binding(&store, &f, "bound", 1).await;
    store.notify_delegated_change();
    let first = wait_for(&mut receiver, |v| v["mailbox"]["head"] == 0).await;
    let mailbox = first["mailbox"]["mailbox_id"].as_str().unwrap();
    let put = envelope(&f, f.created + 120_000, &id());
    send_json(&mut sender, put.to_json().unwrap()).await;
    let stored = wait_for(&mut sender, |v| v["op"] == "mailbox_stored").await;
    let MailboxToStation::Put(put) = put else {
        unreachable!()
    };
    let receipt = MailboxStored::decode(stored.to_string().as_bytes()).unwrap();
    receipt.answers(&put).unwrap();
    assert!(receipt.online, "the recipient has a proved link");
    let new_head = wait_for(&mut receiver, |v| v["mailbox"]["head"] == 1).await;
    assert_eq!(new_head["mailbox"]["mailbox_id"], mailbox);
    // A heads producer can finish its older snapshot before the page but reach
    // the socket queue afterwards. Check delivery through the real writer.
    let page_request = MailboxSync {
        request_id: id(),
        mailbox_id: mailbox.into(),
        after: 0,
    };
    send_json(&mut receiver, page_request.to_json().unwrap()).await;
    let page = wait_for(&mut receiver, |v| v["op"] == "mailbox_sync_result").await;
    let page = MailboxSyncResult::decode(page.to_string().as_bytes()).unwrap();
    page.answers(&page_request).unwrap();
    assert_eq!(page.objects[0].position, 1);
    let binding: sqlx::types::Json<HostBinding> = sqlx::query_scalar(
        "SELECT state->'routes'->'host-b' FROM remote_recovery_roots WHERE genesis_hash=$1",
    )
    .bind(f.log.genesis_hash().to_hex())
    .fetch_one(&db.pool)
    .await
    .unwrap();
    assert!(hub.local().send_scoped(
        &binding,
        crate::cluster::local::FrameScope::MailboxHeads,
        first.to_string()
    ));
    let barrier = serde_json::json!({"test": "after delayed notification"});
    assert!(hub
        .local()
        .send_required(&binding.connection.conn, barrier.to_string()));
    let mut saw_current_head = false;
    loop {
        let frame = next_client_json(&mut receiver).await;
        if frame == barrier {
            break;
        }
        assert_eq!(
            frame["mailbox"]["head"], 1,
            "a delayed head followed a newer page"
        );
        saw_current_head = true;
    }
    assert!(saw_current_head);
    // Whether the recipient is online is asked at each put, the same object's included.
    drop(receiver);
    put_until(&mut sender, &put, false).await;
    let mut receiver = connect_atem(&base, "phone", "host-b").await;
    // Connected, not yet proved: still no link.
    send_json(&mut sender, put.to_json().unwrap()).await;
    assert_eq!(wait_for(&mut sender, |v| v["op"] == "mailbox_stored").await["online"], false);
    routed(&mut receiver, &f, "host-b", &b_key).await;
    put_until(&mut sender, &put, true).await;
    send_json(&mut receiver, features.clone()).await;
    let resumed = wait_for(&mut receiver, |v| v["mailbox"]["head"] == 1).await;
    assert_eq!(resumed["mailbox"]["mailbox_id"], mailbox);
    let sync = MailboxSync {
        request_id: id(),
        mailbox_id: mailbox.into(),
        after: 0,
    };
    send_json(&mut receiver, sync.to_json().unwrap()).await;
    let page = wait_for(&mut receiver, |v| v["op"] == "mailbox_sync_result").await;
    let page = MailboxSyncResult::decode(page.to_string().as_bytes()).unwrap();
    page.answers(&sync).unwrap();
    let obj = page.objects[0].parse_object().unwrap();
    assert_eq!(obj, *put.object());
    let verified = VerifiedMail::verify(&obj, &f.keys.public_key(&f.host_key).unwrap()).unwrap();
    let EnvelopePlain::Cancel { id: task_id } =
        unseal_envelope(&f.keys, &f.enc_key, &verified).unwrap()
    else {
        panic!("wrong envelope")
    };
    let text = "reply from the second host";
    let answer = ResultReply {
        result_id: result_id(&task_id),
        state: ReplyState::Submitted,
        digest: digest(text.as_bytes()),
        text: text.into(),
        context: Vec::new(),
        submitted_at: Some(f.created),
        dropped: false,
    };
    let expected = Receipt::new(&task_id, Status::Completed, None, f.created, 2, Some(answer)).unwrap();
    let enc = f.keys.public_key(&a_enc).unwrap();
    let (_, original) = put.mail().unwrap();
    let fields = MailFields {
        account_id: original.account_id,
        genesis_hash: original.genesis_hash,
        sender: original.recipient,
        recipient: original.sender,
        enc_kid: enc_kid(&enc).unwrap(),
        id: id(),
        created_at: f.created,
        expires_at: f.created + 120_000,
        signed_at_head: f.log.head(),
        item: None,
    };
    let reply = MailboxPut::new(
        id(),
        seal_result(&f.keys, &b_key, &fields, &expected, &enc).unwrap(),
    );
    send_json(&mut receiver, reply.to_json().unwrap()).await;
    let stored = wait_for(&mut receiver, |v| v["op"] == "mailbox_stored").await;
    MailboxStored::decode(stored.to_string().as_bytes())
        .unwrap()
        .answers(&reply)
        .unwrap();
    send_json(&mut sender, features).await;
    let head = wait_for(&mut sender, |v| v["mailbox"]["head"] == 1).await;
    let own = head["mailbox"]["mailbox_id"].as_str().unwrap();
    assert_ne!(own, mailbox);
    let sync = MailboxSync {
        request_id: id(),
        mailbox_id: own.into(),
        after: 0,
    };
    send_json(&mut sender, sync.to_json().unwrap()).await;
    let page = wait_for(&mut sender, |v| v["op"] == "mailbox_sync_result").await;
    let page = MailboxSyncResult::decode(page.to_string().as_bytes()).unwrap();
    page.answers(&sync).unwrap();
    let obj = page.objects[0].parse_object().unwrap();
    let verified = VerifiedMail::verify(&obj, &f.keys.public_key(&b_key).unwrap()).unwrap();
    assert!(unseal_result(&f.keys, &f.enc_key, &verified).is_err());
    assert_eq!(unseal_result(&f.keys, &a_enc, &verified).unwrap(), expected);
    // Another host's mailbox is refused; only a link that announced
    // host.native_mail hears which mailbox the refusal is for.
    let foreign = [
        MailboxToStation::Sync(MailboxSync {
            request_id: id(),
            mailbox_id: mailbox.into(),
            after: 0,
        }),
        MailboxToStation::Done(MailboxDone {
            request_id: id(),
            mailbox_id: mailbox.into(),
            position: 1,
        }),
    ];
    for call in &foreign {
        send_json(&mut sender, call.to_json().unwrap()).await;
        let refused = wait_for(&mut sender, |v| v["op"] != "heads").await;
        assert_eq!(refused, forbidden(call, false).unwrap());
    }
    drop(sender);
    let mut sender = connect_atem(&base, "phone", "host-a").await;
    routed(&mut sender, &f, "host-a", &f.host_key).await;
    let both = serde_json::json!({"type":"relay","op":"host_features","v":1,
        "features":["host.native_mail","host.senders"]});
    send_json(&mut sender, both).await;
    wait_for(&mut sender, |v| v["mailbox"]["mailbox_id"] == own).await;
    for call in &foreign {
        send_json(&mut sender, call.to_json().unwrap()).await;
        let refused = wait_for(&mut sender, |v| v["op"] != "heads").await;
        assert_eq!(refused, forbidden(call, true).unwrap());
        assert_eq!(refused["mailbox_id"], mailbox);
    }
    let binding = prove(&store, &f, "host-a", &f.host_key).await;
    assert_eq!(
        store
            .with_mailbox_route(&binding, || std::future::ready(()))
            .await,
        Some(())
    );
    checkpoint_binding(&store, &f, "released", 2).await;
    assert!(store
        .mailbox_exchange(&binding, None)
        .await
        .unwrap()
        .is_none());
    assert!(store
        .with_mailbox_route(&binding, || std::future::ready(()))
        .await
        .is_none());
    watcher.abort();
    server.abort();
    drop(sender);
    drop(receiver);
    db.cleanup().await;
}
