use super::*;
use crate::remote_api::push_ingress::tests::Fixture;
use crate::remote_api::recovery::manager_requests;
use atem_client::{
    canonical::jcs,
    encoding::{b64u, enc},
    membership::{sign_entry, Action, HostNow, Member, MemberKind, Role, RolesChange},
    KeyId, KeyProvider,
};
use p256::ecdsa::{signature::Signer, Signature, SigningKey};
use serde_json::Value;

const ORIGIN: &str = "https://station.test";
const T0: u64 = 1_700_000_000_000;
/// The fixture's genesis manager, a phone.
const PHONE: (&str, [u8; 32]) = ("phone", [1; 32]);
/// A Mac manager.
const DESK: (&str, [u8; 32]) = ("desk", [11; 32]);
/// Enrolled viewers.
const TABLET: (&str, [u8; 32]) = ("tablet", [6; 32]);
const LAPTOP: (&str, [u8; 32]) = ("laptop", [8; 32]);

fn append(f: &mut Fixture, action: Action) {
    let clock = HostNow { wall_ms: f.created, mono_ms: 0, boot_id: "test".into() };
    let entry = sign_entry(&f.keys, &KeyId::new("manager"), f.log.draft("phone", f.created, &action)).unwrap();
    let next = f.log.evaluate_objects(&[entry.object().clone()], &clock);
    assert_eq!(next.appended, 1, "{:?}", next.stop);
    f.log = next.next;
}

fn add(f: &mut Fixture, device: &str, secret: [u8; 32]) {
    let auth = KeyId::new(device);
    let encryption = KeyId::new(format!("{device}-encryption"));
    f.keys.insert_p256(auth.clone(), &secret).unwrap();
    f.keys.insert_x25519(encryption.clone(), &[secret[0] + 1; 32]);
    let member = Member {
        device_id: device.into(),
        auth_key: f.keys.public_key(&auth).unwrap(),
        kind: MemberKind::Native { enc_key: f.keys.public_key(&encryption).unwrap(), roles: [Role::View].into() },
    };
    append(f, Action::Add { member });
}

fn promote(f: &mut Fixture, device: &str) {
    append(f, Action::SetRoles {
        device_id: device.into(),
        change: RolesChange::Native([Role::View, Role::Control, Role::Manage].into()),
    });
}

/// "phone" and "desk" manage. "tablet" and "laptop" are enrolled viewers.
fn fixture() -> Fixture {
    let mut f = Fixture::new(T0 - 3_600_000);
    add(&mut f, "desk", DESK.1);
    promote(&mut f, "desk");
    add(&mut f, "tablet", TABLET.1);
    add(&mut f, "laptop", LAPTOP.1);
    f
}

fn sign<T: Serialize>(label: &[u8], body: T, secret: [u8; 32]) -> Signed<T> {
    let canonical = jcs(&serde_json::to_value(&body).unwrap()).unwrap();
    let sig: Signature = SigningKey::from_slice(&secret).unwrap().sign(&enc(&[label, canonical.as_bytes()]));
    let sig = sig.normalize_s().unwrap_or(sig);
    Signed { body, sig: b64u(&sig.to_bytes()) }
}

fn body(f: &Fixture, manager: &str, target: &str, created: u64) -> Offer {
    Offer {
        station: ORIGIN.into(),
        account: f.log.account_id().into(),
        genesis: f.log.genesis_hash().to_hex(),
        head: f.log.head().hash.to_hex(),
        id: b64u(&Hash32::of_enc(&[manager.as_bytes(), target.as_bytes(), &created.to_be_bytes()]).0),
        manager: manager.into(),
        target: target.into(),
        name: "Truck".into(),
        created,
        expires: created + 300_000,
    }
}

fn offer(f: &Fixture, manager: (&str, [u8; 32]), target: &str, created: u64) -> Signed<Offer> {
    sign(OFFER, body(f, manager.0, target, created), manager.1)
}

fn answer(offer: &Signed<Offer>, signer: (&str, [u8; 32]), answer: Answer) -> Command {
    let body = Decision { offer: digest(offer).unwrap(), signer: signer.0.into(), answer };
    Command::Decide(offer.body.id.clone(), sign(DECISION, body, signer.1))
}

fn create(offer: &Signed<Offer>) -> Command {
    Command::Create(offer.body.id.clone(), offer.clone())
}

#[derive(Default)]
struct Station {
    records: BTreeMap<String, Record>,
    requested: BTreeSet<String>,
}

