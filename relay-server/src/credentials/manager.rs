//! A manager's routes under `/api/remote/v1/logs/:genesis/cred`, with account login.
//! The shared core checks every statement against the Station's device list; its
//! signer must be a current P-256 manager. Writes hold the list's lock, so the
//! list can't change under them, and commit in one transaction.
use super::store::{self, Certificate, Hmac, Signed};
use super::{answer, base64, db, hex, hmac, Refusal, RowWire, SignedWire, MAX_REQUEST, VERSION};
use crate::{account_store::VerifyError, AppState};
use atem_client::credentials::statements::{id_ok, Directory, Grant, Manifest, Row};
use atem_client::credentials::value::{ct_hash, C1};
use atem_client::credentials::verify::{signer_key, verify_directory, verify_grant_any_device, verify_manifest, verify_row};
use atem_client::credentials::SealedGrant;
use atem_client::encoding::{dec, enc, Hash32};
use atem_client::membership::{Action, Membership};
use axum::{
    body::Body,
    extract::{Path, Query, State},
    http::HeaderMap,
    response::{IntoResponse, Response},
};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use sqlx::PgConnection;
use std::collections::{BTreeMap, BTreeSet};

/// A commit carries a directory, its changed manifests, their rows and grants.
pub(crate) const MAX_COMMIT: usize = 16 << 20;
pub(crate) const MAX_GRANTS: usize = 2048;
const MAX_VALUES: usize = 64;
const FETCH_PAGE: i64 = 1000;
const CERTIFICATE_LABEL: &[u8] = b"atem-device-verified-v1";

async fn login(state: &AppState, headers: &HeaderMap) -> Result<String, Refusal> {
    let token = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .filter(|v| !v.is_empty())
        .ok_or_else(Refusal::unauthorized)?;
    state.accounts.verify_access_token(token).await.map(|a| a.subject).map_err(|e| match e {
        VerifyError::Rejected | VerifyError::MissingBearer | VerifyError::MalformedBearer => Refusal::unauthorized(),
        VerifyError::InsufficientScope => Refusal::forbidden("this login lacks the scope"),
        _ => Refusal::unavailable(),
    })
}

/// A login that owns the list, checked before a body is read (`open` checks again).
async fn owner(state: &AppState, headers: &HeaderMap, genesis: &str) -> Result<String, Refusal> {
    let subject = login(state, headers).await?;
    if !super::hmac_ok(genesis) {
        return Err(Refusal::not_found());
    }
    let pool = state.recovery.pool().ok_or_else(Refusal::unavailable)?;
    let found: Option<String> = sqlx::query_scalar("SELECT account_subject FROM remote_recovery_roots WHERE genesis_hash=$1")
        .bind(genesis)
        .fetch_optional(&pool)
        .await
        .map_err(db)?;
    if found.as_deref() == Some(subject.as_str()) {
        Ok(subject)
    } else {
        Err(Refusal::not_found())
    }
}

/// The login's device list, in a transaction: locked against list updates and
/// other writes for a write, one snapshot for a read.
async fn open(
    state: &AppState,
    subject: &str,
    genesis: &str,
    write: bool,
) -> Result<(sqlx::Transaction<'static, sqlx::Postgres>, Membership), Refusal> {
    if !super::hmac_ok(genesis) {
        return Err(Refusal::not_found());
    }
    let pool = state.recovery.pool().ok_or_else(Refusal::unavailable)?;
    let mut tx = pool.begin().await.map_err(db)?;
    if write {
        // The lock list appends take (RecoveryStore::locked_root).
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(genesis)
            .execute(&mut *tx)
            .await
            .map_err(db)?;
    } else {
        sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ").execute(&mut *tx).await.map_err(db)?;
    }
    match store::list(&mut tx, genesis).await? {
        Some(list) if list.subject == subject => Ok((tx, list.log)),
        _ => Err(Refusal::not_found()),
    }
}

fn respond(result: Result<Value, Refusal>) -> Response {
    result.map(answer).unwrap_or_else(IntoResponse::into_response)
}

fn decode(wire: &SignedWire, what: &str) -> Result<Signed, Refusal> {
    let (statement, signature) = wire.decode().map_err(|why| Refusal::invalid(format!("{what}: {why}")))?;
    Ok(Signed { statement, signature })
}

