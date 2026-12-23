use super::*;
use crate::remote_api::push_ingress::tests::Fixture;
use crate::remote_api::recovery::RecoveryStore;
use atem_client::{
    encoding::enc,
    membership::{sign_entry, Action, Entry, Head, HostNow, KBackupRecord, Member, MemberKind, Role, RolesChange},
    Hash32, KeyId, KeyProvider,
};
use p256::ecdsa::{signature::Signer, Signature, SigningKey};

/// The fixture's genesis manager.
const PHONE: (&str, [u8; 32]) = ("phone", [1; 32]);
const DESK: (&str, [u8; 32]) = ("desk", [11; 32]);
const ACCOUNT: &str = "account-test";
const K1: &str = "0123abcd";
const K2: &str = "89abcdef";
const K3: &str = "fedcba98";

fn append(f: &mut Fixture, action: Action) {
    let clock = HostNow { wall_ms: f.created, mono_ms: 0, boot_id: "test".into() };
    let entry = sign_entry(&f.keys, &KeyId::new("manager"), f.log.draft("phone", f.created, &action)).unwrap();
    let next = f.log.evaluate_objects(&[entry.object().clone()], &clock);
    assert_eq!(next.appended, 1, "{:?}", next.stop);
    f.log = next.next;
}

#[test]
fn a_put_takes_only_the_leave_obsolete_query() {
    assert_eq!(leave_obsolete(None).unwrap(), false);
    assert_eq!(leave_obsolete(Some("leave_obsolete=true")).unwrap(), true);
    for other in ["leave_obsolete=1", "leave_obsolete=false", "leave=true", "leave_obsolete=true&x=1", ""] {
        assert_eq!(leave_obsolete(Some(other)).unwrap_err().0, StatusCode::BAD_REQUEST, "{other}");
    }
}

fn back_up(f: &mut Fixture, version: u64, kids: &[&str]) {
    let recovery_key = f.keys.public_key(&KeyId::new("recovery")).unwrap();
    append(f, Action::KBackup(KBackupRecord {
        blob_version: version,
        kids: kids.iter().map(|kid| kid.to_string()).collect(),
        recovery_key,
        backup_hash: Hash32([version as u8; 32]),
    }));
}

fn set_roles<const N: usize>(f: &mut Fixture, device: &str, roles: [Role; N]) {
    append(f, Action::SetRoles { device_id: device.into(), change: RolesChange::Native(roles.into()) });
}

fn add_manager(f: &mut Fixture, device: &str, auth: KeyId, seed: u8) {
    let encryption = KeyId::new(format!("{device}-encryption"));
    f.keys.insert_x25519(encryption.clone(), &[seed; 32]);
    let member = Member {
        device_id: device.into(),
        auth_key: f.keys.public_key(&auth).unwrap(),
        kind: MemberKind::Native { enc_key: f.keys.public_key(&encryption).unwrap(), roles: [Role::View].into() },
    };
    append(f, Action::Add { member });
    set_roles(f, device, [Role::View, Role::Control, Role::Manage]);
}

/// "phone" and "desk" manage an account whose newest `k_backup` lists only `K1`.
fn fixture() -> Fixture {
    let mut f = Fixture::new(1_700_000_000_000);
    let auth = KeyId::new(DESK.0);
    f.keys.insert_p256(auth.clone(), &DESK.1).unwrap();
    add_manager(&mut f, DESK.0, auth, 12);
    back_up(&mut f, 1, &[K1]);
    f
}

fn statement(account: &str, signer: &str, mode: &str, kid: &str) -> Vec<u8> {
    enc(&[b"atem-account-state-v2", account.as_bytes(), signer.as_bytes(), mode.as_bytes(), kid.as_bytes()])
}

fn signed(bytes: &[u8], secret: [u8; 32]) -> SignedStatement {
    let sig: Signature = SigningKey::from_slice(&secret).unwrap().sign(bytes);
    let sig = sig.normalize_s().unwrap_or(sig);
    SignedStatement { statement: bytes.to_vec(), signature: sig.to_bytes().to_vec() }
}

fn state(signer: (&str, [u8; 32]), mode: &str, kid: &str) -> SignedStatement {
    signed(&statement(ACCOUNT, signer.0, mode, kid), signer.1)
}

fn put(store: &mut BTreeMap<String, Kept>, log: &Membership, signer: &str, s: &SignedStatement) -> Result<Reply, Reply> {
    apply(store, log, Command::put(signer, s.clone()))
}