impl Station {
    fn run(&mut self, f: &Fixture, command: Command, now: u64) -> Result<Value, (StatusCode, Value)> {
        match apply(&mut self.records, &self.requested, &f.log, ORIGIN, command, now) {
            Ok((StatusCode::OK, Json(body))) => Ok(body),
            Ok((status, Json(body))) | Err((status, Json(body))) => Err((status, body["error"]["code"].clone())),
        }
    }

    fn listed(&mut self, f: &Fixture, now: u64) -> Vec<Value> {
        let inbox = self.run(f, Command::Inbox, now).unwrap();
        assert_eq!(inbox["now"], json!(now));
        inbox["offers"].as_array().unwrap().clone()
    }
}

fn code(status: StatusCode, code: &str) -> (StatusCode, Value) {
    (status, json!(code))
}

#[test]
fn the_offered_device_accepts_once_and_both_sides_can_read_the_receipt() {
    let f = fixture();
    let mut station = Station::default();
    let o = offer(&f, DESK, "tablet", T0);
    assert_eq!(station.run(&f, create(&o), T0).unwrap(), json!({"offer": o, "decision": null}));
    // A lost reply retries the same offer.
    assert_eq!(station.run(&f, create(&o), T0 + 1).unwrap(), json!({"offer": o, "decision": null}));
    // The inbox carries the signed offer, so the target verifies it without another read.
    assert_eq!(station.listed(&f, T0 + 1_000), vec![json!(o)]);
    let accept = answer(&o, TABLET, Answer::Accept {});
    let receipt = station.run(&f, accept, T0 + 2_000).unwrap();
    assert_eq!(receipt["decision"]["body"]["answer"], json!({"action": "accept"}));
    // The exact retry after a lost reply returns the same receipt; any other answer has lost.
    assert_eq!(station.run(&f, answer(&o, TABLET, Answer::Accept {}), T0 + 3_000).unwrap(), receipt);
    for late in [answer(&o, TABLET, Answer::Decline {}), answer(&o, DESK, Answer::Cancel {})] {
        assert_eq!(station.run(&f, late, T0 + 3_000).unwrap_err(), code(StatusCode::CONFLICT, "manager_offer_changed"));
    }
    assert!(station.listed(&f, T0 + 3_000).is_empty());
    assert_eq!(station.run(&f, Command::Get(o.body.id.clone()), T0 + 3_000).unwrap(), receipt);
    // Readable for five minutes after the original deadline, then gone.
    let end = o.body.expires + 300_000;
    assert_eq!(station.run(&f, Command::Get(o.body.id.clone()), end - 1).unwrap(), receipt);
    assert_eq!(station.run(&f, Command::Get(o.body.id.clone()), end).unwrap_err(),
        code(StatusCode::NOT_FOUND, "manager_offer_not_found"));
}

/// Only the named device can accept or decline, with its own key. Any current manager can
/// withdraw. An agent's Always allow has no answer here.
#[test]
fn only_the_named_device_answers_and_any_manager_withdraws() {
    let f = fixture();
    let mut station = Station::default();
    let o = offer(&f, DESK, "tablet", T0);
    station.run(&f, create(&o), T0).unwrap();
    let bad = code(StatusCode::BAD_REQUEST, "invalid_manager_offer");
    let forged = Decision { offer: digest(&o).unwrap(), signer: "tablet".into(), answer: Answer::Accept {} };
    for refused in [
        answer(&o, LAPTOP, Answer::Accept {}),
        answer(&o, DESK, Answer::Accept {}),
        answer(&o, PHONE, Answer::Decline {}),
        answer(&o, TABLET, Answer::Cancel {}),
        answer(&o, LAPTOP, Answer::Cancel {}),
        // Named as the target but signed by another device's key.
        Command::Decide(o.body.id.clone(), sign(DECISION, forged, LAPTOP.1)),
        // Signed for another offer.
        Command::Decide(o.body.id.clone(), sign(DECISION,
            Decision { offer: "ab".repeat(32), signer: "tablet".into(), answer: Answer::Accept {} }, TABLET.1)),
    ] {
        assert_eq!(station.run(&f, refused, T0 + 1_000).unwrap_err(), bad);
    }
    for action in ["always_allow", "approve"] {
        assert!(serde_json::from_value::<Answer>(json!({"action": action})).is_err());
    }
    assert_eq!(station.run(&f, Command::Get(o.body.id.clone()), T0 + 1_000).unwrap()["decision"], Value::Null);
    // Another manager withdraws the desk's offer; the device can no longer accept it.
    let cancelled = station.run(&f, answer(&o, PHONE, Answer::Cancel {}), T0 + 2_000).unwrap();
    assert_eq!(cancelled["decision"]["body"]["signer"], "phone");
    assert_eq!(station.run(&f, answer(&o, TABLET, Answer::Accept {}), T0 + 3_000).unwrap_err(),
        code(StatusCode::CONFLICT, "manager_offer_changed"));
    // A decline is the device's own answer.
    let next = offer(&f, PHONE, "laptop", T0 + 4_000);
    station.run(&f, create(&next), T0 + 4_000).unwrap();
    let declined = station.run(&f, answer(&next, LAPTOP, Answer::Decline {}), T0 + 5_000).unwrap();
    assert_eq!(declined["decision"]["body"]["answer"], json!({"action": "decline"}));
}