fn typed<T: for<'de> Deserialize<'de>>(bytes: &[u8], max: usize) -> Result<T, Refusal> {
    let value = super::strict(bytes, max)?;
    if value.get("v").and_then(Value::as_u64) != Some(VERSION) {
        return Err(Refusal::invalid("v is 1"));
    }
    serde_json::from_value(value).map_err(|_| Refusal::invalid("an unknown field, or a field of another type"))
}

async fn json(headers: &HeaderMap, body: Body, max: usize) -> Result<Vec<u8>, Refusal> {
    let bytes = super::body(body, max).await?;
    super::json_body(headers)?;
    Ok(bytes)
}

// ---- What the Station holds, for a write ---------------------------------

/// What a commit or a grant upload is judged against, read under the list's lock.
pub(super) struct Held {
    pub directory: Option<store::StoredDirectory>,
    pub manifests: BTreeMap<Hmac, store::StoredManifest>,
    /// The rows of the scopes a commit's manifests name.
    pub rows: BTreeMap<Hmac, BTreeMap<Hmac, store::StoredRow>>,
    pub certificates: BTreeMap<String, Certificate>,
}

/// A commit's checked statements, ready to write.
pub(super) struct Plan {
    pub signed: Signed,
    pub directory: Directory,
    pub manifests: Vec<(Signed, Manifest)>,
    pub rows: Vec<CheckedRow>,
    pub grants: Vec<CheckedGrant>,
    /// Kids the held directory pinned that this one replaces (`None`: the index's).
    /// A kid is never used again, so their grants can never be served again.
    pub superseded: Vec<(Option<Hmac>, String)>,
}

pub(super) struct CheckedRow {
    pub signed: Signed,
    pub row: Row,
    pub value: String,
    pub name: String,
}