fn get(store: &mut BTreeMap<String, Kept>, log: &Membership, signer: &str) -> Result<Reply, Reply> {
    apply(store, log, Command::Get(signer.into()))
}

fn record(enabling: Option<&SignedStatement>, on: Option<&SignedStatement>) -> Value {
    let mut record = Map::new();
    if let Some(s) = enabling {
        record.insert("enabling".into(), s.to_json());
    }
    if let Some(s) = on {
        record.insert("on".into(), s.to_json());
    }
    Value::Object(record)
}

fn body(reply: Result<Reply, Reply>) -> Value {
    let reply = reply.unwrap();
    assert_eq!(reply.0, StatusCode::OK);
    reply.1 .0
}

/// Status, code and detail of a refusal.
fn code(reply: Result<Reply, Reply>) -> (StatusCode, Value, Value) {
    let reply = reply.unwrap_err();
    (reply.0, reply.1 .0["error"]["code"].clone(), reply.1 .0["error"]["detail"].clone())
}

fn changed(detail: &str) -> (StatusCode, Value, Value) {
    (StatusCode::CONFLICT, json!("account_state_changed"), json!(detail))
}

fn bad(detail: &str) -> (StatusCode, Value, Value) {
    (StatusCode::BAD_REQUEST, json!("invalid_account_state"), json!(detail))
}

/// `keys/keys-v1.json`, the core's K rotation v2 vectors, byte for byte: the chain
/// replayed at each head the Station can hold (never a frozen one: it refuses a
/// sibling entry).
struct Vectors {
    v: Value,
    lists: BTreeMap<u64, Membership>,
}

impl Vectors {
    fn load() -> Self {
        let v: Value = serde_json::from_str(include_str!("fixtures/keys/keys-v1.json")).unwrap();
        let account = v["inputs"]["account_id"].as_str().unwrap();
        let hash = Hash32::from_hex(v["inputs"]["genesis_hash"].as_str().unwrap()).unwrap();
        let entries: Vec<Entry> = v["chain"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| Entry::parse_bytes(item["entry"].to_string().as_bytes()).unwrap())
            .collect();
        let clock = HostNow { wall_ms: v["inputs"]["judge_now"].as_u64().unwrap(), mono_ms: 1_000, boot_id: "boot-1".into() };
        let lists = (1..=entries.len())
            .map(|head| (head as u64, Membership::verify_chain(account, &hash, &entries[..head], &clock).unwrap().membership))
            .collect();
        Self { v, lists }
    }

    fn statement(&self, name: &str) -> (String, SignedStatement) {
        let s = self.v["statements"].as_array().unwrap().iter().find(|s| s["name"] == name).unwrap();
        (s["signer"].as_str().unwrap().into(), SignedStatement::from_json(&s["wire"]).unwrap())
    }
}

#[test]
fn the_store_judges_every_vector_state_at_every_head_as_the_core_does() {
    let rig = Vectors::load();
    let mut judged = 0;
    for judgement in rig.v["judgements"].as_array().unwrap().iter().filter(|j| j["kind"] == "state") {
        let Some(head) = judgement["head"].as_u64() else { continue };
        let (signer, wire) = rig.statement(judgement["item"].as_str().unwrap());
        let what = format!("{} at {head}", judgement["item"]);
        let reply = put(&mut BTreeMap::new(), &rig.lists[&head], &signer, &wire);
        match judgement["outcome"].as_str().unwrap() {
            "ok" => {
                let enabling = AccountStateV2::parse(&wire.statement).unwrap().mode == KeyMode::Enabling;
                let kept = record(enabling.then_some(&wire), (!enabling).then_some(&wire));
                assert_eq!(body(reply), kept, "{what}");
            }
            // Nothing is kept pending: the Station's head is the newest.
            _ => {
                let expected = refused(&KeyRefusal::new(KeyCode::of_str(judgement["code"].as_str().unwrap()).unwrap(), ""));
                let reply = reply.unwrap_err();
                assert_eq!((reply.0, &reply.1 .0), (expected.0, &expected.1 .0), "{what}");
            }
        }
        judged += 1;
    }
    assert_eq!(judged, 242);
}