#[test]
fn an_offer_binds_the_station_list_head_manager_target_and_deadline() {
    let mut f = fixture();
    let mut station = Station::default();
    let changed = code(StatusCode::CONFLICT, "manager_offer_changed");
    let bad = code(StatusCode::BAD_REQUEST, "invalid_manager_offer");
    let resigned = |edit: &dyn Fn(&mut Offer), secret: [u8; 32]| {
        let mut b = body(&f, "desk", "tablet", T0);
        edit(&mut b);
        sign(OFFER, b, secret)
    };
    for o in [
        resigned(&|b| b.station = "https://other.test".into(), DESK.1),
        resigned(&|b| b.account = "other-account".into(), DESK.1),
        resigned(&|b| b.genesis = "ab".repeat(32), DESK.1),
        resigned(&|b| b.head = "cd".repeat(32), DESK.1),
        // Not a manager, a manager already, itself, or a device not on the list.
        resigned(&|b| b.manager = "laptop".into(), LAPTOP.1),
        resigned(&|b| b.target = "phone".into(), DESK.1),
        resigned(&|b| b.target = "desk".into(), DESK.1),
        resigned(&|b| b.target = "watch".into(), DESK.1),
        // Made in the future.
        resigned(&|b| { b.created = T0 + 1_000; b.expires = T0 + 2_000 }, DESK.1),
    ] {
        assert_eq!(station.run(&f, create(&o), T0).unwrap_err(), changed, "{:?}", o.body);
    }
    for o in [
        resigned(&|_| {}, PHONE.1),
        resigned(&|b| b.expires = T0 + 300_001, DESK.1),
        resigned(&|b| b.expires = T0, DESK.1),
        resigned(&|b| b.name = " Truck".into(), DESK.1),
        resigned(&|b| b.name = "Tru\u{200b}ck".into(), DESK.1),
        resigned(&|b| b.id = b64u(&[1; 31]), DESK.1),
    ] {
        assert_eq!(station.run(&f, create(&o), T0).unwrap_err(), bad, "{:?}", o.body);
    }
    let late = offer(&f, DESK, "tablet", T0);
    assert_eq!(station.run(&f, create(&late), late.body.expires).unwrap_err(),
        code(StatusCode::GONE, "manager_offer_expired"));
    // Reusing an ID for a different offer is refused.
    let o = offer(&f, DESK, "tablet", T0);
    station.run(&f, create(&o), T0).unwrap();
    let mut other = body(&f, "desk", "laptop", T0);
    other.id = o.body.id.clone();
    assert_eq!(station.run(&f, create(&sign(OFFER, other, DESK.1)), T0).unwrap_err(), changed);
    // Any list change closes it: the device's keys and roles were reviewed at that head.
    add(&mut f, "watch", [13; 32]);
    assert!(station.listed(&f, T0 + 1_000).is_empty());
    assert_eq!(station.run(&f, answer(&o, TABLET, Answer::Accept {}), T0 + 1_000).unwrap_err(), changed);
    assert_eq!(station.run(&f, Command::Get(o.body.id.clone()), T0 + 1_000).unwrap_err(), changed);
    let fresh = offer(&f, DESK, "tablet", T0 + 2_000);
    station.run(&f, create(&fresh), T0 + 2_000).unwrap();
    assert_eq!(station.run(&f, answer(&fresh, TABLET, Answer::Accept {}), fresh.body.expires).unwrap_err(),
        code(StatusCode::GONE, "manager_offer_expired"));
}