pub(super) struct CheckedGrant {
    pub signed: Signed,
    pub grant: Grant,
    pub sealed: SealedGrant,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Commit {
    #[allow(dead_code)]
    v: u64,
    /// SHA-256 of the directory statement this commit replaces; null for the first.
    pub base: Option<String>,
    pub directory: SignedWire,
    #[serde(default)]
    pub manifests: Vec<SignedWire>,
    #[serde(default)]
    pub rows: Vec<RowWire>,
    #[serde(default)]
    pub grants: Vec<super::GrantWire>,
}

/// A grant against the list's head and the certificates the Station holds: a
/// current host, the device key of its certificate, its sealed key the one it signs.
pub(super) fn check_grant(
    log: &Membership,
    certificates: &BTreeMap<String, Certificate>,
    newest: u64,
    wire: &super::GrantWire,
) -> Result<CheckedGrant, Refusal> {
    let signed = decode(&wire.signed, "grant")?;
    let encapped_key: [u8; 32] = base64(&wire.encapped_key)
        .map_err(|why| Refusal::invalid(format!("grant: {why}")))?
        .try_into()
        .map_err(|_| Refusal::invalid("grant: an encapped_key isn't 32 bytes"))?;
    let ciphertext = base64(&wire.ciphertext).map_err(|why| Refusal::invalid(format!("grant: {why}")))?;
    let grant = verify_grant_any_device(log, &signed.statement, &signed.signature)
        .map_err(|r| Refusal::rejected("grant", &r))?;
    let sealed = SealedGrant { encapped_key, ciphertext };
    if sealed.sealed_hash() != grant.sealed_hash {
        return Err(Refusal::invalid("grant: the sealed key isn't the one its statement signs"));
    }
    if log.host(&grant.device_id).is_none() {
        return Err(Refusal::conflict("grant: its device isn't a current host"));
    }
    let Some(certificate) = certificates.get(&grant.device_id).filter(|c| c.bound(log, &grant.device_id)) else {
        return Err(Refusal::conflict("grant: its host has no certificate on this Station"));
    };
    if certificate.device_pub != grant.device_pub {
        return Err(Refusal::conflict("grant: its device_pub isn't the host certificate's"));
    }
    if grant.dir_counter > newest {
        return Err(Refusal::conflict("grant: its dir_counter is above the directory"));
    }
    Ok(CheckedGrant { signed, grant, sealed })
}

/// The commit rules: a compare-and-swap on the directory, counters that only rise,
/// each changed manifest exactly its pin, each row exactly its manifest entry with
/// its `c1.` texts, every pin and listed name held, and grants as `check_grant`.
pub(super) fn check_commit(log: &Membership, held: &Held, commit: &Commit) -> Result<Plan, Refusal> {
    let signed = decode(&commit.directory, "directory")?;
    let directory = verify_directory(log, &signed.statement, &signed.signature)
        .map_err(|r| Refusal::rejected("directory", &r))?;
    let base = match &commit.base {
        None => None,
        Some(text) => Some(hmac(text).ok_or_else(|| Refusal::invalid("base isn't 64 lowercase hex characters"))?),
    };
    match (&held.directory, base) {
        (None, None) => {}
        (Some(current), Some(base)) if current.signed.hash() == Hash32(base) => {}
        _ => return Err(Refusal::conflict("the directory moved on; read it again")),
    }
    if directory.counter <= held.directory.as_ref().map_or(0, |d| d.directory.counter) {
        return Err(Refusal::conflict("the directory counter must rise"));
    }

    let mut manifests = BTreeMap::new();
    for wire in &commit.manifests {
        let signed = decode(wire, "manifest")?;
        let manifest = verify_manifest(log, &signed.statement, &signed.signature)
            .map_err(|r| Refusal::rejected("manifest", &r))?;
        let scope = manifest.scope_hmac.0;
        let Some(pin) = directory.pin(&manifest.scope_hmac) else {
            return Err(Refusal::invalid("a manifest its directory doesn't pin"));
        };
        if pin.manifest_counter != manifest.counter || pin.kid != manifest.kid || pin.manifest_hash != signed.hash() {
            return Err(Refusal::invalid("a manifest that isn't its directory's pin"));
        }
        if held.manifests.get(&scope).is_some_and(|m| manifest.counter <= m.manifest.counter) {
            return Err(Refusal::conflict("a manifest counter must rise"));
        }
        if manifests.insert(scope, (signed, manifest)).is_some() {
            return Err(Refusal::invalid("a scope's manifest twice"));
        }
    }
    // A pin the commit doesn't carry must be one the held directory has: a scope it
    // dropped kept its manifest but not its rows.
    for pin in &directory.entries {
        let kept = held.directory.as_ref().and_then(|d| d.directory.pin(&pin.scope_hmac)) == Some(pin)
            && held.manifests.get(&pin.scope_hmac.0).is_some_and(|m| store::pinned(&directory, m));
        if !manifests.contains_key(&pin.scope_hmac.0) && !kept {
            return Err(Refusal::conflict("a pin names a manifest this Station doesn't hold"));
        }
    }

    let mut rows: BTreeMap<(Hmac, Hmac), CheckedRow> = BTreeMap::new();
    for wire in &commit.rows {
        let signed = decode(&wire.row, "row")?;
        let value = wire.value.clone().ok_or_else(|| Refusal::invalid("a row without its value"))?;
        let row = verify_row(log, &signed.statement, &signed.signature, Some(&value))
            .map_err(|r| Refusal::rejected("row", &r))?;
        let Some((_, manifest)) = manifests.get(&row.scope_hmac.0) else {
            return Err(Refusal::invalid("a row without its scope's manifest"));
        };
        if !store::listed(manifest, &row) {
            return Err(Refusal::invalid("a row that isn't its manifest entry"));
        }
        let name = C1::parse(&wire.name).map_err(|r| Refusal::rejected("row name", &r))?;
        if name.kid() != row.kid || ct_hash(&wire.name) != row.name_ct_hash {
            return Err(Refusal::invalid("a display name that isn't its row's"));
        }
        let key = (row.scope_hmac.0, row.name_hmac.0);
        if rows.insert(key, CheckedRow { signed, row, value, name: wire.name.clone() }).is_some() {
            return Err(Refusal::invalid("a row twice"));
        }
    }
    for (scope, (_, manifest)) in &manifests {
        for entry in &manifest.entries {
            let held_row = held.rows.get(scope).and_then(|r| r.get(&entry.name_hmac.0));
            if !rows.contains_key(&(*scope, entry.name_hmac.0)) && !held_row.is_some_and(|r| store::listed(manifest, &r.row)) {
                return Err(Refusal::invalid("a manifest lists a name with no row"));
            }
        }
    }

    let grants = commit
        .grants
        .iter()
        .map(|g| check_grant(log, &held.certificates, directory.counter, g))
        .collect::<Result<Vec<_>, _>>()?;
    let mut superseded = Vec::new();
    if let Some(held) = &held.directory {
        if held.directory.index_kid != directory.index_kid {
            superseded.push((None, held.directory.index_kid.clone()));
        }
        for pin in &held.directory.entries {
            if directory.pin(&pin.scope_hmac).is_some_and(|now| now.kid != pin.kid) {
                superseded.push((Some(pin.scope_hmac.0), pin.kid.clone()));
            }
        }
    }
    Ok(Plan {
        signed,
        directory,
        manifests: manifests.into_values().collect(),
        rows: rows.into_values().collect(),
        grants,
        superseded,
    })
}

async fn hold(conn: &mut PgConnection, genesis: &str, scopes: &[Hmac]) -> Result<Held, Refusal> {
    let mut rows = BTreeMap::new();
    for scope in scopes {
        rows.insert(*scope, store::rows(conn, genesis, scope, None).await?);
    }
    Ok(Held {
        directory: store::directory(conn, genesis).await?,
        manifests: store::manifests(conn, genesis, None).await?,
        rows,
        certificates: store::certificates(conn, genesis, None).await?,
    })
}

async fn write_grants(conn: &mut PgConnection, genesis: &str, grants: &[CheckedGrant]) -> Result<(), Refusal> {
    for g in grants {
        // The highest dir_counter of a (device, type, scope, kid) stays; a tie is the same key resealed.
        sqlx::query(
            "INSERT INTO cred_grants (genesis_hash, device_id, grant_type, scope_hmac, kid, dir_counter, statement,
                                      signature, encapped_key, ciphertext)
             VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)
             ON CONFLICT (genesis_hash, device_id, grant_type, scope_hmac, kid) DO UPDATE SET
               dir_counter=EXCLUDED.dir_counter, statement=EXCLUDED.statement, signature=EXCLUDED.signature,
               encapped_key=EXCLUDED.encapped_key, ciphertext=EXCLUDED.ciphertext
             WHERE cred_grants.dir_counter <= EXCLUDED.dir_counter",
        )
        .bind(genesis)
        .bind(&g.grant.device_id)
        .bind(g.grant.grant_type.as_str())
        .bind(g.grant.scope_hmac.map(|s| s.0.to_vec()).unwrap_or_default())
        .bind(&g.grant.kid)
        .bind(g.grant.dir_counter as i64)
        .bind(&g.signed.statement)
        .bind(&g.signed.signature)
        .bind(g.sealed.encapped_key.to_vec())
        .bind(&g.sealed.ciphertext)
        .execute(&mut *conn)
        .await
        .map_err(db)?;
    }
    Ok(())
}