#[test]
fn the_vector_chain_keeps_each_managers_newest_on_through_two_rotations() {
    let rig = Vectors::load();
    let list = |head: u64| &rig.lists[&head];
    let named = |name: &str| rig.statement(name).1;
    let mut store = BTreeMap::new();
    // At 8 (KID1 only) dev-mac's enabling, then its on, and dev-phone's enabling.
    assert_eq!(body(put(&mut store, list(8), "dev-mac", &named("S1"))), record(Some(&named("S1")), None));
    assert_eq!(body(put(&mut store, list(8), "dev-mac", &named("S2"))), record(None, Some(&named("S2"))));
    assert_eq!(body(put(&mut store, list(8), "dev-phone", &named("S3"))), record(Some(&named("S3")), None));
    // Demoted at 9.
    assert_eq!(code(get(&mut store, list(9), "dev-phone")).0, StatusCode::NOT_FOUND);
    // At 11 KID2 is first: KID1's on stays readable, a state for KID1 is refused.
    assert_eq!(body(get(&mut store, list(11), "dev-mac")), record(None, Some(&named("S2"))));
    assert_eq!(code(put(&mut store, list(11), "dev-mac", &named("S2"))), changed("not_current_kid"));
    assert_eq!(body(put(&mut store, list(11), "dev-mac", &named("S4"))), record(Some(&named("S4")), Some(&named("S2"))));
    assert_eq!(body(put(&mut store, list(11), "dev-laptop", &named("S6"))), record(Some(&named("S6")), None));
    assert_eq!(body(put(&mut store, list(11), "dev-mac", &named("S5"))), record(None, Some(&named("S5"))));
    // dev-laptop is removed at 12.
    assert_eq!(code(get(&mut store, list(12), "dev-laptop")).0, StatusCode::NOT_FOUND);
    // At 17 KID3 is first.
    assert_eq!(body(get(&mut store, list(17), "dev-mac")), record(None, Some(&named("S5"))));
    assert_eq!(body(put(&mut store, list(17), "dev-mac", &named("S21"))), record(Some(&named("S21")), Some(&named("S5"))));
    assert_eq!(body(put(&mut store, list(17), "dev-mac", &named("S22"))), record(None, Some(&named("S22"))));
    prune_all(&mut store, list(17));
    assert_eq!(store.keys().collect::<Vec<_>>(), ["dev-mac"]);
}

#[test]
fn each_manager_keeps_its_enabling_and_its_on_and_an_identical_retry_is_ok() {
    let f = fixture();
    let mut store = BTreeMap::new();
    let enabling = state(DESK, "enabling", K1);
    assert_eq!(body(put(&mut store, &f.log, "desk", &enabling)), record(Some(&enabling), None));
    assert_eq!(body(put(&mut store, &f.log, "desk", &enabling)), record(Some(&enabling), None));
    let on = state(DESK, "on", K1);
    assert_eq!(body(put(&mut store, &f.log, "desk", &on)), record(None, Some(&on)));
    assert_eq!(body(put(&mut store, &f.log, "desk", &on)), record(None, Some(&on)));
    // `on` supersedes `enabling` for one kid.
    assert_eq!(code(put(&mut store, &f.log, "desk", &enabling)).1, json!("account_state_superseded"));
    let phone = state(PHONE, "enabling", K1);
    assert_eq!(body(put(&mut store, &f.log, "phone", &phone)), record(Some(&phone), None));
    assert_eq!(body(get(&mut store, &f.log, "desk")), record(None, Some(&on)));
    let missing = code(get(&mut store, &f.log, "laptop"));
    assert_eq!((missing.0, missing.1), (StatusCode::NOT_FOUND, json!("account_state_not_found")));
}

#[test]
fn a_rotation_keeps_the_old_on_readable_and_refuses_states_for_the_old_kid() {
    let mut f = fixture();
    let mut store = BTreeMap::new();
    let on1 = state(DESK, "on", K1);
    put(&mut store, &f.log, "desk", &on1).unwrap();
    put(&mut store, &f.log, "phone", &state(PHONE, "enabling", K1)).unwrap();
    back_up(&mut f, 2, &[K2, K1]);
    assert_eq!(body(get(&mut store, &f.log, "desk")), record(None, Some(&on1)));
    // Only an on outlives its kid's turn as kids[0].
    assert_eq!(code(get(&mut store, &f.log, "phone")).0, StatusCode::NOT_FOUND);
    for old in [&on1, &state(DESK, "enabling", K1)] {
        assert_eq!(code(put(&mut store, &f.log, "desk", old)), changed("not_current_kid"));
    }
    let enabling2 = state(DESK, "enabling", K2);
    assert_eq!(body(put(&mut store, &f.log, "desk", &enabling2)), record(Some(&enabling2), Some(&on1)));
    let on2 = state(DESK, "on", K2);
    assert_eq!(body(put(&mut store, &f.log, "desk", &on2)), record(None, Some(&on2)));
    back_up(&mut f, 3, &[K3, K2]);
    assert_eq!(body(get(&mut store, &f.log, "desk")), record(None, Some(&on2)));
    // A k_backup that no longer lists the kid ends its on.
    back_up(&mut f, 4, &[K3]);
    assert_eq!(code(get(&mut store, &f.log, "desk")).0, StatusCode::NOT_FOUND);
    assert!(store.is_empty());
}