/// One open offer per device, and never beside an open request from that device.
#[test]
fn an_offer_and_a_request_for_the_same_device_never_both_stay_open() {
    let f = fixture();
    let mut station = Station::default();
    let first = offer(&f, DESK, "tablet", T0);
    station.run(&f, create(&first), T0).unwrap();
    assert_eq!(station.run(&f, create(&offer(&f, PHONE, "tablet", T0 + 1)), T0 + 1).unwrap_err(),
        code(StatusCode::CONFLICT, "manager_offer_changed"));
    // A request from the offered device is refused while the offer is open.
    let mut requests = BTreeMap::new();
    let mut presence = BTreeMap::new();
    let offered = open_targets(&station.records, &f.log, ORIGIN, T0 + 1);
    assert_eq!(offered, BTreeSet::from(["tablet".to_owned()]));
    let refused = manager_requests::apply(&mut requests, &mut presence, &offered, &f.log, ORIGIN,
        manager_requests::tests::create_command(&f, ("tablet", TABLET.1), T0 + 1), T0 + 1).unwrap_err();
    assert_eq!((refused.0, refused.1 .0["error"]["code"].clone()), code(StatusCode::CONFLICT, "manager_offer_open"));
    // Once the offer is declined, the device may ask instead, and then no offer can be made to it.
    station.run(&f, answer(&first, TABLET, Answer::Decline {}), T0 + 2).unwrap();
    let offered = open_targets(&station.records, &f.log, ORIGIN, T0 + 3);
    assert!(offered.is_empty());
    let _ = manager_requests::apply(&mut requests, &mut presence, &offered, &f.log, ORIGIN,
        manager_requests::tests::create_command(&f, ("tablet", TABLET.1), T0 + 3), T0 + 3).unwrap();
    station.requested = manager_requests::open_targets(&requests, &f.log, ORIGIN, T0 + 4);
    assert_eq!(station.run(&f, create(&offer(&f, DESK, "tablet", T0 + 4)), T0 + 4).unwrap_err(),
        code(StatusCode::CONFLICT, "manager_request_open"));
    // Another device can still get an offer.
    station.run(&f, create(&offer(&f, DESK, "laptop", T0 + 4)), T0 + 4).unwrap();
}

#[test]
fn station_keeps_at_most_thirty_two_offers_per_list() {
    let f = fixture();
    let mut station = Station::default();
    for i in 0..32u64 {
        let o = offer(&f, DESK, "tablet", T0 + i);
        station.run(&f, create(&o), T0 + i).unwrap();
        station.run(&f, answer(&o, DESK, Answer::Cancel {}), T0 + i).unwrap();
    }
    assert_eq!(station.run(&f, create(&offer(&f, DESK, "laptop", T0 + 40)), T0 + 40).unwrap_err(),
        code(StatusCode::TOO_MANY_REQUESTS, "manager_offer_limit"));
}