async fn apply(conn: &mut PgConnection, genesis: &str, plan: &Plan) -> Result<(), Refusal> {
    let now = chrono::Utc::now().timestamp_millis();
    sqlx::query(
        "INSERT INTO cred_directory (genesis_hash, counter, statement, signature, committed_at) VALUES ($1,$2,$3,$4,$5)
         ON CONFLICT (genesis_hash) DO UPDATE SET counter=EXCLUDED.counter, statement=EXCLUDED.statement,
           signature=EXCLUDED.signature, committed_at=EXCLUDED.committed_at",
    )
    .bind(genesis)
    .bind(plan.directory.counter as i64)
    .bind(&plan.signed.statement)
    .bind(&plan.signed.signature)
    .bind(now)
    .execute(&mut *conn)
    .await
    .map_err(db)?;
    for (signed, manifest) in &plan.manifests {
        sqlx::query(
            "INSERT INTO cred_manifests (genesis_hash, scope_hmac, counter, kid, statement, signature) VALUES ($1,$2,$3,$4,$5,$6)
             ON CONFLICT (genesis_hash, scope_hmac) DO UPDATE SET counter=EXCLUDED.counter, kid=EXCLUDED.kid,
               statement=EXCLUDED.statement, signature=EXCLUDED.signature",
        )
        .bind(genesis)
        .bind(manifest.scope_hmac.0.to_vec())
        .bind(manifest.counter as i64)
        .bind(&manifest.kid)
        .bind(&signed.statement)
        .bind(&signed.signature)
        .execute(&mut *conn)
        .await
        .map_err(db)?;
        let listed: Vec<Vec<u8>> = manifest.entries.iter().map(|e| e.name_hmac.0.to_vec()).collect();
        sqlx::query("DELETE FROM cred_rows WHERE genesis_hash=$1 AND scope_hmac=$2 AND NOT (name_hmac = ANY($3))")
            .bind(genesis)
            .bind(manifest.scope_hmac.0.to_vec())
            .bind(listed)
            .execute(&mut *conn)
            .await
            .map_err(db)?;
    }
    // A scope the directory no longer pins keeps its manifest (its counter goes on) but not its rows.
    let pinned: Vec<Vec<u8>> = plan.directory.entries.iter().map(|p| p.scope_hmac.0.to_vec()).collect();
    sqlx::query("DELETE FROM cred_rows WHERE genesis_hash=$1 AND NOT (scope_hmac = ANY($2))")
        .bind(genesis)
        .bind(&pinned)
        .execute(&mut *conn)
        .await
        .map_err(db)?;
    for r in &plan.rows {
        sqlx::query(
            "INSERT INTO cred_rows (genesis_hash, scope_hmac, name_hmac, version, kid, value, name, statement, signature)
             VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)
             ON CONFLICT (genesis_hash, scope_hmac, name_hmac) DO UPDATE SET version=EXCLUDED.version, kid=EXCLUDED.kid,
               value=EXCLUDED.value, name=EXCLUDED.name, statement=EXCLUDED.statement, signature=EXCLUDED.signature",
        )
        .bind(genesis)
        .bind(r.row.scope_hmac.0.to_vec())
        .bind(r.row.name_hmac.0.to_vec())
        .bind(r.row.version as i64)
        .bind(&r.row.kid)
        .bind(&r.value)
        .bind(&r.name)
        .bind(&r.signed.statement)
        .bind(&r.signed.signature)
        .execute(&mut *conn)
        .await
        .map_err(db)?;
    }
    // Grants at a kid a rotation replaced. A grant at a kid not pinned yet stays:
    // it is served once a directory pins its kid.
    for (scope, kid) in &plan.superseded {
        sqlx::query("DELETE FROM cred_grants WHERE genesis_hash=$1 AND grant_type=$2 AND scope_hmac=$3 AND kid=$4")
            .bind(genesis)
            .bind(if scope.is_some() { "scope" } else { "index" })
            .bind(scope.map(|s| s.to_vec()).unwrap_or_default())
            .bind(kid)
            .execute(&mut *conn)
            .await
            .map_err(db)?;
    }
    write_grants(conn, genesis, &plan.grants).await
}

