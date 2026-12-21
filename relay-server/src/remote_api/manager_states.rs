//! Each native manager's latest signed `atem-account-state-v1`. A manager
//! restored from the Recovery Kit holds the account keys but no mode: it reads
//! a current manager's copy here, and verifies it again under Atem's interim
//! rule (Atem #120) before using it. Station keeps only what a current manager
//! signed for the newest `k_backup`'s first kid in `enabling` or `on`, the
//! highest epoch per signer. Its own encryption status is never a source.
use super::manager_handoffs::native_manager;
use super::{error, subject, Operation, Reply, MAX_INTEGER};
use crate::AppState;
use atem_client::{
    canonical::StrictValue,
    encoding::{b64u_decode, b64u_decode_array, dec},
    membership::Membership,
};
use axum::{
    body::{to_bytes, Body},
    extract::{Path, State},
    http::{HeaderMap, StatusCode},
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::BTreeMap;

const LABEL: &[u8] = b"atem-account-state-v1";
/// Six short fields; a phone reads at most 8 KiB.
const MAX_STATEMENT: usize = 4096;
const MAX_BODY: usize = 8 * 1024;

/// Both fields are unpadded base64url: the statement's exact bytes and a low-S P-256 `r ‖ s`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct SignedState {
    statement: String,
    signature: String,
}

pub(super) enum Command {
    Get(String),
    Put(String, SignedState),
}

fn invalid() -> Reply {
    error(StatusCode::BAD_REQUEST, "invalid_account_state")
}

fn not_found() -> Reply {
    error(StatusCode::NOT_FOUND, "account_state_not_found")
}

fn changed() -> Reply {
    error(StatusCode::CONFLICT, "account_state_changed")
}

/// The statement's epoch when its fields are an `enabling` or `on` state for `account`, and its kid.
fn fields(statement: &[u8], account: &str) -> Option<(u64, String)> {
    if statement.is_empty() || statement.len() > MAX_STATEMENT {
        return None;
    }
    let fields = dec(statement).ok()?;
    let [label, named, generation, mode, kid, epoch] = fields.as_slice() else { return None };
    let number = |field: &[u8]| <[u8; 8]>::try_from(field).ok().map(u64::from_be_bytes);
    if *label != LABEL || *named != account.as_bytes() || number(generation) != Some(1) || !matches!(*mode, b"enabling" | b"on") {
        return None;
    }
    let epoch = number(epoch).filter(|epoch| *epoch <= MAX_INTEGER)?;
    Some((epoch, String::from_utf8(kid.to_vec()).ok()?))
}

/// `state`'s epoch when `signer` may vouch for it at `log`'s head: a current native manager
/// whose `auth_key` signed it, for the newest `k_backup`'s first kid.
fn check(state: &SignedState, signer: &str, log: &Membership) -> Result<u64, Reply> {
    let statement = b64u_decode(&state.statement).map_err(|_| invalid())?;
    let sig = b64u_decode_array::<64>(&state.signature).map_err(|_| invalid())?;
    let (epoch, kid) = fields(&statement, log.account_id()).ok_or_else(invalid)?;
    if log.k_backup().and_then(|backup| backup.kids.first()) != Some(&kid) || !native_manager(log, signer) {
        return Err(changed());
    }
    let key = log.current_manager_key(signer).ok_or_else(changed)?;
    key.verify_raw(&statement, &sig).map_err(|_| invalid())?;
    Ok(epoch)
}

/// Keeps the in-memory store small; `check` alone decides what is served.
pub(super) fn prune(states: &mut BTreeMap<String, SignedState>, log: &Membership) {
    states.retain(|signer, state| check(state, signer, log).is_ok());
}

pub(super) fn apply(
    states: &mut BTreeMap<String, SignedState>,
    log: &Membership,
    command: Command,
) -> Result<Reply, Reply> {
    prune(states, log);
    match command {
        Command::Get(signer) => states.get(&signer).map(|s| (StatusCode::OK, Json(json!(s)))).ok_or_else(not_found),
        Command::Put(signer, state) => {
            let epoch = check(&state, &signer, log)?;
            if let Some(old) = states.get(&signer) {
                // A lost reply retries the same bytes. Never let a lower or equal epoch replace what is kept.
                if *old == state {
                    return Ok((StatusCode::OK, Json(json!(old))));
                }
                if check(old, &signer, log).is_ok_and(|kept| kept >= epoch) {
                    return Err(error(StatusCode::CONFLICT, "account_state_superseded"));
                }
            }
            states.insert(signer.clone(), state);
            Ok((StatusCode::OK, Json(json!(states[&signer]))))
        }
    }
}

