use super::*;
use crate::test_database::TestDatabase;
use atem_client::{
    custody::{seal_copy, CustodyObject, Rotation},
    membership::{Entry, HostNow},
    KeyId, KeyProvider, SoftwareKeys,
};
use std::collections::{BTreeMap, BTreeSet};

const ENV: &str = "RECOVERY_TEST_DATABASE_URL";
/// The vectors' verifier clock: after every entry's `signed_at`.
const LIST_NOW: u64 = 1_793_264_500_000;

/// `custody-v1.json`, the core's custody vectors, byte for byte.
pub(crate) struct Vectors {
    v: Value,
    pub genesis: String,
    lists: BTreeMap<u64, Membership>,
}

impl Vectors {
    pub(crate) fn load() -> Self {
        let v: Value = serde_json::from_str(include_str!("fixtures/custody/custody-v1.json")).unwrap();
        let genesis = v["inputs"]["genesis_hash"].as_str().unwrap().to_owned();
        let account = v["inputs"]["account_id"].as_str().unwrap();
        let hash = Hash32::from_hex(&genesis).unwrap();
        let entries: Vec<Entry> = v["chain"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| Entry::parse_bytes(item["entry"].to_string().as_bytes()).unwrap())
            .collect();
        let clock = HostNow { wall_ms: LIST_NOW, mono_ms: 1_000, boot_id: "boot-1".into() };
        let lists = (1..=entries.len())
            .map(|head| {
                let list = Membership::verify_chain(account, &hash, &entries[..head], &clock).unwrap().membership;
                (head as u64, list)
            })
            .collect();
        Self { v, genesis, lists }
    }

    pub(crate) fn list(&self, head: &Value) -> &Membership {
        &self.lists[&head.as_u64().unwrap()]
    }

    /// An object's wire bytes (its compact JSON).
    pub(crate) fn bytes(&self, name: &str) -> Vec<u8> {
        let object = self.v["objects"].as_array().unwrap().iter().find(|o| o["name"] == name).unwrap();
        serde_json::to_vec(&object["object"]).unwrap()
    }

    async fn root(&self, pool: &PgPool) {
        let list = self.lists.values().last().unwrap();
        sqlx::query("INSERT INTO remote_recovery_roots (genesis_hash, account_subject, state) VALUES ($1, 'alice', $2)")
            .bind(&self.genesis)
            .bind(json!({"account": list.account_id(), "membership": list.to_stored(), "blobs": {}}))
            .execute(pool)
            .await
            .unwrap();
    }
}

/// A put as `RecoveryStore::custody_put` runs it, at an explicit list.
async fn put(pool: &PgPool, genesis: &str, link_host: &str, list: &Membership, object: &[u8]) -> PutAnswer {
    for _ in 0..ATTEMPTS {
        let mut tx = pool.begin().await.unwrap();
        if let Step::Answer(answer) = put_at(&mut tx, genesis, link_host, list, object).await.unwrap() {
            tx.commit().await.unwrap();
            return answer;
        }
    }
    panic!("a put that never committed");
}

async fn held(pool: &PgPool, genesis: &str, host: &str, device: &str) -> Option<Vec<u8>> {
    let slot = Slot { host_id: host.into(), device_id: device.into() };
    slot_bytes(&mut pool.acquire().await.unwrap(), genesis, &slot, false).await.unwrap()
}

