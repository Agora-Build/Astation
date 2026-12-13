//! The latest sealed manager handoff for each native manager. A current manager
//! seals account keys and its signed account state to another manager's
//! `enc_key`. Station checks the signer and target against the signed list and
//! carries only ciphertext; the target verifies everything again.
use super::{error, subject, Operation, Reply, MAX_INTEGER};
use crate::AppState;
use atem_client::{
    canonical::{jcs, StrictValue},
    encoding::{b64u_decode, b64u_decode_array, enc},
    membership::{Action, MemberStatus, Membership},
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

const MAX_BODY: usize = 32 * 1024;
const MAX_CIPHERTEXT: usize = 12_000;
const LABEL: &[u8] = b"astation-manager-handoff-v1";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Context {
    version: u64,
    account: String,
    genesis: String,
    signer: String,
    target: String,
    seq: u64,
    head: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Handoff {
    context: Context,
    enc: String,
    ciphertext: String,
    sig: String,
}

pub(super) enum Command {
    Get(String),
    Put(String, Handoff),
}

fn invalid() -> Reply {
    error(StatusCode::BAD_REQUEST, "invalid_manager_handoff")
}

fn not_found() -> Reply {
    error(StatusCode::NOT_FOUND, "manager_handoff_not_found")
}

pub(super) fn native_manager(log: &Membership, id: &str) -> bool {
    log.member(id).is_some_and(|m| m.status == MemberStatus::Active && m.member.is_native())
        && log.current_manager_key(id).is_some()
}

/// A handoff stays readable only while its signer and target are current managers whose
/// membership has not changed since `seq`. A device demoted and promoted again needs a new
/// handoff.
fn current(handoff: &Handoff, log: &Membership) -> bool {
    let c = &handoff.context;
    let parties = [c.signer.as_str(), c.target.as_str()];
    native_manager(log, &c.signer)
        && native_manager(log, &c.target)
        && log.entry(c.seq).is_some_and(|e| e.hash().to_hex() == c.head)
        && !log.entries().iter().any(|e| e.seq > c.seq && changes(&e.action, &parties))
}

/// Exhaustive on purpose: a new action must be classified before this compiles. Recovery
/// decisions count as changes because they can activate or end a member; the signer reseals.
fn changes(action: &Action, parties: &[&str]) -> bool {
    match action {
        Action::Add { member } | Action::RecoveryAdd { member } => parties.contains(&member.device_id.as_str()),
        Action::Remove { device_id } | Action::SetRoles { device_id, .. } => parties.contains(&device_id.as_str()),
        Action::Genesis { .. } | Action::RecoveryApprove { .. } | Action::RecoveryVeto { .. } => true,
        Action::AddHost { .. }
        | Action::RemoveHost { .. }
        | Action::SetRecoveryKey { .. }
        | Action::KBackup(_)
        | Action::ProjectSet { .. }
        | Action::ProjectRemove { .. }
        | Action::HostSenderRevoke { .. }
        | Action::HostSenderReadmit { .. }
        | Action::HostEncKey { .. } => false,
    }
}

fn check(handoff: &Handoff, target: &str, log: &Membership) -> Result<(), Reply> {
    let c = &handoff.context;
    if c.version != 1
        || c.target != target
        || c.signer == c.target
        || c.account != log.account_id()
        || c.genesis != log.genesis_hash().to_hex()
        || c.seq == 0
        || c.seq > MAX_INTEGER
    {
        return Err(invalid());
    }
    b64u_decode_array::<32>(&handoff.enc).map_err(|_| invalid())?;
    let sealed = b64u_decode(&handoff.ciphertext).map_err(|_| invalid())?;
    if sealed.len() < 16 || sealed.len() > MAX_CIPHERTEXT {
        return Err(invalid());
    }
    if !current(handoff, log) {
        return Err(error(StatusCode::CONFLICT, "manager_handoff_changed"));
    }
    let key = log.current_manager_key(&c.signer).ok_or_else(invalid)?;
    let context = jcs(&serde_json::to_value(c).map_err(|_| invalid())?).map_err(|_| invalid())?;
    let sig = b64u_decode_array::<64>(&handoff.sig).map_err(|_| invalid())?;
    key.verify_raw(
        &enc(&[LABEL, context.as_bytes(), handoff.enc.as_bytes(), handoff.ciphertext.as_bytes()]),
        &sig,
    )
    .map_err(|_| invalid())
}

/// Keeps the in-memory store small; `current` alone decides what is served.
pub(super) fn prune(handoffs: &mut BTreeMap<String, Handoff>, log: &Membership) {
    handoffs.retain(|_, h| current(h, log));
}

pub(super) fn apply(
    handoffs: &mut BTreeMap<String, Handoff>,
    log: &Membership,
    command: Command,
) -> Result<Reply, Reply> {
    handoffs.retain(|_, h| current(h, log));
    match command {
        Command::Get(target) => handoffs
            .get(&target)
            .map(|h| (StatusCode::OK, Json(json!(h))))
            .ok_or_else(not_found),
        Command::Put(target, handoff) => {
            check(&handoff, &target, log)?;
            if let Some(old) = handoffs.get(&target) {
                // A lost reply retries the same bytes. Never let an older head replace a newer one.
                if *old == handoff {
                    return Ok((StatusCode::OK, Json(json!(old))));
                }
                if old.context.seq > handoff.context.seq {
                    return Err(error(StatusCode::CONFLICT, "manager_handoff_superseded"));
                }
            }
            handoffs.insert(target.clone(), handoff);
            Ok((StatusCode::OK, Json(json!(handoffs[&target]))))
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
    let target = match &command {
        Command::Get(t) | Command::Put(t, _) => t.clone(),
    };
    let row: Option<(sqlx::types::Json<Handoff>,)> = sqlx::query_as(
        "SELECT record FROM station_manager_handoffs WHERE genesis_hash=$1 AND target=$2",
    )
    .bind(&genesis)
    .bind(&target)
    .fetch_optional(&mut *connection)
    .await?;
    let mut handoffs = BTreeMap::new();
    if let Some((record,)) = row {
        handoffs.insert(target.clone(), record.0);
    }
    let had = handoffs.contains_key(&target);
    let writes = matches!(command, Command::Put(..));
    let reply = match apply(&mut handoffs, log, command) {
        Ok(reply) => reply,
        // `check` never touches the map, so a failed command can only have pruned a stale row.
        Err(error) => {
            if had && !handoffs.contains_key(&target) {
                delete(connection, &genesis, &target).await?;
            }
            return Ok(error);
        }
    };
    match handoffs.get(&target) {
        Some(handoff) if writes => {
            sqlx::query(
                "INSERT INTO station_manager_handoffs (genesis_hash, target, record) VALUES ($1,$2,$3)
                 ON CONFLICT (genesis_hash, target) DO UPDATE SET record=EXCLUDED.record
                 WHERE station_manager_handoffs.record IS DISTINCT FROM EXCLUDED.record",
            )
            .bind(&genesis)
            .bind(&target)
            .bind(sqlx::types::Json(handoff))
            .execute(&mut *connection)
            .await?;
        }
        None if had => delete(connection, &genesis, &target).await?,
        _ => {}
    }
    Ok(reply)
}

async fn delete(connection: &mut sqlx::PgConnection, genesis: &str, target: &str) -> Result<(), sqlx::Error> {
    sqlx::query("DELETE FROM station_manager_handoffs WHERE genesis_hash=$1 AND target=$2")
        .bind(genesis)
        .bind(target)
        .execute(&mut *connection)
        .await
        .map(|_| ())
}

fn valid_target(target: &str) -> bool {
    !target.is_empty() && target.len() <= 128 && target.bytes().all(|b| b.is_ascii_graphic())
}

async fn perform(state: &AppState, genesis: &str, headers: &HeaderMap, command: Result<Command, Reply>) -> Reply {
    let owner = match subject(state, headers).await {
        Ok(owner) => owner,
        Err(e) => return e,
    };
    // Served with the manager inbox; both need the Station's audience binding.
    if state.recovery.manager_request_origin.is_none() {
        return super::unavailable();
    }
    match command {
        Ok(command) => state.recovery.perform(genesis, &owner, Operation::ManagerHandoff(command)).await,
        Err(e) => e,
    }
}

pub(crate) async fn get(
    State(state): State<AppState>,
    Path((genesis, target)): Path<(String, String)>,
    headers: HeaderMap,
) -> Reply {
    let command = if valid_target(&target) { Ok(Command::Get(target)) } else { Err(invalid()) };
    perform(&state, &genesis, &headers, command).await
}

pub(crate) async fn put(
    State(state): State<AppState>,
    Path((genesis, target)): Path<(String, String)>,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    let command = async {
        if !valid_target(&target) {
            return Err(invalid());
        }
        let bytes = to_bytes(body, MAX_BODY)
            .await
            .map_err(|_| error(StatusCode::PAYLOAD_TOO_LARGE, "manager_handoff_too_large"))?;
        let value = StrictValue::parse(&bytes, MAX_BODY).map_err(|_| invalid())?;
        let handoff = serde_json::from_value(value.value().clone()).map_err(|_| invalid())?;
        Ok(Command::Put(target, handoff))
    }
    .await;
    perform(&state, &genesis, &headers, command).await
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::remote_api::push_ingress::tests::Fixture;
    use atem_client::{
        encoding::b64u,
        membership::{sign_entry, Action, HostNow, Member, MemberKind, Role, RolesChange},
        KeyId, KeyProvider,
    };
    use p256::ecdsa::{signature::Signer, Signature, SigningKey};

    const PHONE: [u8; 32] = [1; 32];
    const TABLET: [u8; 32] = [6; 32];

    fn now(f: &Fixture) -> HostNow {
        HostNow { wall_ms: f.created, mono_ms: 0, boot_id: "test".into() }
    }

    fn append(f: &mut Fixture, action: Action) {
        let entry = sign_entry(&f.keys, &KeyId::new("manager"), f.log.draft("phone", f.created, &action)).unwrap();
        let next = f.log.evaluate_objects(&[entry.object().clone()], &now(f));
        assert_eq!(next.appended, 1, "{:?}", next.stop);
        f.log = next.next;
    }

    /// The fixture's "phone" manager adds "tablet" with view, then promotes it.
    pub(crate) fn promoted() -> Fixture {
        promoted_at(1_700_000_000_000)
    }

    pub(crate) fn promoted_at(created: u64) -> Fixture {
        let mut f = Fixture::new(created);
        let auth = KeyId::new("tablet");
        let encryption = KeyId::new("tablet-encryption");
        f.keys.insert_p256(auth.clone(), &TABLET).unwrap();
        f.keys.insert_x25519(encryption.clone(), &[7; 32]);
        let member = Member {
            device_id: "tablet".into(),
            auth_key: f.keys.public_key(&auth).unwrap(),
            kind: MemberKind::Native {
                enc_key: f.keys.public_key(&encryption).unwrap(),
                roles: [Role::View].into(),
            },
        };
        append(&mut f, Action::Add { member });
        promote(&mut f, [Role::View, Role::Control, Role::Manage]);
        f
    }

    pub(crate) fn promote<const N: usize>(f: &mut Fixture, roles: [Role; N]) {
        append(f, Action::SetRoles { device_id: "tablet".into(), change: RolesChange::Native(roles.into()) });
    }

    /// Signs as `signer.0` using the fixture's P-256 secret `signer.1`.
    fn handoff(f: &Fixture, signer: (&str, [u8; 32]), target: &str, seq: u64) -> Handoff {
        let context = Context {
            version: 1,
            account: f.log.account_id().into(),
            genesis: f.log.genesis_hash().to_hex(),
            signer: signer.0.into(),
            target: target.into(),
            seq,
            head: f.log.entry(seq).unwrap().hash().to_hex(),
        };
        signed(context, signer.1)
    }

    fn signed(context: Context, secret: [u8; 32]) -> Handoff {
        let enc_text = b64u(&[8; 32]);
        let ciphertext = b64u(&[9; 48]);
        let canonical = jcs(&serde_json::to_value(&context).unwrap()).unwrap();
        let input = enc(&[LABEL, canonical.as_bytes(), enc_text.as_bytes(), ciphertext.as_bytes()]);
        let sig: Signature = SigningKey::from_slice(&secret).unwrap().sign(&input);
        let sig = sig.normalize_s().unwrap_or(sig);
        Handoff { context, enc: enc_text, ciphertext, sig: b64u(&sig.to_bytes()) }
    }

    #[test]
    fn a_current_manager_hands_off_to_a_promoted_manager_and_retries_idempotently() {
        let f = promoted();
        let head = f.log.head().seq;
        let sealed = handoff(&f, ("phone", PHONE), "tablet", head);
        let mut store = BTreeMap::new();
        let (status, Json(body)) = apply(&mut store, &f.log, Command::Put("tablet".into(), sealed.clone())).unwrap();
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body, json!(sealed));
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), sealed.clone())).unwrap().0, StatusCode::OK);
        let (_, Json(read)) = apply(&mut store, &f.log, Command::Get("tablet".into())).unwrap();
        assert_eq!(read, json!(sealed));
    }

    #[test]
    fn station_refuses_unsigned_misaddressed_or_non_manager_handoffs() {
        let mut f = promoted();
        let head = f.log.head().seq;
        let mut store = BTreeMap::new();
        let put = |store: &mut BTreeMap<String, Handoff>, log: &Membership, target: &str, h: Handoff| {
            apply(store, log, Command::Put(target.into(), h)).unwrap_err().0
        };
        // Addressed to its own signer, or signed under a key that is not the signer's.
        assert_eq!(put(&mut store, &f.log, "tablet", handoff(&f, ("tablet", TABLET), "tablet", head)), StatusCode::BAD_REQUEST);
        assert_eq!(put(&mut store, &f.log, "tablet", handoff(&f, ("phone", TABLET), "tablet", head)), StatusCode::BAD_REQUEST);
        // The path names a different target than the signed context.
        assert_eq!(put(&mut store, &f.log, "phone", handoff(&f, ("phone", PHONE), "tablet", head)), StatusCode::BAD_REQUEST);
        let mut tampered = handoff(&f, ("phone", PHONE), "tablet", head);
        tampered.ciphertext = b64u(&[10; 48]);
        assert_eq!(put(&mut store, &f.log, "tablet", tampered), StatusCode::BAD_REQUEST);
        // The same signature in its high-S form verifies mathematically but is not accepted.
        let mut high = handoff(&f, ("phone", PHONE), "tablet", head);
        let (r, s) = Signature::from_slice(&b64u_decode(&high.sig).unwrap()).unwrap().split_scalars();
        high.sig = b64u(&Signature::from_scalars(r, -s).unwrap().to_bytes());
        assert_eq!(put(&mut store, &f.log, "tablet", high), StatusCode::BAD_REQUEST);
        let mut stale_head = handoff(&f, ("phone", PHONE), "tablet", head);
        stale_head.context.head = f.log.entry(1).unwrap().hash().to_hex();
        let changed = apply(&mut store, &f.log, Command::Put("tablet".into(), stale_head)).unwrap_err();
        assert_eq!((changed.0, changed.1 .0["error"]["code"].clone()), (StatusCode::CONFLICT, json!("manager_handoff_changed")));
        // Validly signed for another account or log, or for a sequence outside the log's range.
        let resigned = |edit: &dyn Fn(&mut Context)| {
            let mut context = handoff(&f, ("phone", PHONE), "tablet", head).context;
            edit(&mut context);
            signed(context, PHONE)
        };
        for h in [
            resigned(&|c| c.account = "other-account".into()),
            resigned(&|c| c.genesis = atem_client::Hash32([3; 32]).to_hex()),
            resigned(&|c| c.seq = 0),
        ] {
            assert_eq!(put(&mut store, &f.log, "tablet", h), StatusCode::BAD_REQUEST);
        }
        // JCS cannot sign it, so it must be refused before the signature is checked.
        let mut unsafe_seq = handoff(&f, ("phone", PHONE), "tablet", head);
        unsafe_seq.context.seq = MAX_INTEGER + 1;
        assert_eq!(put(&mut store, &f.log, "tablet", unsafe_seq), StatusCode::BAD_REQUEST);
        // A device that does not hold manage cannot receive manager authority.
        promote(&mut f, [Role::View]);
        let latest = f.log.head().seq;
        assert_eq!(put(&mut store, &f.log, "tablet", handoff(&f, ("phone", PHONE), "tablet", latest)), StatusCode::CONFLICT);
        assert!(store.is_empty());
    }

    #[test]
    fn a_newer_head_replaces_an_older_handoff_and_demotion_clears_it() {
        let mut f = promoted();
        let first = handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq);
        let mut store = BTreeMap::new();
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), first.clone())).unwrap().0, StatusCode::OK);
        // An unrelated device joins, so the first copy stays valid at an older head.
        let laptop = KeyId::new("laptop");
        let laptop_encryption = KeyId::new("laptop-encryption");
        f.keys.insert_p256(laptop.clone(), &[11; 32]).unwrap();
        f.keys.insert_x25519(laptop_encryption.clone(), &[12; 32]);
        let member = Member {
            device_id: "laptop".into(),
            auth_key: f.keys.public_key(&laptop).unwrap(),
            kind: MemberKind::Native { enc_key: f.keys.public_key(&laptop_encryption).unwrap(), roles: [Role::View].into() },
        };
        append(&mut f, Action::Add { member });
        assert!(current(&first, &f.log));
        let second = handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq);
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), second.clone())).unwrap().0, StatusCode::OK);
        let older = apply(&mut store, &f.log, Command::Put("tablet".into(), first)).unwrap_err();
        assert_eq!((older.0, older.1 .0["error"]["code"].clone()), (StatusCode::CONFLICT, json!("manager_handoff_superseded")));
        assert_eq!(apply(&mut store, &f.log, Command::Get("tablet".into())).unwrap().1 .0, json!(second));
        promote(&mut f, [Role::View]);
        assert_eq!(apply(&mut store, &f.log, Command::Get("tablet".into())).unwrap_err().0, StatusCode::NOT_FOUND);
        assert!(store.is_empty());
    }

    #[test]
    fn membership_changes_to_either_party_or_any_recovery_decision_end_a_handoff() {
        let parties = ["phone", "tablet"];
        let target = atem_client::Hash32([3; 32]);
        assert!(changes(&Action::Remove { device_id: "tablet".into() }, &parties));
        assert!(changes(&Action::SetRoles { device_id: "phone".into(), change: RolesChange::Native([Role::View].into()) }, &parties));
        assert!(changes(&Action::RecoveryApprove { target }, &parties));
        assert!(changes(&Action::RecoveryVeto { target }, &parties));
        assert!(!changes(&Action::Remove { device_id: "laptop".into() }, &parties));
        assert!(!changes(&Action::SetRoles { device_id: "laptop".into(), change: RolesChange::Native([Role::View].into()) }, &parties));
        assert!(!changes(&Action::RemoveHost { host_id: "host-a".into() }, &parties));
    }

    #[test]
    fn a_device_demoted_and_promoted_again_needs_a_new_handoff() {
        let mut f = promoted();
        let sealed = handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq);
        let mut store = BTreeMap::new();
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), sealed.clone())).unwrap().0, StatusCode::OK);
        promote(&mut f, [Role::View]);
        promote(&mut f, [Role::View, Role::Control, Role::Manage]);
        assert!(!current(&sealed, &f.log));
        assert_eq!(apply(&mut store, &f.log, Command::Get("tablet".into())).unwrap_err().0, StatusCode::NOT_FOUND);
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), sealed)).unwrap_err().0, StatusCode::CONFLICT);
        let fresh = handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq);
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), fresh)).unwrap().0, StatusCode::OK);
    }

    #[tokio::test]
    async fn demotion_deletes_the_copy_before_a_later_promotion_could_revive_it() {
        use crate::remote_api::recovery::RecoveryStore;
        let mut f = promoted();
        let store = RecoveryStore::memory();
        f.publish_for(&store, "alice").await;
        let genesis = f.log.genesis_hash().to_hex();
        let sealed = handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq);
        let put = Operation::ManagerHandoff(Command::Put("tablet".into(), sealed));
        assert_eq!(store.perform(&genesis, "alice", put).await.0, StatusCode::OK);
        let published = f.log.head().seq;
        promote(&mut f, [Role::View]);
        promote(&mut f, [Role::View, Role::Control, Role::Manage]);
        for seq in published + 1..=f.log.head().seq {
            let entry = f.log.entry(seq).unwrap().clone();
            let expected = atem_client::membership::Head { seq: seq - 1, hash: entry.prev_hash };
            assert_eq!(store.perform(&genesis, "alice", Operation::Append { entry, expected }).await.0, StatusCode::OK);
        }
        let get = Operation::ManagerHandoff(Command::Get("tablet".into()));
        assert_eq!(store.perform(&genesis, "alice", get).await.0, StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_handoffs_serialize_across_replicas_survive_restart_and_follow_the_signed_list() {
        use crate::remote_api::recovery::RecoveryStore;
        use crate::test_database::TestDatabase;
        use atem_client::membership::Head;
        let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 2).await;
        let mut f = promoted();
        let store = RecoveryStore::postgres(database.pool.clone());
        f.publish_for(&store, "alice").await;
        let genesis = f.log.genesis_hash().to_hex();
        let sealed = handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq);
        let put = || Operation::ManagerHandoff(Command::Put("tablet".into(), sealed.clone()));
        let get = || Operation::ManagerHandoff(Command::Get("tablet".into()));
        let other = RecoveryStore::postgres(database.reconnect(2).await);
        let (first, second) = tokio::join!(store.perform(&genesis, "alice", put()), other.perform(&genesis, "alice", put()));
        assert_eq!((first.0, second.0), (StatusCode::OK, StatusCode::OK));
        assert_eq!(other.perform(&genesis, "mallory", get()).await.0, StatusCode::NOT_FOUND);
        drop((store, other));
        let restarted = RecoveryStore::postgres(database.reconnect(1).await);
        assert_eq!(restarted.perform(&genesis, "alice", get()).await.1 .0, json!(sealed));
        let before = f.log.head();
        promote(&mut f, [Role::View]);
        let demotion = f.log.entry(f.log.head().seq).unwrap().clone();
        let appended = restarted
            .perform(&genesis, "alice", Operation::Append { entry: demotion, expected: Head { seq: before.seq, hash: before.hash } })
            .await;
        assert_eq!(appended.0, StatusCode::OK);
        // Promoted again before anyone read the old copy: it must not come back.
        let before = f.log.head();
        promote(&mut f, [Role::View, Role::Control, Role::Manage]);
        let promotion = f.log.entry(f.log.head().seq).unwrap().clone();
        let appended = restarted
            .perform(&genesis, "alice", Operation::Append { entry: promotion, expected: Head { seq: before.seq, hash: before.hash } })
            .await;
        assert_eq!(appended.0, StatusCode::OK);
        assert_eq!(restarted.perform(&genesis, "alice", get()).await.0, StatusCode::NOT_FOUND);
        let rows: i64 = sqlx::query_scalar("SELECT count(*) FROM station_manager_handoffs")
            .fetch_one(&database.pool)
            .await
            .unwrap();
        assert_eq!(rows, 0);
        drop(restarted);
        database.cleanup().await;
    }
}