/// The caller holds the same PostgreSQL lock used to append membership entries.
pub(super) async fn database(
    connection: &mut sqlx::PgConnection,
    log: &Membership,
    command: Command,
) -> Result<Reply, sqlx::Error> {
    let genesis = log.genesis_hash().to_hex();
    let signer = match &command {
        Command::Get(s) | Command::Put(s, _) => s.clone(),
    };
    let row: Option<(sqlx::types::Json<SignedState>,)> = sqlx::query_as(
        "SELECT record FROM station_manager_account_states WHERE genesis_hash=$1 AND signer=$2",
    )
    .bind(&genesis)
    .bind(&signer)
    .fetch_optional(&mut *connection)
    .await?;
    let mut states = BTreeMap::new();
    if let Some((record,)) = row {
        states.insert(signer.clone(), record.0);
    }
    let had = states.contains_key(&signer);
    let writes = matches!(command, Command::Put(..));
    let reply = match apply(&mut states, log, command) {
        Ok(reply) => reply,
        // A refusal never touches the map, so it can only have pruned a stale row.
        Err(error) => {
            if had && !states.contains_key(&signer) {
                delete(connection, &genesis, &[signer]).await?;
            }
            return Ok(error);
        }
    };
    match states.get(&signer) {
        Some(state) if writes => {
            sqlx::query(
                "INSERT INTO station_manager_account_states (genesis_hash, signer, record) VALUES ($1,$2,$3)
                 ON CONFLICT (genesis_hash, signer) DO UPDATE SET record=EXCLUDED.record
                 WHERE station_manager_account_states.record IS DISTINCT FROM EXCLUDED.record",
            )
            .bind(&genesis)
            .bind(&signer)
            .bind(sqlx::types::Json(state))
            .execute(&mut *connection)
            .await?;
        }
        None if had => delete(connection, &genesis, &[signer]).await?,
        _ => {}
    }
    Ok(reply)
}

/// Runs in a list update's transaction. When the update ends a native manager's role or a newer
/// `k_backup` replaces the first kid, every copy `log` no longer serves is deleted at once.
/// `apply` prunes the rest.
pub(super) async fn sync(
    connection: &mut sqlx::PgConnection,
    before: &Membership,
    log: &Membership,
) -> Result<(), sqlx::Error> {
    let kid = |log: &Membership| log.k_backup().and_then(|backup| backup.kids.first().cloned());
    let demoted = before.members().into_iter().any(|id| native_manager(before, id) && !native_manager(log, id));
    // Without a `k_backup` before, nothing was kept.
    let rotated = kid(before).is_some_and(|first| Some(first) != kid(log));
    if !demoted && !rotated {
        return Ok(());
    }
    let genesis = log.genesis_hash().to_hex();
    let rows: Vec<(String, serde_json::Value)> =
        sqlx::query_as("SELECT signer, record FROM station_manager_account_states WHERE genesis_hash=$1")
            .bind(&genesis)
            .fetch_all(&mut *connection)
            .await?;
    let stale: Vec<String> = rows
        .into_iter()
        .filter_map(|(signer, record)| {
            (!serde_json::from_value::<SignedState>(record).is_ok_and(|s| check(&s, &signer, log).is_ok())).then_some(signer)
        })
        .collect();
    if !stale.is_empty() {
        delete(connection, &genesis, &stale).await?;
    }
    Ok(())
}

async fn delete(connection: &mut sqlx::PgConnection, genesis: &str, signers: &[String]) -> Result<(), sqlx::Error> {
    sqlx::query("DELETE FROM station_manager_account_states WHERE genesis_hash=$1 AND signer = ANY($2)")
        .bind(genesis)
        .bind(signers)
        .execute(&mut *connection)
        .await
        .map(|_| ())
}