#[test]
fn only_a_current_p256_manager_signing_for_this_account_and_the_current_kid_is_kept() {
    let mut f = fixture();
    f.keys.insert_ed25519(KeyId::new("tablet"), &[21; 32]);
    add_manager(&mut f, "tablet", KeyId::new("tablet"), 22);
    let mut store = BTreeMap::new();
    let mut refuse = |signer: &str, s: SignedStatement| code(put(&mut store, &f.log, signer, &s));
    // A relay that could say off or disabling would get plain text.
    for mode in ["off", "disabling", "ON"] {
        assert_eq!(refuse("desk", state(DESK, mode, K1)), bad("malformed"), "{mode}");
    }
    let v1 = enc(&[b"atem-account-state-v1", ACCOUNT.as_bytes(), &1u64.to_be_bytes(), b"on", K1.as_bytes(), &4u64.to_be_bytes()]);
    assert_eq!(refuse("desk", signed(&v1, DESK.1)), bad("malformed"));
    let mut extra = statement(ACCOUNT, "desk", "on", K1);
    extra.extend(enc(&[b"more"]));
    assert_eq!(refuse("desk", signed(&extra, DESK.1)), bad("malformed"));
    // The path names the signer the statement names.
    assert_eq!(refuse("phone", state(DESK, "on", K1)), bad("mismatch"));
    assert_eq!(refuse("desk", signed(&statement(ACCOUNT, "desk", "on", K1), PHONE.1)), bad("bad_signature"));
    let mut high = state(DESK, "on", K1);
    let (r, s) = Signature::from_slice(&high.signature).unwrap().split_scalars();
    high.signature = Signature::from_scalars(r, -s).unwrap().to_bytes().to_vec();
    assert_eq!(refuse("desk", high), bad("bad_signature"));
    assert_eq!(refuse("desk", signed(&statement("other-account", "desk", "on", K1), DESK.1)), bad("mismatch"));
    assert_eq!(refuse("desk", state(DESK, "on", K2)), changed("kid_not_listed"));
    assert_eq!(refuse("laptop", state(("laptop", [13; 32]), "on", K1)), changed("signer_unknown"));
    assert_eq!(refuse("tablet", SignedStatement { statement: statement(ACCOUNT, "tablet", "on", K1), signature: vec![0; 64] }),
        changed("signer_not_p256"));
    assert_eq!(refuse("host-a", state(("host-a", [3; 32]), "on", K1)), changed("signer_not_manager"));
    assert!(store.is_empty());
    set_roles(&mut f, "desk", [Role::View, Role::Control]);
    assert_eq!(code(put(&mut store, &f.log, "desk", &state(DESK, "on", K1))), changed("signer_not_manager"));
    append(&mut f, Action::Remove { device_id: "desk".into() });
    assert_eq!(code(put(&mut store, &f.log, "desk", &state(DESK, "on", K1))), changed("signer_not_manager"));
    assert_eq!(body(put(&mut store, &f.log, "phone", &state(PHONE, "on", K1))), record(None, Some(&state(PHONE, "on", K1))));
}

#[test]
fn a_list_without_a_k_backup_keeps_no_state() {
    let mut f = Fixture::new(1_700_000_000_000);
    let mut store = BTreeMap::new();
    assert_eq!(code(put(&mut store, &f.log, "phone", &state(PHONE, "on", K1))), changed("kid_not_listed"));
    back_up(&mut f, 1, &[K1]);
    assert_eq!(put(&mut store, &f.log, "phone", &state(PHONE, "on", K1)).unwrap().0, StatusCode::OK);
}

#[test]
fn a_demoted_or_removed_signer_loses_its_copies() {
    let mut f = fixture();
    let mut store = BTreeMap::new();
    put(&mut store, &f.log, "desk", &state(DESK, "on", K1)).unwrap();
    put(&mut store, &f.log, "phone", &state(PHONE, "on", K1)).unwrap();
    set_roles(&mut f, "desk", [Role::View]);
    let gone = StatusCode::NOT_FOUND;
    assert_eq!(code(get(&mut store, &f.log, "desk")).0, gone);
    // Promoted again, it needs a new copy: the old one was dropped.
    set_roles(&mut f, "desk", [Role::View, Role::Control, Role::Manage]);
    assert_eq!(code(get(&mut store, &f.log, "desk")).0, gone);
    put(&mut store, &f.log, "desk", &state(DESK, "enabling", K1)).unwrap();
    append(&mut f, Action::Remove { device_id: "desk".into() });
    prune_all(&mut store, &f.log);
    assert_eq!(store.keys().collect::<Vec<_>>(), ["phone"]);
}