pub(crate) async fn commit(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    respond(
        async {
            let subject = owner(&state, &headers, &genesis).await?;
            let commit: Commit = typed(&json(&headers, body, MAX_COMMIT).await?, MAX_COMMIT)?;
            let (mut tx, log) = open(&state, &subject, &genesis, true).await?;
            let scopes: Vec<Hmac> = commit
                .manifests
                .iter()
                .filter_map(|m| m.decode().ok())
                .filter_map(|(statement, _)| Manifest::parse(&statement).ok())
                .map(|m| m.scope_hmac.0)
                .collect::<BTreeSet<_>>()
                .into_iter()
                .collect();
            let held = hold(&mut tx, &genesis, &scopes).await?;
            let plan = check_commit(&log, &held, &commit)?;
            apply(&mut tx, &genesis, &plan).await?;
            tx.commit().await.map_err(db)?;
            Ok(json!({"v": VERSION, "counter": plan.directory.counter, "hash": plan.signed.hash().to_hex()}))
        }
        .await,
    )
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Grants {
    #[allow(dead_code)]
    v: u64,
    grants: Vec<super::GrantWire>,
}

/// New hosts' grants, and backfills, at or below the Station's directory.
pub(crate) async fn grants(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    respond(
        async {
            let subject = owner(&state, &headers, &genesis).await?;
            let upload: Grants = typed(&json(&headers, body, MAX_COMMIT).await?, MAX_COMMIT)?;
            if upload.grants.is_empty() || upload.grants.len() > MAX_GRANTS {
                return Err(Refusal::invalid(format!("1 to {MAX_GRANTS} grants a request")));
            }
            let (mut tx, log) = open(&state, &subject, &genesis, true).await?;
            let Some(directory) = store::directory(&mut tx, &genesis).await? else {
                return Err(Refusal::conflict("no directory yet"));
            };
            let certificates = store::certificates(&mut tx, &genesis, None).await?;
            let checked = upload
                .grants
                .iter()
                .map(|g| check_grant(&log, &certificates, directory.directory.counter, g))
                .collect::<Result<Vec<_>, _>>()?;
            write_grants(&mut tx, &genesis, &checked).await?;
            tx.commit().await.map_err(db)?;
            Ok(json!({"v": VERSION}))
        }
        .await,
    )
}

// ---- Host certificates ----------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct CertificateUpload {
    #[allow(dead_code)]
    v: u64,
    pub certificate: SignedWire,
    pub host_channel_pub: String,
    pub nonce_a: String,
    pub nonce_s: String,
}