fn valid_signer(signer: &str) -> bool {
    !signer.is_empty() && signer.len() <= 128 && signer.bytes().all(|b| b.is_ascii_graphic())
}

async fn perform(state: &AppState, genesis: &str, headers: &HeaderMap, command: Result<Command, Reply>) -> Reply {
    let owner = match subject(state, headers).await {
        Ok(owner) => owner,
        Err(e) => return e,
    };
    match command {
        Ok(command) => state.recovery.perform(genesis, &owner, Operation::ManagerState(command)).await,
        Err(e) => e,
    }
}

pub(crate) async fn get(
    State(state): State<AppState>,
    Path((genesis, signer)): Path<(String, String)>,
    headers: HeaderMap,
) -> Reply {
    let command = if valid_signer(&signer) { Ok(Command::Get(signer)) } else { Err(invalid()) };
    perform(&state, &genesis, &headers, command).await
}

/// At most `MAX_BODY` bytes of strict JSON with exactly the two fields.
async fn read_state(body: Body) -> Result<SignedState, Reply> {
    let bytes = to_bytes(body, MAX_BODY)
        .await
        .map_err(|_| error(StatusCode::PAYLOAD_TOO_LARGE, "account_state_too_large"))?;
    let value = StrictValue::parse(&bytes, MAX_BODY).map_err(|_| invalid())?;
    serde_json::from_value(value.value().clone()).map_err(|_| invalid())
}

