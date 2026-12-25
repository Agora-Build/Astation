//! The latest sealed manager handoff for each native manager. A current manager
//! seals account keys, its signed account state and its custody copies (the
//! bridge) to another manager's `enc_key`. Station checks the signer and target
//! against the signed list and carries only ciphertext; the target verifies
//! everything again.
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

/// The sealed part: 32 account keys, an 8 KiB account state and one bridged
/// custody copy (at most 2,048 bytes as encoded) for each of the list's 64
/// hosts come to about 148 KB; the credential keys of up to 1,024 scopes take
/// the rest (Astation's `RemoteManagerHandoff.maximumPayloadBytes`).
const MAX_PAYLOAD: usize = 512 * 1024;
const MAX_CIPHERTEXT: usize = MAX_PAYLOAD + 16;
/// The largest ciphertext's base64url and its context.
const MAX_BODY: usize = 704 * 1024;
const VERSION: u64 = 2;
const LABEL: &[u8] = b"astation-manager-handoff-v2";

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
/// handoff. An earlier version's copy is never served.
fn current(handoff: &Handoff, log: &Membership) -> bool {
    let c = &handoff.context;
    let parties = [c.signer.as_str(), c.target.as_str()];
    c.version == VERSION
        && native_manager(log, &c.signer)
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
    if c.version != VERSION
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

/// Runs in a list update's transaction. When the update ends a native manager's role, every
/// copy `current` no longer serves is deleted at once, so the sealed keys of a removed or
/// demoted manager don't wait for the next read of its target. `apply` prunes the rest.
pub(super) async fn sync(
    connection: &mut sqlx::PgConnection,
    before: &Membership,
    log: &Membership,
) -> Result<(), sqlx::Error> {
    if !before.members().into_iter().any(|id| native_manager(before, id) && !native_manager(log, id)) {
        return Ok(());
    }
    let genesis = log.genesis_hash().to_hex();
    let rows: Vec<(String, serde_json::Value)> =
        sqlx::query_as("SELECT target, record FROM station_manager_handoffs WHERE genesis_hash=$1")
            .bind(&genesis)
            .fetch_all(&mut *connection)
            .await?;
    let stale: Vec<String> = rows
        .into_iter()
        .filter_map(|(target, record)| {
            (!serde_json::from_value::<Handoff>(record).is_ok_and(|h| current(&h, log))).then_some(target)
        })
        .collect();
    if !stale.is_empty() {
        sqlx::query("DELETE FROM station_manager_handoffs WHERE genesis_hash=$1 AND target = ANY($2)")
            .bind(&genesis)
            .bind(&stale)
            .execute(&mut *connection)
            .await?;
    }
    Ok(())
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

/// At most `MAX_BODY` bytes of strict JSON with exactly the handoff's fields.
async fn read_handoff(body: Body) -> Result<Handoff, Reply> {
    let bytes = to_bytes(body, MAX_BODY)
        .await
        .map_err(|_| error(StatusCode::PAYLOAD_TOO_LARGE, "manager_handoff_too_large"))?;
    let value = StrictValue::parse(&bytes, MAX_BODY).map_err(|_| invalid())?;
    serde_json::from_value(value.value().clone()).map_err(|_| invalid())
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
        Ok(Command::Put(target, read_handoff(body).await?))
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
            version: VERSION,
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
        sealed_with(context, secret, &[9; 48])
    }

    fn sealed_with(context: Context, secret: [u8; 32], sealed: &[u8]) -> Handoff {
        let enc_text = b64u(&[8; 32]);
        let ciphertext = b64u(sealed);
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

    /// Astation's limit on one bridge as the sealed part encodes it.
    const MAX_BRIDGE: usize = 2_048;

    /// The bridge's worst case, built as canonical JSON: 64 bridges at their encoded limit (their copies' quotes
    /// escaped), 32 keys with 128-byte kids and an 8 KiB state.
    #[test]
    fn the_largest_sealed_part_fits_and_the_station_takes_its_ciphertext() {
        let bridges: Vec<_> = (0..64)
            .map(|i| {
                let mut bridge = json!({ "custody": "", "storage_key": b64u(&[i as u8; 32]) });
                let room = MAX_BRIDGE - jcs(&bridge).unwrap().len();
                bridge["custody"] = json!(format!("{}{}", "\"".repeat(100), "a".repeat(room - 200)));
                assert_eq!(jcs(&bridge).unwrap().len(), MAX_BRIDGE);
                bridge
            })
            .collect();
        let keys: Vec<_> =
            (0..32).map(|i| json!({ "k": b64u(&[i as u8; 32]), "kid": format!("{i:02}{}", "k".repeat(126)) })).collect();
        let state = json!({ "signature": b64u(&[1; 64]), "statement": b64u(&[0x5a; 8_192]) });
        let payload = jcs(&json!({ "custody": bridges, "keys": keys, "state": state })).unwrap().len();
        assert!(payload > 140_000 && payload <= 160 * 1024, "{payload}");
        // Beside them, the credential keys of 1,024 scopes with 200-byte ids.
        let scopes: Vec<_> = (0..1_024)
            .map(|i| json!({ "id": format!("{i:04}{}", "s".repeat(196)), "k": b64u(&[7; 32]), "kid": format!("{i:08x}"), "kind": "repo" }))
            .collect();
        let credentials = json!({ "index": { "k": b64u(&[8; 32]), "kid": "0badc0de" }, "kids": (0..2_048).map(|i| format!("{i:08x}")).collect::<Vec<_>>(), "scopes": scopes });
        let payload = jcs(&json!({ "credentials": credentials, "custody": bridges, "keys": keys, "state": state })).unwrap().len();
        assert!(payload > 400_000 && payload <= MAX_PAYLOAD, "{payload}");
        let f = promoted();
        let sealed = sealed_with(handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq).context, PHONE, &vec![9; payload + 16]);
        let mut store = BTreeMap::new();
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), sealed)).unwrap().0, StatusCode::OK);
        let largest = sealed_with(handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq).context, PHONE, &vec![9; MAX_CIPHERTEXT]);
        assert!(serde_json::to_vec(&largest).unwrap().len() <= MAX_BODY);
        let mut store = BTreeMap::new();
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), largest)).unwrap().0, StatusCode::OK);
        let over = sealed_with(handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq).context, PHONE, &vec![9; MAX_CIPHERTEXT + 1]);
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), over)).unwrap_err().0, StatusCode::BAD_REQUEST);
    }

    /// Twenty hosts' bridged copies (about 1,000 bytes each) with the keys and state: over v1's 12,000-byte cap.
    #[test]
    fn a_twenty_host_handoff_is_accepted() {
        let f = promoted();
        let sealed = vec![9; 20 * 1_000 + 2_000 + 16];
        assert!(sealed.len() > 12_000);
        let twenty = sealed_with(handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq).context, PHONE, &sealed);
        let mut store = BTreeMap::new();
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), twenty.clone())).unwrap().0, StatusCode::OK);
        assert_eq!(apply(&mut store, &f.log, Command::Get("tablet".into())).unwrap().1 .0, json!(twenty));
    }

    #[tokio::test]
    async fn a_body_is_read_strictly_up_to_its_limit() {
        let f = promoted();
        let largest = sealed_with(handoff(&f, ("phone", PHONE), "tablet", f.log.head().seq).context, PHONE, &vec![9; MAX_CIPHERTEXT]);
        let text = serde_json::to_vec(&largest).unwrap();
        assert_eq!(read_handoff(Body::from(text.clone())).await.unwrap(), largest);
        let mut padded = text.clone();
        padded.resize(MAX_BODY, b' ');
        assert_eq!(read_handoff(Body::from(padded.clone())).await.unwrap(), largest);
        padded.push(b' ');
        let refused = read_handoff(Body::from(padded)).await.unwrap_err();
        assert_eq!((refused.0, refused.1 .0["error"]["code"].clone()), (StatusCode::PAYLOAD_TOO_LARGE, json!("manager_handoff_too_large")));
        let mut extra = serde_json::to_value(&largest).unwrap();
        extra["custody"] = json!([]);
        assert_eq!(read_handoff(Body::from(serde_json::to_vec(&extra).unwrap())).await.unwrap_err().0, StatusCode::BAD_REQUEST);
    }

    /// v2 only: no earlier version is accepted, and a copy stored before the switch is never served.
    #[test]
    fn an_earlier_versions_handoff_is_refused_and_a_stored_one_is_dropped() {
        let f = promoted();
        let head = f.log.head().seq;
        let mut context = handoff(&f, ("phone", PHONE), "tablet", head).context;
        context.version = 1;
        let v1 = signed(context, PHONE);
        let mut store = BTreeMap::new();
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), v1.clone())).unwrap_err().0, StatusCode::BAD_REQUEST);
        store.insert("tablet".to_owned(), v1);
        assert_eq!(apply(&mut store, &f.log, Command::Get("tablet".into())).unwrap_err().0, StatusCode::NOT_FOUND);
        assert!(store.is_empty());
        let v2 = handoff(&f, ("phone", PHONE), "tablet", head);
        assert_eq!(apply(&mut store, &f.log, Command::Put("tablet".into(), v2)).unwrap().0, StatusCode::OK);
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
        let rows = || sqlx::query_scalar::<_, i64>("SELECT count(*) FROM station_manager_handoffs").fetch_one(&database.pool);
        assert_eq!(rows().await.unwrap(), 0, "the demotion deletes the copy in its own transaction");
        // Promoted again before anyone read the old copy: it must not come back.
        let before = f.log.head();
        promote(&mut f, [Role::View, Role::Control, Role::Manage]);
        let promotion = f.log.entry(f.log.head().seq).unwrap().clone();
        let appended = restarted
            .perform(&genesis, "alice", Operation::Append { entry: promotion, expected: Head { seq: before.seq, hash: before.hash } })
            .await;
        assert_eq!(appended.0, StatusCode::OK);
        assert_eq!(restarted.perform(&genesis, "alice", get()).await.0, StatusCode::NOT_FOUND);
        assert_eq!(rows().await.unwrap(), 0);
        drop(restarted);
        database.cleanup().await;
    }
}