async fn restore(pool: &PgPool, genesis: &str, host: &str, device: &str, bytes: &[u8]) {
    sqlx::query("INSERT INTO station_custody_slots VALUES ($1,$2,$3,$4)
        ON CONFLICT (genesis_hash, host_id, device_id) DO UPDATE SET object=EXCLUDED.object")
        .bind(genesis).bind(host).bind(device).bind(bytes)
        .execute(pool).await.unwrap();
}

#[test]
fn custody_puts_judged_alone_are_exactly_put_checks_first_two_steps() {
    let rig = Vectors::load();
    let mut alone = BTreeSet::new();
    for sequence in rig.v["station"].as_array().unwrap() {
        for step in sequence["steps"].as_array().unwrap() {
            let object = rig.bytes(step["put"].as_str().unwrap());
            let host = step["link_host"].as_str().unwrap();
            let full = put_check(&object, host, rig.list(&step["head"]), None).outcome;
            let early = judged_alone(&object, host);
            assert_eq!(early.is_some(), matches!(full.as_str(), "malformed" | "not_this_host"), "{}", step["put"]);
            if let Some(outcome) = early {
                assert_eq!(outcome, full, "{}", step["put"]);
                alone.insert(outcome.as_str());
            }
        }
    }
    assert_eq!(alone, BTreeSet::from(["malformed", "not_this_host"]));
    let oversize = format!(r#"{{"pad":"{}"}}"#, "a".repeat(atem_client::custody::object::MAX_OBJECT_BYTES));
    assert_eq!(judged_alone(oversize.as_bytes(), "host-a").map(Outcome::as_str), Some("malformed"));
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_custody_every_station_sequence_gives_each_outcome_and_slot() {
    let db = TestDatabase::migrated(ENV, 2).await;
    let rig = Vectors::load();
    rig.root(&db.pool).await;
    let sequences = rig.v["station"].as_array().unwrap();
    let (mut puts, mut outcomes) = (0, BTreeSet::new());
    for sequence in sequences {
        sqlx::query("DELETE FROM station_custody_slots").execute(&db.pool).await.unwrap();
        let mut head = None;
        for (i, step) in sequence["steps"].as_array().unwrap().iter().enumerate() {
            let what = format!("{} step {i}: {}", sequence["name"], step["put"]);
            let list = rig.list(&step["head"]);
            // The Station deletes at each new head, as its list changes.
            if head != Some(&step["head"]) {
                sync(&mut db.pool.acquire().await.unwrap(), &rig.genesis, list).await.unwrap();
                head = Some(&step["head"]);
            }
            let object = rig.bytes(step["put"].as_str().unwrap());
            let answer = put(&db.pool, &rig.genesis, step["link_host"].as_str().unwrap(), list, &object).await;
            let expect = &step["expect"];
            assert_eq!(answer.outcome.as_str(), expect["outcome"], "{what}: {answer:?}");
            match expect["stored"].as_str() {
                None => assert_eq!(answer.stored, None, "{what}"),
                Some(name) => assert_eq!(answer.stored, Some(rig.bytes(name)), "{what}"),
            }
            if let Some(slot) = &answer.slot {
                // The slot holds what the answer names; only a `stored` put moves it.
                let now = held(&db.pool, &rig.genesis, &slot.host_id, &slot.device_id).await;
                if answer.outcome.carries_stored() {
                    assert_eq!(now, answer.stored, "{what}");
                }
                if answer.outcome == Outcome::Stored {
                    assert_eq!(now.as_deref(), Some(object.as_slice()), "{what}: stored verbatim");
                }
            }
            // Written as the core's frame reads it.
            let text = atem_client::control::CustodyPutResult::of_answer(uuid::Uuid::new_v4().to_string(), &answer)
                .unwrap()
                .to_text()
                .unwrap();
            assert!(atem_client::control::CustodyPutResult::decode(text.as_bytes()).is_ok(), "{what}");
            outcomes.insert(answer.outcome.as_str());
            puts += 1;
        }
    }
    assert_eq!((sequences.len(), puts), (8, 38));
    assert_eq!(outcomes.len(), 15, "every outcome: {outcomes:?}");
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_custody_keeps_a_copy_only_while_it_counts() {
    let db = TestDatabase::migrated(ENV, 2).await;
    let rig = Vectors::load();
    rig.root(&db.pool).await;
    let cases = rig.v["station_keeps"].as_array().unwrap();
    for case in cases {
        let copy = rig.bytes(case["copy"].as_str().unwrap());
        let slot = slot_of(&copy).unwrap();
        for (head, kept) in case["kept_at"].as_object().unwrap() {
            restore(&db.pool, &rig.genesis, &slot.host_id, &slot.device_id, &copy).await;
            let list = &rig.lists[&head.parse::<u64>().unwrap()];
            sync(&mut db.pool.acquire().await.unwrap(), &rig.genesis, list).await.unwrap();
            let now = held(&db.pool, &rig.genesis, &slot.host_id, &slot.device_id).await;
            assert_eq!(now.is_some(), kept.as_bool().unwrap(), "{} at head {head}", case["copy"]);
        }
    }
    assert_eq!(cases.len(), 5);
    // Bytes that don't read are judged by their slot: kept on a live one.
    let (live, gone) = (rig.list(&json!(7)), rig.list(&json!(8)));
    restore(&db.pool, &rig.genesis, "host-a", "dev-phone", b"not a copy").await;
    sync(&mut db.pool.acquire().await.unwrap(), &rig.genesis, live).await.unwrap();
    assert!(held(&db.pool, &rig.genesis, "host-a", "dev-phone").await.is_some());
    sync(&mut db.pool.acquire().await.unwrap(), &rig.genesis, gone).await.unwrap();
    assert!(held(&db.pool, &rig.genesis, "host-a", "dev-phone").await.is_none());
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_custody_unreadable_slots_count_as_empty_and_refusals_move_nothing() {
    let db = TestDatabase::migrated(ENV, 2).await;
    let rig = Vectors::load();
    rig.root(&db.pool).await;
    let list = rig.list(&json!(6));
    let e1 = rig.bytes("e1-dev-mac");
    let unreadable = b"{\"not\":\"a copy\"}".to_vec();
    restore(&db.pool, &rig.genesis, "host-a", "dev-mac", &unreadable).await;
    // A refusal reads the unreadable slot as empty: no `stored`, nothing moved.
    let refused = put(&db.pool, &rig.genesis, "host-a", list, &rig.bytes("signed-by-host-evil")).await;
    assert_eq!((refused.outcome.as_str(), refused.stored.as_deref()), ("bad_signature", None));
    assert!(refused.slot_unreadable);
    assert_eq!(held(&db.pool, &rig.genesis, "host-a", "dev-mac").await, Some(unreadable));
    let stored = put(&db.pool, &rig.genesis, "host-a", list, &e1).await;
    assert_eq!(stored.outcome, Outcome::Stored);
    assert!(stored.slot_unreadable, "the put replaced bytes that didn't read");
    assert_eq!(held(&db.pool, &rig.genesis, "host-a", "dev-mac").await, Some(e1.clone()));
    // Every refusal leaves the copy, naming it when the put names its slot.
    for (name, host, stored) in [
        ("e1-dev-mac", "host-b", None),
        ("unknown-field", "host-a", None),
        ("signed-by-host-evil", "host-a", Some(&e1)),
        ("head-7", "host-a", Some(&e1)),
        ("sealed-hash-other", "host-a", Some(&e1)),
    ] {
        let answer = put(&db.pool, &rig.genesis, host, list, &rig.bytes(name)).await;
        assert!(matches!(answer.outcome, Outcome::Refused(_)), "{name}");
        assert_eq!(answer.stored.as_ref(), stored, "{name}");
        assert_eq!(held(&db.pool, &rig.genesis, "host-a", "dev-mac").await, Some(e1.clone()), "{name}");
    }
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_custody_a_put_into_a_slot_that_filled_meanwhile_is_judged_again() {
    let db = TestDatabase::migrated(ENV, 8).await;
    let rig = Vectors::load();
    rig.root(&db.pool).await;
    let list = rig.list(&json!(8)).clone();
    let (e1, e3) = (rig.bytes("e1-dev-mac"), rig.bytes("e3-dev-mac"));
    // The first put holds its insert; the second judged the same empty slot.
    let mut first = db.pool.begin().await.unwrap();
    assert!(matches!(put_at(&mut first, &rig.genesis, "host-a", &list, &e3).await.unwrap(), Step::Answer(_)));
    let second = {
        let (pool, genesis, list, e1) = (db.pool.clone(), rig.genesis.clone(), list.clone(), e1.clone());
        tokio::spawn(async move {
            let mut tx = pool.begin().await.unwrap();
            matches!(put_at(&mut tx, &genesis, "host-a", &list, &e1).await.unwrap(), Step::Moved)
        })
    };
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    first.commit().await.unwrap();
    assert!(second.await.unwrap(), "the compare-and-swap missed");
    let again = put(&db.pool, &rig.genesis, "host-a", &list, &e1).await;
    assert_eq!(again.outcome, Outcome::CustodySuperseded);
    assert_eq!(again.stored, Some(e3.clone()));

    // Many puts of one slot at once: the slot ends at the highest copy, every
    // answer names what the slot held when it committed, and the highest copy
    // is `stored` once, then `unchanged`.
    sqlx::query("DELETE FROM station_custody_slots").execute(&db.pool).await.unwrap();
    let names = ["e1-dev-mac", "e2-dev-mac", "e3-dev-mac", "e3-dev-mac", "e2-dev-mac", "e1-dev-mac"];
    let tasks: Vec<_> = names
        .iter()
        .map(|name| {
            let (pool, genesis, list, object) = (db.pool.clone(), rig.genesis.clone(), list.clone(), rig.bytes(name));
            tokio::spawn(async move {
                let answer = put(&pool, &genesis, "host-a", &list, &object).await;
                (object, answer)
            })
        })
        .collect();
    let mut stored_e3 = 0;
    for task in tasks {
        let (object, answer) = task.await.unwrap();
        match answer.outcome {
            Outcome::Stored => {
                assert_eq!(answer.stored.as_ref(), Some(&object));
                stored_e3 += usize::from(object == e3);
            }
            Outcome::Unchanged => assert_eq!(answer.stored.as_ref(), Some(&object)),
            Outcome::CustodySuperseded => assert!(answer.stored.is_some_and(|s| s != object)),
            other => panic!("{other:?}"),
        }
    }
    assert_eq!(stored_e3, 1);
    assert_eq!(held(&db.pool, &rig.genesis, "host-a", "dev-mac").await, Some(e3));
    db.cleanup().await;
}

/// A copy of the push fixture's host-a for `device`, at `epoch`.
pub(crate) fn fixture_copy(keys: &SoftwareKeys, host_key: &KeyId, log: &Membership, device: &str, epoch: u64) -> CustodyObject {
    let mut unlock = SoftwareKeys::new();
    unlock.insert_ed25519(KeyId::new("unlock"), &[6; 32]);
    let unlock_auth_pub = *unlock.public_key(&KeyId::new("unlock")).unwrap().as_32().unwrap();
    let rotation = Rotation {
        account_id: log.account_id().into(),
        genesis_hash: log.genesis_hash(),
        host_id: "host-a".into(),
        host_trust_gen: log.host("host-a").unwrap().host_trust_gen,
        unlock_auth_pub,
        epoch,
        storage_kid: format!("{epoch:08x}"),
        prev_storage_kid: None,
        created_at: 1_000 + epoch,
        signed_at_head: log.head(),
    };
    seal_copy(keys, host_key, &rotation, &custodian(log, device).unwrap(), &[7; 32]).unwrap()
}

#[cfg(feature = "delegated-host-work")]
mod delegated {
    use super::*;
    use crate::remote_api::{host_route_tests::proof, push_ingress::tests::Fixture};
    use atem_client::{
        host_route::HostChallenge,
        membership::{sign_entry, Action, Member, MemberKind, Role},
    };
    use axum::{
        body::to_bytes as body_bytes,
        http::{Method, Request},
        Router,
    };
    use tower::ServiceExt;

    const ORIGIN: &str = "https://station-dev.agora.build";

    fn app(store: Arc<RecoveryStore>) -> Router {
        let mut state = crate::tests::test_state();
        state.accounts = Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
            state.knowledge.clone(),
            state.vault.clone(),
            Arc::new(crate::remote_api::recovery::tests::TestAccountVerifier),
        ));
        state.recovery = store;
        Router::new().nest("/api/remote/v1", crate::remote_api::routes()).with_state(state)
    }

    async fn call(
        app: &Router,
        method: Method,
        uri: &str,
        login: &str,
        headers: &[(&str, &str)],
        body: Vec<u8>,
    ) -> (StatusCode, Vec<u8>, Option<String>) {
        let mut request = Request::builder().method(method).uri(uri).header("authorization", format!("Bearer {login}"));
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        let response = app.clone().oneshot(request.body(Body::from(body)).unwrap()).await.unwrap();
        let status = response.status();
        let kind = response.headers().get("content-type").map(|v| v.to_str().unwrap().to_owned());
        (status, body_bytes(response.into_body(), 1 << 20).await.unwrap().to_vec(), kind)
    }

    fn code(body: &[u8]) -> String {
        serde_json::from_slice::<Value>(body).unwrap()["error"]["code"].as_str().unwrap_or_default().to_owned()
    }

    /// The fixture's list with a second custodian, "tablet".
    fn with_tablet(f: &mut Fixture) {
        let tablet = KeyId::new("tablet");
        f.keys.insert_p256(tablet.clone(), &TABLET).unwrap();
        let enc = KeyId::new("tablet-enc");
        f.keys.insert_x25519(enc.clone(), &[10; 32]);
        let member = Member {
            device_id: "tablet".into(),
            auth_key: f.keys.public_key(&tablet).unwrap(),
            kind: MemberKind::Native {
                enc_key: f.keys.public_key(&enc).unwrap(),
                roles: [Role::Control, Role::Manage, Role::View].into(),
            },
        };
        let entry = sign_entry(&f.keys, &KeyId::new("manager"), f.log.draft("phone", f.created, &Action::Add { member })).unwrap();
        let mut entries = f.log.entries().to_vec();
        entries.push(entry);
        f.log = Membership::verify_chain(f.log.account_id(), &f.log.genesis_hash(), &entries, &now()).unwrap().membership;
    }

    struct Station {
        db: TestDatabase,
        store: Arc<RecoveryStore>,
        f: Fixture,
        link: HostBinding,
    }

    async fn station() -> Station {
        let db = TestDatabase::migrated(ENV, 8).await;
        let store = RecoveryStore::postgres(db.pool.clone());
        store.configure_delegated(ORIGIN, 1).await.unwrap();
        crate::station_integrations::tests::attach_test_room_owner(&store, ORIGIN).await;
        let mut f = Fixture::new(now().wall_ms);
        with_tablet(&mut f);
        f.publish(&store).await;
        let challenge = HostChallenge::new("phone");
        let (link, _) = store
            .admit_host(
                &proof(&f.keys, &f.host_key, &f.log, &challenge, "host-a").to_string(),
                challenge.nonce,
                "phone",
                "host-a",
                crate::cluster::ConnRef::new(&uuid::Uuid::new_v4().to_string(), "local"),
            )
            .await
            .unwrap();
        Station { db, store, f, link }
    }

    /// The P-256 secrets of the fixture's "manager" (the phone) and the tablet.
    const PHONE: [u8; 32] = [1; 32];
    const TABLET: [u8; 32] = [9; 32];

    fn signature(secret: &[u8; 32], genesis: &str, host: &str, device: &str, challenge: &str) -> String {
        use p256::ecdsa::{signature::Signer, Signature, SigningKey};
        let read = Read { host: host.into(), device: device.into(), challenge: challenge.into(), signature: [0; 64] };
        let sig: Signature = SigningKey::from_slice(secret).unwrap().sign(&read.message(genesis).unwrap());
        // Low S, as `RemoteP256Signature.normalize` sends it.
        b64u(&sig.normalize_s().unwrap_or(sig).to_bytes())
    }

    async fn challenge(app: &Router, genesis: &str, device: &str) -> (StatusCode, Value) {
        let (status, body, _) = call(
            app,
            Method::POST,
            &format!("/api/remote/v1/logs/{genesis}/custody/challenges"),
            "alice",
            &[("content-type", "application/json")],
            json!({"device_id": device}).to_string().into_bytes(),
        )
        .await;
        (status, serde_json::from_slice(&body).unwrap())
    }

    async fn fresh(app: &Router, genesis: &str, device: &str) -> String {
        let (status, minted) = challenge(app, genesis, device).await;
        assert_eq!(status, StatusCode::OK);
        minted["challenge"].as_str().unwrap().to_owned()
    }

    async fn read(app: &Router, genesis: &str, host: &str, device: &str, challenge: &str, sig: &str) -> (StatusCode, Vec<u8>, Option<String>) {
        let headers = [("astation-custody-challenge", challenge), ("astation-custody-signature", sig)];
        let uri = format!("/api/remote/v1/logs/{genesis}/hosts/{host}/custody/{device}");
        call(app, Method::GET, &uri, "alice", &headers, vec![]).await
    }

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_delegated_custody_puts_from_two_replicas_and_list_changes() {
        let s = station().await;
        let other = RecoveryStore::postgres(s.db.reconnect(4).await);
        other.configure_delegated(ORIGIN, 1).await.unwrap();
        other.set_verifier_portal(s.store.verifier_portal.get().unwrap()).unwrap();
        let copies: Vec<Vec<u8>> =
            (1..=4).map(|e| fixture_copy(&s.f.keys, &s.f.host_key, &s.f.log, "phone", e).to_bytes()).collect();
        let puts = copies.iter().flat_map(|copy| [(&s.store, copy), (&other, copy)]);
        let answers = futures_util::future::join_all(puts.map(|(store, copy)| store.custody_put(&s.link, copy))).await;
        let outcomes: Vec<Outcome> = answers.into_iter().map(|a| a.unwrap().unwrap().outcome).collect();
        assert!(outcomes.contains(&Outcome::Stored), "{outcomes:?}");
        assert!(outcomes.iter().all(|o| o.carries_stored()), "{outcomes:?}");
        let slot = Slot { host_id: "host-a".into(), device_id: "phone".into() };
        let mut db = s.db.pool.acquire().await.unwrap();
        assert_eq!(slot_bytes(&mut db, &s.link.genesis, &slot, false).await.unwrap(), Some(copies[3].clone()));
        // A newer add_host of the host deletes its copies; its old link gets no answer.
        let mut host = s.f.log.host("host-a").unwrap().clone();
        host.host_trust_gen += 1;
        let entry =
            sign_entry(&s.f.keys, &KeyId::new("manager"), s.f.log.draft("phone", s.f.created, &Action::AddHost { host })).unwrap();
        assert_eq!(s.store.append_test_entry(&s.link.genesis, "alice", entry, s.f.log.head()).await, StatusCode::OK);
        assert_eq!(slot_bytes(&mut db, &s.link.genesis, &slot, false).await.unwrap(), None);
        assert!(s.store.custody_put(&s.link, &copies[0]).await.unwrap().is_none());
        drop(db);
        drop(other);
        s.db.cleanup().await;
    }

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_delegated_custody_read_is_the_custodians_own_signed_and_once() {
        let s = station().await;
        let genesis = s.link.genesis.clone();
        let app = app(s.store.clone());
        let phone = fixture_copy(&s.f.keys, &s.f.host_key, &s.f.log, "phone", 1).to_bytes();
        let tablet = fixture_copy(&s.f.keys, &s.f.host_key, &s.f.log, "tablet", 1).to_bytes();
        for copy in [&phone, &tablet] {
            assert_eq!(s.store.custody_put(&s.link, copy).await.unwrap().unwrap().outcome, Outcome::Stored);
        }
        let (manager, tablet_key) = (&PHONE, &TABLET);
        let sign = |key: &[u8; 32], host: &str, device: &str, c: &str| signature(key, &genesis, host, device, c);

        let (status, minted) = challenge(&app, &genesis, "phone").await;
        assert_eq!(status, StatusCode::OK);
        let c = minted["challenge"].as_str().unwrap().to_owned();
        assert!(minted["expires_at"].as_u64().unwrap() > now().wall_ms);
        let (status, body, kind) = read(&app, &genesis, "host-a", "phone", &c, &sign(manager, "host-a", "phone", &c)).await;
        assert_eq!((status, kind.as_deref()), (StatusCode::OK, Some("application/json")));
        assert_eq!(body, phone, "the exact bytes the put stored");
        // Replay.
        let (status, body, _) = read(&app, &genesis, "host-a", "phone", &c, &sign(manager, "host-a", "phone", &c)).await;
        assert_eq!((status, code(&body).as_str()), (StatusCode::FORBIDDEN, "custody_read_refused"));

        // A wrong signature spends the challenge.
        let c = fresh(&app, &genesis, "phone").await;
        let (status, _, _) = read(&app, &genesis, "host-a", "phone", &c, &sign(tablet_key, "host-a", "phone", &c)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        let (status, _, _) = read(&app, &genesis, "host-a", "phone", &c, &sign(manager, "host-a", "phone", &c)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        // Signed for another host than the path names.
        let c = fresh(&app, &genesis, "phone").await;
        let (status, _, _) = read(&app, &genesis, "host-a", "phone", &c, &sign(manager, "host-b", "phone", &c)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);

        // Another device's slot: with the phone's challenge, or with the
        // tablet's challenge and the phone's key.
        let c = fresh(&app, &genesis, "phone").await;
        let (status, _, _) = read(&app, &genesis, "host-a", "tablet", &c, &sign(manager, "host-a", "tablet", &c)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        let c = fresh(&app, &genesis, "tablet").await;
        let (status, _, _) = read(&app, &genesis, "host-a", "tablet", &c, &sign(manager, "host-a", "tablet", &c)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        let c = fresh(&app, &genesis, "tablet").await;
        let (status, body, _) = read(&app, &genesis, "host-a", "tablet", &c, &sign(tablet_key, "host-a", "tablet", &c)).await;
        assert_eq!((status, body), (StatusCode::OK, tablet));

        // No copy, a high-S signature, a malformed header, a stranger's login.
        let c = fresh(&app, &genesis, "phone").await;
        let (status, body, _) = read(&app, &genesis, "host-b", "phone", &c, &sign(manager, "host-b", "phone", &c)).await;
        assert_eq!((status, code(&body).as_str()), (StatusCode::NOT_FOUND, "custody_not_found"));
        let c = fresh(&app, &genesis, "phone").await;
        let low = b64u_decode_array::<64>(&sign(manager, "host-a", "phone", &c)).unwrap();
        let (r, s_low) = p256::ecdsa::Signature::from_slice(&low).unwrap().split_scalars();
        let high = p256::ecdsa::Signature::from_scalars(r, -*s_low).unwrap().to_bytes();
        let (status, _, _) = read(&app, &genesis, "host-a", "phone", &c, &b64u(&high)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        let (status, body, _) = read(&app, &genesis, "host-a", "phone", "short", "short").await;
        assert_eq!((status, code(&body).as_str()), (StatusCode::BAD_REQUEST, "invalid_custody_request"));
        let uri = format!("/api/remote/v1/logs/{genesis}/custody/challenges");
        let (status, body, _) = call(&app, Method::POST, &uri, "bob", &[], json!({"device_id": "phone"}).to_string().into_bytes()).await;
        assert_eq!((status, code(&body).as_str()), (StatusCode::NOT_FOUND, "recovery_record_not_found"));

        // Only custodians get challenges, at most eight live per device.
        assert_eq!(challenge(&app, &genesis, "host-a").await.0, StatusCode::FORBIDDEN);
        sqlx::query("DELETE FROM station_custody_challenges").execute(&s.db.pool).await.unwrap();
        for _ in 0..MAX_CHALLENGES {
            assert_eq!(challenge(&app, &genesis, "tablet").await.0, StatusCode::OK);
        }
        let (status, body) = challenge(&app, &genesis, "tablet").await;
        assert_eq!((status, body["error"]["code"].as_str()), (StatusCode::TOO_MANY_REQUESTS, Some("custody_challenge_limit")));
        // An expired challenge is refused.
        sqlx::query("UPDATE station_custody_challenges SET expires_at_ms=1").execute(&s.db.pool).await.unwrap();
        let c: String = sqlx::query_scalar("SELECT challenge FROM station_custody_challenges LIMIT 1")
            .fetch_one(&s.db.pool)
            .await
            .unwrap();
        let (status, _, _) = read(&app, &genesis, "host-a", "tablet", &c, &sign(tablet_key, "host-a", "tablet", &c)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        drop(app);
        s.db.cleanup().await;
    }
}