pub(crate) async fn put(
    State(state): State<AppState>,
    Path((genesis, signer)): Path<(String, String)>,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    let command = async {
        if !valid_signer(&signer) {
            return Err(invalid());
        }
        Ok(Command::Put(signer, read_state(body).await?))
    }
    .await;
    perform(&state, &genesis, &headers, command).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::remote_api::push_ingress::tests::Fixture;
    use atem_client::{
        encoding::{b64u, enc},
        membership::{sign_entry, Action, HostNow, KBackupRecord, Member, MemberKind, Role, RolesChange},
        Hash32, KeyId, KeyProvider,
    };
    use p256::ecdsa::{signature::Signer, Signature, SigningKey};

    /// The fixture's genesis manager.
    const PHONE: (&str, [u8; 32]) = ("phone", [1; 32]);
    const DESK: (&str, [u8; 32]) = ("desk", [11; 32]);
    const KID: &str = "0123abcd";

    fn append(f: &mut Fixture, action: Action) {
        let clock = HostNow { wall_ms: f.created, mono_ms: 0, boot_id: "test".into() };
        let entry = sign_entry(&f.keys, &KeyId::new("manager"), f.log.draft("phone", f.created, &action)).unwrap();
        let next = f.log.evaluate_objects(&[entry.object().clone()], &clock);
        assert_eq!(next.appended, 1, "{:?}", next.stop);
        f.log = next.next;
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

    /// "phone" and "desk" manage an account whose newest `k_backup` is `KID`.
    fn fixture() -> Fixture {
        let mut f = Fixture::new(1_700_000_000_000);
        let auth = KeyId::new(DESK.0);
        let encryption = KeyId::new("desk-encryption");
        f.keys.insert_p256(auth.clone(), &DESK.1).unwrap();
        f.keys.insert_x25519(encryption.clone(), &[12; 32]);
        let member = Member {
            device_id: DESK.0.into(),
            auth_key: f.keys.public_key(&auth).unwrap(),
            kind: MemberKind::Native { enc_key: f.keys.public_key(&encryption).unwrap(), roles: [Role::View].into() },
        };
        append(&mut f, Action::Add { member });
        set_roles(&mut f, DESK.0, [Role::View, Role::Control, Role::Manage]);
        back_up(&mut f, 1, &[KID]);
        f
    }

    fn statement(account: &str, mode: &str, kid: &str, epoch: u64) -> Vec<u8> {
        enc(&[LABEL, account.as_bytes(), &1u64.to_be_bytes(), mode.as_bytes(), kid.as_bytes(), &epoch.to_be_bytes()])
    }

    fn signed(bytes: &[u8], secret: [u8; 32]) -> SignedState {
        let sig: Signature = SigningKey::from_slice(&secret).unwrap().sign(bytes);
        let sig = sig.normalize_s().unwrap_or(sig);
        SignedState { statement: b64u(bytes), signature: b64u(&sig.to_bytes()) }
    }

    fn state(signer: (&str, [u8; 32]), mode: &str, epoch: u64) -> SignedState {
        signed(&statement("account-test", mode, KID, epoch), signer.1)
    }

    fn put(store: &mut BTreeMap<String, SignedState>, f: &Fixture, signer: &str, s: SignedState) -> Result<Reply, Reply> {
        apply(store, &f.log, Command::Put(signer.into(), s))
    }

    fn code(reply: Reply) -> (StatusCode, serde_json::Value) {
        (reply.0, reply.1 .0["error"]["code"].clone())
    }

    #[test]
    fn each_manager_keeps_its_latest_state_and_retries_are_idempotent() {
        let f = fixture();
        let mut store = BTreeMap::new();
        let first = state(DESK, "enabling", 4);
        assert_eq!(put(&mut store, &f, "desk", first.clone()).unwrap().1 .0, json!(first));
        assert_eq!(put(&mut store, &f, "desk", first.clone()).unwrap().0, StatusCode::OK);
        let phone = state(PHONE, "on", 2);
        assert_eq!(put(&mut store, &f, "phone", phone.clone()).unwrap().0, StatusCode::OK);
        let later = state(DESK, "on", 9);
        assert_eq!(put(&mut store, &f, "desk", later.clone()).unwrap().0, StatusCode::OK);
        // An older or equal epoch never replaces the kept one.
        for old in [first, state(DESK, "enabling", 9)] {
            assert_eq!(code(put(&mut store, &f, "desk", old).unwrap_err()),
                (StatusCode::CONFLICT, json!("account_state_superseded")));
        }
        assert_eq!(apply(&mut store, &f.log, Command::Get("desk".into())).unwrap().1 .0, json!(later));
        assert_eq!(apply(&mut store, &f.log, Command::Get("phone".into())).unwrap().1 .0, json!(phone));
        assert_eq!(code(apply(&mut store, &f.log, Command::Get("laptop".into())).unwrap_err()),
            (StatusCode::NOT_FOUND, json!("account_state_not_found")));
    }

    #[test]
    fn station_refuses_what_a_current_manager_did_not_sign_for_the_current_kid_in_enabling_or_on() {
        let f = fixture();
        let mut store = BTreeMap::new();
        let refused = |store: &mut BTreeMap<String, SignedState>, signer: &str, s: SignedState| {
            code(put(store, &f, signer, s).unwrap_err())
        };
        let bad = (StatusCode::BAD_REQUEST, json!("invalid_account_state"));
        let changed = (StatusCode::CONFLICT, json!("account_state_changed"));
        // Off, or a mode no host knows, is never kept: a relay that could say off would get plain text.
        for mode in ["off", "disabling", "ON"] {
            assert_eq!(refused(&mut store, "desk", state(DESK, mode, 4)), bad, "{mode}");
        }
        // Signed by another key than the path's signer, for another account, or not a state at all.
        assert_eq!(refused(&mut store, "desk", state(PHONE, "on", 4)), bad);
        assert_eq!(refused(&mut store, "desk", signed(&statement("other-account", "on", KID, 4), DESK.1)), bad);
        let mut extra = statement("account-test", "on", KID, 4);
        extra.extend(enc(&[b"more"]));
        assert_eq!(refused(&mut store, "desk", signed(&extra, DESK.1)), bad);
        let mut wrong_label = statement("account-test", "on", KID, 4);
        wrong_label[4] = b'b';
        assert_eq!(refused(&mut store, "desk", signed(&wrong_label, DESK.1)), bad);
        assert_eq!(refused(&mut store, "desk", state(DESK, "on", MAX_INTEGER + 1)), bad);
        let mut tampered = state(DESK, "on", 4);
        tampered.statement = b64u(&statement("account-test", "on", KID, 5));
        assert_eq!(refused(&mut store, "desk", tampered), bad);
        // The same signature in its high-S form is not accepted.
        let mut high = state(DESK, "on", 4);
        let (r, s) = Signature::from_slice(&b64u_decode(&high.signature).unwrap()).unwrap().split_scalars();
        high.signature = b64u(&Signature::from_scalars(r, -s).unwrap().to_bytes());
        assert_eq!(refused(&mut store, "desk", high), bad);
        // An older k_backup's kid, or a signer that doesn't manage.
        assert_eq!(refused(&mut store, "desk", signed(&statement("account-test", "on", "89abcdef", 4), DESK.1)), changed);
        assert_eq!(refused(&mut store, "laptop", state(DESK, "on", 4)), changed);
        assert!(store.is_empty());
        assert_eq!(put(&mut store, &f, "desk", state(DESK, "on", 4)).unwrap().0, StatusCode::OK);
    }

    #[test]
    fn a_list_without_a_k_backup_keeps_no_state() {
        let mut f = Fixture::new(1_700_000_000_000);
        let mut store = BTreeMap::new();
        assert_eq!(code(put(&mut store, &f, "phone", state(PHONE, "on", 2)).unwrap_err()),
            (StatusCode::CONFLICT, json!("account_state_changed")));
        back_up(&mut f, 1, &[KID]);
        assert_eq!(put(&mut store, &f, "phone", state(PHONE, "on", 2)).unwrap().0, StatusCode::OK);
    }

    #[test]
    fn a_removed_or_demoted_signer_or_a_rotated_key_ends_its_copy() {
        let mut f = fixture();
        let mut store = BTreeMap::new();
        assert_eq!(put(&mut store, &f, "desk", state(DESK, "on", 4)).unwrap().0, StatusCode::OK);
        assert_eq!(put(&mut store, &f, "phone", state(PHONE, "on", 3)).unwrap().0, StatusCode::OK);
        set_roles(&mut f, "desk", [Role::View]);
        let gone = (StatusCode::NOT_FOUND, json!("account_state_not_found"));
        assert_eq!(code(apply(&mut store, &f.log, Command::Get("desk".into())).unwrap_err()), gone);
        // Promoted again, it needs a new copy: the old one was dropped.
        set_roles(&mut f, "desk", [Role::View, Role::Control, Role::Manage]);
        assert_eq!(code(apply(&mut store, &f.log, Command::Get("desk".into())).unwrap_err()), gone);
        append(&mut f, Action::Remove { device_id: "desk".into() });
        assert_eq!(code(put(&mut store, &f, "desk", state(DESK, "on", 5)).unwrap_err()),
            (StatusCode::CONFLICT, json!("account_state_changed")));
        back_up(&mut f, 2, &["89abcdef", KID]);
        assert_eq!(code(apply(&mut store, &f.log, Command::Get("phone".into())).unwrap_err()), gone);
        assert!(store.is_empty());
    }

    #[tokio::test]
    async fn a_body_is_read_strictly_up_to_its_limit() {
        let s = state(DESK, "on", 4);
        let text = serde_json::to_vec(&s).unwrap();
        assert_eq!(read_state(Body::from(text.clone())).await.unwrap(), s);
        let mut padded = text.clone();
        padded.resize(MAX_BODY + 1, b' ');
        let refused = read_state(Body::from(padded)).await.unwrap_err();
        assert_eq!(code(refused), (StatusCode::PAYLOAD_TOO_LARGE, json!("account_state_too_large")));
        let mut extra = serde_json::to_value(&s).unwrap();
        extra["signer"] = json!("desk");
        assert_eq!(read_state(Body::from(serde_json::to_vec(&extra).unwrap())).await.unwrap_err().0, StatusCode::BAD_REQUEST);
        assert_eq!(read_state(Body::from("{\"statement\":\"a\",\"statement\":\"b\",\"signature\":\"c\"}")).await.unwrap_err().0,
            StatusCode::BAD_REQUEST);
    }

    /// Owner-scoped like every recovery record: another account sees nothing.
    #[tokio::test]
    async fn the_memory_store_serves_only_the_lists_owner_and_drops_a_removed_signers_copy() {
        use crate::remote_api::recovery::RecoveryStore;
        let mut f = fixture();
        let store = RecoveryStore::memory();
        f.publish_for(&store, "alice").await;
        let genesis = f.log.genesis_hash().to_hex();
        let copy = state(DESK, "on", 4);
        let put = |s: SignedState| Operation::ManagerState(Command::Put("desk".into(), s));
        let get = || Operation::ManagerState(Command::Get("desk".into()));
        assert_eq!(store.perform(&genesis, "mallory", put(copy.clone())).await.0, StatusCode::NOT_FOUND);
        assert_eq!(store.perform(&genesis, "alice", put(copy.clone())).await.0, StatusCode::OK);
        assert_eq!(store.perform(&genesis, "mallory", get()).await.0, StatusCode::NOT_FOUND);
        assert_eq!(store.perform(&genesis, "alice", get()).await.1 .0, json!(copy));
        let published = f.log.head().seq;
        append(&mut f, Action::Remove { device_id: "desk".into() });
        let entry = f.log.entry(published + 1).unwrap().clone();
        let expected = atem_client::membership::Head { seq: published, hash: entry.prev_hash };
        assert_eq!(store.perform(&genesis, "alice", Operation::Append { entry, expected }).await.0, StatusCode::OK);
        assert_eq!(store.perform(&genesis, "alice", get()).await.0, StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_states_serialize_across_replicas_survive_restart_and_follow_the_signed_list() {
        use crate::remote_api::recovery::RecoveryStore;
        use crate::test_database::TestDatabase;
        use atem_client::membership::Head;
        let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 2).await;
        let mut f = fixture();
        let store = RecoveryStore::postgres(database.pool.clone());
        f.publish_for(&store, "alice").await;
        let genesis = f.log.genesis_hash().to_hex();
        let copy = state(DESK, "on", 4);
        let put = |s: SignedState| Operation::ManagerState(Command::Put("desk".into(), s));
        let get = || Operation::ManagerState(Command::Get("desk".into()));
        let other = RecoveryStore::postgres(database.reconnect(2).await);
        let (first, second) =
            tokio::join!(store.perform(&genesis, "alice", put(copy.clone())), other.perform(&genesis, "alice", put(copy.clone())));
        assert_eq!((first.0, second.0), (StatusCode::OK, StatusCode::OK));
        assert_eq!(other.perform(&genesis, "mallory", get()).await.0, StatusCode::NOT_FOUND);
        let older = other.perform(&genesis, "alice", put(state(DESK, "enabling", 3))).await;
        assert_eq!(code(older), (StatusCode::CONFLICT, json!("account_state_superseded")));
        drop((store, other));
        let restarted = RecoveryStore::postgres(database.reconnect(1).await);
        assert_eq!(restarted.perform(&genesis, "alice", get()).await.1 .0, json!(copy));
        let newer = state(DESK, "on", 7);
        assert_eq!(restarted.perform(&genesis, "alice", put(newer.clone())).await.0, StatusCode::OK);
        assert_eq!(restarted.perform(&genesis, "alice", get()).await.1 .0, json!(newer));
        let before = f.log.head();
        append(&mut f, Action::Remove { device_id: "desk".into() });
        let removal = f.log.entry(f.log.head().seq).unwrap().clone();
        let appended = restarted
            .perform(&genesis, "alice", Operation::Append { entry: removal, expected: Head { seq: before.seq, hash: before.hash } })
            .await;
        assert_eq!(appended.0, StatusCode::OK);
        let rows = || sqlx::query_scalar::<_, i64>("SELECT count(*) FROM station_manager_account_states").fetch_one(&database.pool);
        assert_eq!(rows().await.unwrap(), 0, "the removal deletes the copy in its own transaction");
        assert_eq!(restarted.perform(&genesis, "alice", get()).await.0, StatusCode::NOT_FOUND);

        let phone = Operation::ManagerState(Command::Put("phone".into(), state(PHONE, "on", 8)));
        assert_eq!(restarted.perform(&genesis, "alice", phone).await.0, StatusCode::OK);
        assert_eq!(rows().await.unwrap(), 1);
        let before = f.log.head();
        back_up(&mut f, 2, &["89abcdef", KID]);
        let rotation = f.log.entry(f.log.head().seq).unwrap().clone();
        let appended = restarted
            .perform(&genesis, "alice", Operation::Append { entry: rotation, expected: Head { seq: before.seq, hash: before.hash } })
            .await;
        assert_eq!(appended.0, StatusCode::OK);
        assert_eq!(rows().await.unwrap(), 0, "a rotated key deletes every copy in its own transaction");
        drop(restarted);
        database.cleanup().await;
    }
}