#[tokio::test]
async fn a_body_is_read_strictly_up_to_its_limit() {
    let s = state(DESK, "on", K1);
    let text = serde_json::to_vec(&s.to_json()).unwrap();
    assert_eq!(read_state(Body::from(text.clone())).await.unwrap(), s);
    let mut padded = text.clone();
    padded.resize(MAX_BODY + 1, b' ');
    let refused = read_state(Body::from(padded)).await.unwrap_err();
    assert_eq!((refused.0, &refused.1 .0["error"]["code"]), (StatusCode::PAYLOAD_TOO_LARGE, &json!("account_state_too_large")));
    let mut extra = s.to_json();
    extra["signer"] = json!("desk");
    assert_eq!(read_state(Body::from(serde_json::to_vec(&extra).unwrap())).await.unwrap_err().0, StatusCode::BAD_REQUEST);
    let duplicated = format!(r#"{{"statement":"AA==","statement":"AA==","signature":"{}"}}"#, s.to_json()["signature"].as_str().unwrap());
    assert_eq!(read_state(Body::from(duplicated)).await.unwrap_err().0, StatusCode::BAD_REQUEST);
    // v1's unpadded base64url is not standard base64.
    let url = json!({"statement": atem_client::encoding::b64u(&s.statement), "signature": atem_client::encoding::b64u(&s.signature)});
    assert_eq!(read_state(Body::from(url.to_string())).await.unwrap_err().0, StatusCode::BAD_REQUEST);
}

/// Owner-scoped like every recovery record: another account sees nothing.
#[tokio::test]
async fn the_memory_store_serves_only_the_lists_owner_and_drops_a_removed_signers_copy() {
    let mut f = fixture();
    let store = RecoveryStore::memory();
    f.publish_for(&store, "alice").await;
    let genesis = f.log.genesis_hash().to_hex();
    let copy = state(DESK, "on", K1);
    let put = |s: &SignedStatement| Operation::ManagerState(Command::put("desk", s.clone()));
    let get = || Operation::ManagerState(Command::Get("desk".into()));
    assert_eq!(store.perform(&genesis, "mallory", put(&copy)).await.0, StatusCode::NOT_FOUND);
    assert_eq!(store.perform(&genesis, "alice", put(&copy)).await.0, StatusCode::OK);
    assert_eq!(store.perform(&genesis, "mallory", get()).await.0, StatusCode::NOT_FOUND);
    assert_eq!(store.perform(&genesis, "alice", get()).await.1 .0, record(None, Some(&copy)));
    let published = f.log.head().seq;
    append(&mut f, Action::Remove { device_id: "desk".into() });
    let entry = f.log.entry(published + 1).unwrap().clone();
    let expected = Head { seq: published, hash: entry.prev_hash };
    assert_eq!(store.perform(&genesis, "alice", Operation::Append { entry, expected }).await.0, StatusCode::OK);
    assert_eq!(store.perform(&genesis, "alice", get()).await.0, StatusCode::NOT_FOUND);
}

mod postgres {
    use super::*;
    use crate::account_store::{AccountStore, PgAccountStore};
    use crate::test_database::TestDatabase;

    const ENV: &str = "RECOVERY_TEST_DATABASE_URL";

    fn envelope(kid: &str) -> String {
        use base64::Engine;
        format!("e1.{kid}.{}", base64::engine::general_purpose::STANDARD.encode([0_u8; 40]))
    }

    fn hash(kid: &str) -> String {
        format!("h1.{kid}.{}", "a".repeat(64))
    }

    async fn memory(pool: &sqlx::PgPool, id: &str, content: &str, content_hash: &str) {
        sqlx::query(
            "INSERT INTO memories (id, account_id, scope, content, content_hash, source_agent, source_machine, created_at)
             VALUES ($1, $2, 'account', $3, $4, 'agent', 'machine', 1)
             ON CONFLICT (id) DO UPDATE SET content = EXCLUDED.content, content_hash = EXCLUDED.content_hash",
        )
        .bind(id)
        .bind(ACCOUNT)
        .bind(content)
        .bind(content_hash)
        .execute(pool)
        .await
        .unwrap();
    }

    async fn replica(pool: &sqlx::PgPool) -> Option<(String, String)> {
        sqlx::query_as("SELECT mode, kid FROM data_account_encryption WHERE data_account = $1")
            .bind(ACCOUNT)
            .fetch_optional(pool)
            .await
            .unwrap()
    }

    async fn rows(pool: &sqlx::PgPool) -> Vec<(String, String)> {
        sqlx::query_as("SELECT signer, mode FROM station_manager_account_states ORDER BY signer, mode")
            .fetch_all(pool)
            .await
            .unwrap()
    }

    /// A PUT as the route sends it, with what it would announce.
    async fn put(store: &RecoveryStore, f: &Fixture, signer: &str, s: &SignedStatement) -> (Reply, Option<ReplicaChange>) {
        put_leaving(store, f, signer, s, false).await
    }

    async fn put_leaving(
        store: &RecoveryStore,
        f: &Fixture,
        signer: &str,
        s: &SignedStatement,
        leave_obsolete: bool,
    ) -> (Reply, Option<ReplicaChange>) {
        let notice = Notice::default();
        let command = Command::Put { signer: signer.into(), state: s.clone(), notice: notice.clone(), leave_obsolete };
        let reply = store.perform(&f.log.genesis_hash().to_hex(), "alice", Operation::ManagerState(command)).await;
        let change = notice.lock().unwrap().take();
        (reply, change)
    }

    async fn get(store: &RecoveryStore, f: &Fixture, signer: &str) -> Reply {
        store.perform(&f.log.genesis_hash().to_hex(), "alice", Operation::ManagerState(Command::Get(signer.into()))).await
    }

    async fn publish_next(store: &RecoveryStore, f: &mut Fixture, change: impl FnOnce(&mut Fixture)) {
        let before = f.log.head();
        change(f);
        let entry = f.log.entry(f.log.head().seq).unwrap().clone();
        let expected = Head { seq: before.seq, hash: before.hash };
        let reply = store.perform(&f.log.genesis_hash().to_hex(), "alice", Operation::Append { entry, expected }).await;
        assert_eq!(reply.0, StatusCode::OK);
    }

    fn refusal(reply: &Reply) -> (StatusCode, &Value) {
        (reply.0, &reply.1 .0["error"]["code"])
    }

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_a_stored_state_moves_the_lists_replica_in_its_transaction() {
        let database = TestDatabase::migrated(ENV, 2).await;
        let pool = database.pool.clone();
        let mut f = fixture();
        let store = RecoveryStore::postgres(pool.clone());
        f.publish_for(&store, "alice").await;
        PgAccountStore::new(pool.clone()).register(ACCOUNT, "alice", "Mac", 1).await.unwrap();
        // Plain rows from before encryption stay, unread, and never block.
        memory(&pool, "m-plain", "plain memory", "plain hash").await;

        // A first key has nothing to migrate: off goes straight to on.
        let on1 = state(DESK, "on", K1);
        let (reply, change) = put(&store, &f, "desk", &on1).await;
        assert_eq!(reply.1 .0, record(None, Some(&on1)));
        assert_eq!(change, Some(ReplicaChange { data_account: ACCOUNT.into(), mode: "on".into(), kid: K1.into(), astations: vec![ACCOUNT.into()] }));
        assert_eq!(replica(&pool).await, Some(("on".into(), K1.into())));
        let (reply, change) = put(&store, &f, "desk", &on1).await;
        assert_eq!((reply.0, reply.1 .0, change), (StatusCode::OK, record(None, Some(&on1)), None), "an identical retry");
        // Another manager's enabling can't take the account back from on.
        let (reply, _) = put(&store, &f, "phone", &state(PHONE, "enabling", K1)).await;
        assert_eq!(refusal(&reply), (StatusCode::CONFLICT, &json!("account_state_superseded")));
        let (reply, change) = put(&store, &f, "phone", &state(PHONE, "on", K1)).await;
        assert_eq!((reply.0, change), (StatusCode::OK, None));

        publish_next(&store, &mut f, |f| back_up(f, 2, &[K2, K1])).await;
        let (reply, _) = put(&store, &f, "desk", &state(DESK, "on", K2)).await;
        assert_eq!(refusal(&reply), (StatusCode::CONFLICT, &json!("migration_not_started")));
        let enabling2 = state(DESK, "enabling", K2);
        let (reply, change) = put(&store, &f, "desk", &enabling2).await;
        assert_eq!(reply.1 .0, record(Some(&enabling2), Some(&on1)));
        assert_eq!(change.map(|c| (c.mode, c.kid)), Some(("enabling".into(), K2.into())));

        // A field still sealed under K1 holds the on: it isn't stored.
        memory(&pool, "m-sealed", &envelope(K1), &hash(K1)).await;
        let on2 = state(DESK, "on", K2);
        let (reply, change) = put(&store, &f, "desk", &on2).await;
        assert_eq!((reply.0, &reply.1 .0["error"]), (StatusCode::CONFLICT, &json!({"code": "migration_incomplete", "obsolete_fields": 2})));
        assert_eq!(change, None);
        assert_eq!(get(&store, &f, "desk").await.1 .0, record(Some(&enabling2), Some(&on1)));
        assert_eq!(replica(&pool).await, Some(("enabling".into(), K2.into())));
        memory(&pool, "m-sealed", &envelope(K2), &hash(K2)).await;
        let (reply, change) = put(&store, &f, "desk", &on2).await;
        assert_eq!(reply.1 .0, record(None, Some(&on2)));
        assert_eq!(change.map(|c| (c.mode, c.kid)), Some(("on".into(), K2.into())));
        assert_eq!(replica(&pool).await, Some(("on".into(), K2.into())));
        let counted = PgAccountStore::new(pool.clone()).encryption_state(ACCOUNT).await.unwrap();
        assert_eq!((counted.plaintext_fields, counted.ciphertext_fields, counted.obsolete_fields), (2, 2, 0));

        // The phone's K1 on stays readable while K1 is listed. List updates delete
        // what they end in their own transaction.
        let pair = |signer: &str| (signer.to_string(), "on".to_string());
        assert_eq!(rows(&pool).await, [pair("desk"), pair("phone")]);
        publish_next(&store, &mut f, |f| set_roles(f, "desk", [Role::View])).await;
        assert_eq!(rows(&pool).await, [pair("phone")]);
        publish_next(&store, &mut f, |f| back_up(f, 3, &[K3])).await;
        assert!(rows(&pool).await.is_empty(), "a k_backup that drops K1 deletes its on");
        database.cleanup().await;
    }

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_an_on_the_owner_confirmed_leaves_fields_no_host_migrated() {
        let database = TestDatabase::migrated(ENV, 2).await;
        let pool = database.pool.clone();
        let mut f = fixture();
        let store = RecoveryStore::postgres(pool.clone());
        f.publish_for(&store, "alice").await;
        PgAccountStore::new(pool.clone()).register(ACCOUNT, "alice", "Mac", 1).await.unwrap();
        let on1 = state(DESK, "on", K1);
        assert_eq!(put(&store, &f, "desk", &on1).await.0 .0, StatusCode::OK);
        publish_next(&store, &mut f, |f| back_up(f, 2, &[K2, K1])).await;
        assert_eq!(put(&store, &f, "desk", &state(DESK, "enabling", K2)).await.0 .0, StatusCode::OK);
        // A project no host can name: its field stays under K1.
        memory(&pool, "m-unnamed", &envelope(K1), &hash(K1)).await;

        let on2 = state(DESK, "on", K2);
        let (reply, change) = put(&store, &f, "desk", &on2).await;
        assert_eq!(refusal(&reply), (StatusCode::CONFLICT, &json!("migration_incomplete")), "unconfirmed, it still waits");
        assert_eq!(change, None);
        let (reply, change) = put_leaving(&store, &f, "desk", &on2, true).await;
        assert_eq!(reply.1 .0, record(None, Some(&on2)));
        assert_eq!(change.map(|c| (c.mode, c.kid)), Some(("on".into(), K2.into())));
        assert_eq!(replica(&pool).await, Some(("on".into(), K2.into())));
        let counted = PgAccountStore::new(pool.clone()).encryption_state(ACCOUNT).await.unwrap();
        assert_eq!(counted.obsolete_fields, 2, "the fields left behind stay, under the retired K1");
        // Another manager's on for the same kid needs no confirmation: the account is already on.
        let (reply, change) = put(&store, &f, "phone", &state(PHONE, "on", K2)).await;
        assert_eq!((reply.0, change), (StatusCode::OK, None));

        // The next k_backup no longer lists K1, so its fields hold nothing; a
        // field under the still-listed K2 does.
        publish_next(&store, &mut f, |f| back_up(f, 3, &[K3, K2])).await;
        assert_eq!(put(&store, &f, "desk", &state(DESK, "enabling", K3)).await.0 .0, StatusCode::OK);
        memory(&pool, "m-named", &envelope(K2), &hash(K2)).await;
        let on3 = state(DESK, "on", K3);
        let (reply, change) = put(&store, &f, "desk", &on3).await;
        assert_eq!((reply.0, &reply.1 .0["error"]), (StatusCode::CONFLICT, &json!({"code": "migration_incomplete", "obsolete_fields": 2})));
        assert_eq!(change, None);
        memory(&pool, "m-named", &envelope(K3), &hash(K3)).await;
        let (reply, change) = put(&store, &f, "desk", &on3).await;
        assert_eq!(reply.0, StatusCode::OK);
        assert_eq!(change.map(|c| (c.mode, c.kid)), Some(("on".into(), K3.into())));
        let counted = PgAccountStore::new(pool.clone()).encryption_state(ACCOUNT).await.unwrap();
        assert_eq!(counted.obsolete_fields, 2, "K1's fields stay counted");
        drop(store);
        database.cleanup().await;
    }

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_states_serialize_across_replicas_and_survive_restart() {
        let database = TestDatabase::migrated(ENV, 2).await;
        let mut f = fixture();
        let store = RecoveryStore::postgres(database.pool.clone());
        f.publish_for(&store, "alice").await;
        let genesis = f.log.genesis_hash().to_hex();
        let copy = state(DESK, "enabling", K1);
        let op = |s: &SignedStatement| Operation::ManagerState(Command::put("desk", s.clone()));
        let other = RecoveryStore::postgres(database.reconnect(2).await);
        let (first, second) = tokio::join!(store.perform(&genesis, "alice", op(&copy)), other.perform(&genesis, "alice", op(&copy)));
        assert_eq!((first.0, second.0), (StatusCode::OK, StatusCode::OK));
        assert_eq!(other.perform(&genesis, "mallory", Operation::ManagerState(Command::Get("desk".into()))).await.0, StatusCode::NOT_FOUND);
        drop((store, other));
        let restarted = RecoveryStore::postgres(database.reconnect(1).await);
        assert_eq!(get(&restarted, &f, "desk").await.1 .0, record(Some(&copy), None));
        let on = state(DESK, "on", K1);
        assert_eq!(put(&restarted, &f, "desk", &on).await.0 .1 .0, record(None, Some(&on)));
        assert_eq!(rows(&database.pool).await, [("desk".into(), "on".into())]);
        publish_next(&restarted, &mut f, |f| set_roles(f, "desk", [Role::View])).await;
        assert!(rows(&database.pool).await.is_empty(), "a demotion deletes the copy in its own transaction");
        drop(restarted);
        database.cleanup().await;
    }

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_migration_0064_drops_v1_states_and_disabling_replicas() {
        let database = TestDatabase::new(ENV, 1).await;
        let migrations = sqlx::migrate!("./migrations");
        for migration in migrations.iter().filter(|m| m.version < 64) {
            sqlx::raw_sql(&migration.sql).execute(&database.pool).await.unwrap();
        }
        sqlx::query("INSERT INTO remote_recovery_roots (genesis_hash, account_subject, state) VALUES ($1, 'alice', '{}')")
            .bind("a".repeat(64))
            .execute(&database.pool)
            .await
            .unwrap();
        sqlx::query("INSERT INTO station_manager_account_states VALUES ($1, 'desk', '{}')")
            .bind("a".repeat(64))
            .execute(&database.pool)
            .await
            .unwrap();
        sqlx::query("INSERT INTO data_account_encryption (data_account, mode, kid, updated_at)
                     VALUES ('a', 'disabling', $1, 1), ('b', 'on', $1, 1)")
            .bind(K1)
            .execute(&database.pool)
            .await
            .unwrap();
        let v2 = migrations.iter().find(|m| m.version == 64).unwrap();
        sqlx::raw_sql(&v2.sql).execute(&database.pool).await.unwrap();
        assert!(rows(&database.pool).await.is_empty());
        let replicas: Vec<(String, String)> = sqlx::query_as("SELECT data_account, mode FROM data_account_encryption")
            .fetch_all(&database.pool)
            .await
            .unwrap();
        assert_eq!(replicas, [("b".into(), "on".into())]);
        let disabling = sqlx::query("INSERT INTO data_account_encryption (data_account, mode, kid, updated_at) VALUES ('c', 'disabling', $1, 1)")
            .bind(K1)
            .execute(&database.pool)
            .await;
        assert!(disabling.is_err());
        database.cleanup().await;
    }
}