fn bytes32(text: &str, what: &str) -> Result<[u8; 32], Refusal> {
    base64(text)
        .ok()
        .and_then(|b| b.try_into().ok())
        .ok_or_else(|| Refusal::invalid(format!("{what} isn't 32 bytes of standard base64")))
}

/// A host's `atem-device-verified-v1` with its ceremony values, as a sealing
/// manager will check it: the host current, the certificate naming it, its
/// `host_channel_pub` the newest `add_host`'s key, the transcript recomputed, and
/// signed by the P-256 key of the `add_host`'s signer. An upload is a new write, so that
/// signer must still be a current manager: a removed one's key can't replace a certificate.
pub(super) fn check_certificate(log: &Membership, device: &str, upload: &CertificateUpload) -> Result<Certificate, Refusal> {
    let signed = decode(&upload.certificate, "certificate")?;
    let host_channel_pub = bytes32(&upload.host_channel_pub, "host_channel_pub")?;
    let nonce_a = bytes32(&upload.nonce_a, "nonce_a")?;
    let nonce_s = bytes32(&upload.nonce_s, "nonce_s")?;
    let fields = dec(&signed.statement).map_err(|_| Refusal::invalid("a certificate that doesn't decode"))?;
    let [label, account, sign_gen, device_id, device_pub, device_sign_pub, unlock_auth_pub, transcript, epoch] =
        fields.as_slice()
    else {
        return Err(Refusal::invalid("a certificate of another shape"));
    };
    if *label != CERTIFICATE_LABEL
        || sign_gen.len() != 8
        || epoch.len() != 8
        || [device_pub, device_sign_pub, unlock_auth_pub, transcript].iter().any(|f| f.len() != 32)
        || enc(&fields) != signed.statement
    {
        return Err(Refusal::invalid("a certificate of another shape"));
    }
    if *account != log.account_id().as_bytes() {
        return Err(Refusal::invalid("a certificate for another account"));
    }
    if *device_id != device.as_bytes() {
        return Err(Refusal::invalid("a certificate for another host"));
    }
    let Some(host) = log.host(device) else {
        return Err(Refusal::conflict("this host isn't current"));
    };
    if host.host_key.as_bytes() != host_channel_pub.as_slice() {
        return Err(Refusal::conflict("host_channel_pub isn't the key of this host's newest add_host"));
    }
    let commitment = Hash32::of_enc(&[b"atem-verify-commit-v1".as_slice(), device_pub, device_sign_pub,
        unlock_auth_pub, &host_channel_pub, &nonce_a]);
    let expected = Hash32::of_enc(&[b"atem-verify-transcript-v1".as_slice(), &commitment.0, &nonce_a, &nonce_s]);
    if expected.0.as_slice() != *transcript {
        return Err(Refusal::invalid("the transcript isn't this ceremony's"));
    }
    let added = log
        .entries()
        .iter()
        .rev()
        .find(|e| matches!(&e.action, Action::AddHost { host } if host.host_id == device))
        .ok_or_else(|| Refusal::conflict("this host isn't current"))?;
    // Ids are never reused and no entry changes a key, so the current key is the one it had then.
    let key = signer_key(log, &added.signer).map_err(|r| Refusal::rejected("certificate", &r))?;
    if key.verify_raw(&signed.statement, &signed.signature).is_err() {
        return Err(Refusal::invalid("the certificate isn't signed by the manager that added this host"));
    }
    Ok(Certificate {
        host_trust_gen: host.host_trust_gen,
        device_pub: device_pub.to_vec().try_into().map_err(|_| Refusal::invalid("device_pub"))?,
        signed,
        host_channel_pub,
        nonce_a,
        nonce_s,
        uploaded_at: chrono::Utc::now().timestamp_millis() as u64,
    })
}

fn certificate_json(c: &Certificate) -> Value {
    use base64::{engine::general_purpose::STANDARD, Engine};
    json!({
        "host_trust_gen": c.host_trust_gen,
        "certificate": c.signed.wire(),
        "host_channel_pub": STANDARD.encode(c.host_channel_pub),
        "nonce_a": STANDARD.encode(c.nonce_a),
        "nonce_s": STANDARD.encode(c.nonce_s),
        "uploaded_at": c.uploaded_at,
    })
}