#[tokio::test]
async fn the_memory_store_serves_offers_and_hides_them_from_another_owner() {
    use crate::remote_api::recovery::{Operation, RecoveryStore};
    let f = fixture();
    let store = RecoveryStore::memory();
    f.publish_for(&store, "alice").await;
    let genesis = f.log.genesis_hash().to_hex();
    let o = offer(&f, DESK, "tablet", super::super::now().wall_ms);
    let run = |owner: &'static str, command: Command| {
        let (store, genesis) = (store.clone(), genesis.clone());
        async move { store.perform(&genesis, owner, Operation::ManagerOffer { origin: ORIGIN.into(), command }).await }
    };
    assert_eq!(run("alice", create(&o)).await.0, StatusCode::OK);
    assert_eq!(run("mallory", Command::Inbox).await.0, StatusCode::NOT_FOUND);
    let (status, Json(inbox)) = run("alice", Command::Inbox).await;
    assert_eq!((status, inbox["offers"].clone()), (StatusCode::OK, json!([o])));
    // The memory store applies the same exclusion as PostgreSQL.
    let request = manager_requests::tests::create_command(&f, ("tablet", TABLET.1), super::super::now().wall_ms);
    let (status, Json(body)) = store.perform(&genesis, "alice",
        Operation::ManagerRequest { origin: ORIGIN.into(), command: request }).await;
    assert_eq!((status, body["error"]["code"].clone()), code(StatusCode::CONFLICT, "manager_offer_open"));
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_offers_resolve_once_across_replicas_and_survive_restart() {
    use crate::remote_api::recovery::RecoveryStore;
    use crate::test_database::TestDatabase;
    use sqlx::PgPool;

    async fn at(pool: &PgPool, f: &Fixture, command: Command, now: u64) -> Result<Value, (StatusCode, Value)> {
        let mut tx = pool.begin().await.unwrap();
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(f.log.genesis_hash().to_hex())
            .execute(&mut *tx)
            .await
            .unwrap();
        let (status, Json(body)) = database(&mut tx, &f.log, ORIGIN, command, now).await.unwrap();
        tx.commit().await.unwrap();
        match status {
            StatusCode::OK => Ok(body),
            status => Err((status, body["error"]["code"].clone())),
        }
    }

    let database_ = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 2).await;
    let f = fixture();
    let store = RecoveryStore::postgres(database_.pool.clone());
    f.publish_for(&store, "alice").await;
    let (a, b) = (database_.pool.clone(), database_.reconnect(2).await);
    let o = offer(&f, DESK, "tablet", T0);
    at(&b, &f, create(&o), T0).await.unwrap();
    assert_eq!(at(&a, &f, Command::Inbox, T0 + 1).await.unwrap()["offers"], json!([o]));

    // The device accepts on one replica while a manager withdraws on the other: one answer wins.
    let (accepted, cancelled) = tokio::join!(
        at(&a, &f, answer(&o, TABLET, Answer::Accept {}), T0 + 1_000),
        at(&b, &f, answer(&o, PHONE, Answer::Cancel {}), T0 + 1_000),
    );
    let winner = match (accepted, cancelled) {
        (Ok(receipt), Err(lost)) | (Err(lost), Ok(receipt)) => {
            assert_eq!(lost, code(StatusCode::CONFLICT, "manager_offer_changed"));
            receipt
        }
        other => panic!("exactly one answer must win: {other:?}"),
    };
    drop((a, b));

    // After a restart either side reads the same winner, and a lost reply's retry gets it too.
    let restarted = database_.reconnect(1).await;
    assert_eq!(at(&restarted, &f, Command::Get(o.body.id.clone()), T0 + 2_000).await.unwrap(), winner);
    let retry = if winner["decision"]["body"]["signer"] == "tablet" {
        answer(&o, TABLET, Answer::Accept {})
    } else {
        answer(&o, PHONE, Answer::Cancel {})
    };
    assert_eq!(at(&restarted, &f, retry, T0 + 2_000).await.unwrap(), winner);

    // The exclusion holds across both tables.
    let other = offer(&f, DESK, "laptop", T0 + 3_000);
    at(&restarted, &f, create(&other), T0 + 3_000).await.unwrap();
    let mut tx = restarted.begin().await.unwrap();
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
        .bind(f.log.genesis_hash().to_hex()).execute(&mut *tx).await.unwrap();
    let request = manager_requests::tests::create_command(&f, ("laptop", LAPTOP.1), T0 + 3_000);
    let (status, Json(body)) = manager_requests::database(&mut tx, &f.log, ORIGIN, request, T0 + 3_000).await.unwrap();
    tx.commit().await.unwrap();
    assert_eq!((status, body["error"]["code"].clone()), code(StatusCode::CONFLICT, "manager_offer_open"));

    let reply = store.perform(&f.log.genesis_hash().to_hex(), "mallory",
        crate::remote_api::recovery::Operation::ManagerOffer { origin: ORIGIN.into(), command: Command::Inbox }).await;
    assert_eq!(reply.0, StatusCode::NOT_FOUND);
    // Rows go once their retention ends; collection uses the wall clock, far past T0.
    store.collect_expired().await.unwrap();
    let rows: i64 = sqlx::query_scalar("SELECT count(*) FROM station_manager_offers").fetch_one(&restarted).await.unwrap();
    assert_eq!(rows, 0);
    drop((store, restarted));
    database_.cleanup().await;
}

/// Shared with native-remote's and Android's offer tests: SHA-256 of each signing input.
#[test]
fn offer_and_answer_signing_inputs_match_the_shared_vector() {
    let offer = Offer {
        station: ORIGIN.into(),
        account: "account-test".into(),
        genesis: "ab".repeat(32),
        head: "cd".repeat(32),
        id: b64u(&[7; 32]),
        manager: "desk".into(),
        target: "tablet".into(),
        name: "Truck".into(),
        created: T0,
        expires: T0 + 300_000,
    };
    let decision = Decision { offer: "ef".repeat(32), signer: "tablet".into(), answer: Answer::Accept {} };
    let digest = |label: &[u8], body: Value| Hash32::of_enc(&[label, jcs(&body).unwrap().as_bytes()]).to_hex();
    assert_eq!(digest(OFFER, serde_json::to_value(&offer).unwrap()),
        "167ad1f9ef029fcd144a61434c38710dd7ad30f358d92d8be2477574c4e8ee1a");
    assert_eq!(digest(DECISION, serde_json::to_value(&decision).unwrap()),
        "5b2693e54e7ba687a288e2a7e2114609027a0150efb4978029aa55396c60fe88");
}