/// A host's certificate and ceremony values, from a fresh verification or the
/// verifying manager's own record of an older one (a backfill).
pub(crate) async fn certificate(
    State(state): State<AppState>,
    Path((genesis, device)): Path<(String, String)>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    respond(
        async {
            let subject = owner(&state, &headers, &genesis).await?;
            if !id_ok(&device) {
                return Err(Refusal::invalid("a host id outside the device list's id rule"));
            }
            let upload: CertificateUpload = typed(&json(&headers, body, MAX_REQUEST).await?, MAX_REQUEST)?;
            let (mut tx, log) = open(&state, &subject, &genesis, true).await?;
            let checked = check_certificate(&log, &device, &upload)?;
            let previous = store::certificates(&mut tx, &genesis, Some(&device)).await?.remove(&device);
            if previous.is_some_and(|p| p.device_pub != checked.device_pub) {
                // Grants sealed to an older device key can never open again.
                sqlx::query("DELETE FROM cred_grants WHERE genesis_hash=$1 AND device_id=$2")
                    .bind(&genesis)
                    .bind(&device)
                    .execute(&mut *tx)
                    .await
                    .map_err(db)?;
            }
            sqlx::query(
                "INSERT INTO cred_devices (genesis_hash, device_id, host_trust_gen, device_pub, certificate, signature,
                                           host_channel_pub, nonce_a, nonce_s, uploaded_at)
                 VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)
                 ON CONFLICT (genesis_hash, device_id) DO UPDATE SET host_trust_gen=EXCLUDED.host_trust_gen,
                   device_pub=EXCLUDED.device_pub, certificate=EXCLUDED.certificate, signature=EXCLUDED.signature,
                   host_channel_pub=EXCLUDED.host_channel_pub, nonce_a=EXCLUDED.nonce_a, nonce_s=EXCLUDED.nonce_s,
                   uploaded_at=EXCLUDED.uploaded_at",
            )
            .bind(&genesis)
            .bind(&device)
            .bind(checked.host_trust_gen as i64)
            .bind(checked.device_pub.to_vec())
            .bind(&checked.signed.statement)
            .bind(&checked.signed.signature)
            .bind(checked.host_channel_pub.to_vec())
            .bind(checked.nonce_a.to_vec())
            .bind(checked.nonce_s.to_vec())
            .bind(checked.uploaded_at as i64)
            .execute(&mut *tx)
            .await
            .map_err(db)?;
            tx.commit().await.map_err(db)?;
            Ok(json!({"v": VERSION, "device": certificate_json(&checked)}))
        }
        .await,
    )
}

/// Every current host's certificate still bound to its newest `add_host`.
pub(crate) async fn devices(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
) -> Response {
    respond(
        async {
            let (mut tx, log) = open(&state, &login(&state, &headers).await?, &genesis, false).await?;
            let devices: Map<String, Value> = store::certificates(&mut tx, &genesis, None)
                .await?
                .into_iter()
                .filter(|(id, c)| c.bound(&log, id))
                .map(|(id, c)| (id, certificate_json(&c)))
                .collect();
            Ok(json!({"v": VERSION, "devices": devices}))
        }
        .await,
    )
}

// ---- Reads ----------------------------------------------------------------

/// The newest directory and every manifest held, pinned or not (a removed
/// scope's counter goes on from its last manifest).
pub(crate) async fn read_state(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
) -> Response {
    respond(
        async {
            let (mut tx, _) = open(&state, &login(&state, &headers).await?, &genesis, false).await?;
            let directory = store::directory(&mut tx, &genesis).await?;
            let manifests: Map<String, Value> = store::manifests(&mut tx, &genesis, None)
                .await?
                .into_iter()
                .map(|(scope, m)| (hex(&scope), json!(m.signed.wire())))
                .collect();
            Ok(json!({"v": VERSION, "directory": directory.map(|d| d.signed.wire()), "manifests": manifests}))
        }
        .await,
    )
}

/// A manager's row read: `{"v":1,"form":"names"|"values","scope","names":[…]}`,
/// values only for `values` (1 to 64 names; 1 to 1024 for `names`).
#[derive(Debug, PartialEq, Eq)]
pub(super) struct RowRead {
    pub values: bool,
    pub scope: Hmac,
    pub names: Vec<Hmac>,
}

pub(super) fn parse_rows(bytes: &[u8]) -> Result<RowRead, Refusal> {
    let value = super::strict(bytes, MAX_REQUEST)?;
    let object = value.as_object().ok_or_else(|| Refusal::invalid("not a JSON object"))?;
    let values = match object.get("form").and_then(Value::as_str) {
        Some("names") => false,
        Some("values") => true,
        _ => return Err(Refusal::invalid("an unknown form")),
    };
    if object.keys().any(|k| !["v", "form", "scope", "names"].contains(&k.as_str())) {
        return Err(Refusal::invalid("an unknown field"));
    }
    if object.get("v").and_then(Value::as_u64) != Some(VERSION) {
        return Err(Refusal::invalid("v is 1"));
    }
    let scope = object
        .get("scope")
        .and_then(Value::as_str)
        .and_then(hmac)
        .ok_or_else(|| Refusal::invalid("scope isn't 64 lowercase hex characters"))?;
    let names: Vec<Hmac> = object
        .get("names")
        .and_then(Value::as_array)
        .and_then(|a| a.iter().map(|n| n.as_str().and_then(hmac)).collect::<Option<Vec<_>>>())
        .ok_or_else(|| Refusal::invalid("names aren't 64 lowercase hex characters each"))?;
    let most = if values { MAX_VALUES } else { super::host::MAX_NAMES };
    if names.is_empty() || names.len() > most {
        return Err(Refusal::invalid(format!("1 to {most} hmacs a request")));
    }
    if names.iter().collect::<BTreeSet<_>>().len() != names.len() {
        return Err(Refusal::invalid("an hmac asked twice"));
    }
    Ok(RowRead { values, scope, names })
}

/// A scope's rows held, with their values only for `values`.
pub(crate) async fn read_rows(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    respond(
        async {
            let subject = owner(&state, &headers, &genesis).await?;
            let read = parse_rows(&json(&headers, body, MAX_REQUEST).await?)?;
            let (mut tx, _) = open(&state, &subject, &genesis, false).await?;
            let rows: Map<String, Value> = store::rows(&mut tx, &genesis, &read.scope, Some(&read.names))
                .await?
                .into_iter()
                .map(|(name, r)| {
                    let wire = RowWire { row: r.signed.wire(), value: read.values.then_some(r.value), name: r.name };
                    (hex(&name), json!(wire))
                })
                .collect();
            Ok(json!({"v": VERSION, "rows": rows}))
        }
        .await,
    )
}

#[derive(Debug, Deserialize)]
pub(crate) struct After {
    after: Option<String>,
}

/// The fetch log in `seq` order: which host fetched which version, first and last
/// when, and how often. An entry fetched again moves to the end, so paging on
/// `next` sees each change.
pub(crate) async fn fetches(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    Query(after): Query<After>,
    headers: HeaderMap,
) -> Response {
    respond(
        async {
            let after = match after.after.as_deref() {
                None => 0,
                Some(text) => text.parse::<i64>().ok().filter(|n| *n >= 0).ok_or_else(|| Refusal::invalid("after isn't a fetch seq"))?,
            };
            let (mut tx, _) = open(&state, &login(&state, &headers).await?, &genesis, false).await?;
            type Found = (i64, String, Vec<u8>, Vec<u8>, i64, i64, i64, i64);
            let found: Vec<Found> = sqlx::query_as(
                "SELECT seq, device_id, scope_hmac, name_hmac, version, first_at, last_at, count FROM cred_fetch_log
                 WHERE genesis_hash=$1 AND seq>$2 ORDER BY seq LIMIT $3",
            )
            .bind(&genesis)
            .bind(after)
            .bind(FETCH_PAGE)
            .fetch_all(&mut *tx)
            .await
            .map_err(db)?;
            let next = (found.len() as i64 == FETCH_PAGE).then(|| found.last().map(|f| f.0)).flatten();
            let fetches: Vec<Value> = found
                .into_iter()
                .map(|(seq, device, scope, name, version, first, last, count)| {
                    json!({"seq": seq, "device_id": device, "scope": hex(&scope), "name": hex(&name), "version": version,
                        "first_at": first, "last_at": last, "count": count})
                })
                .collect();
            Ok(json!({"v": VERSION, "fetches": fetches, "next": next}))
        }
        .await,
    )
}
