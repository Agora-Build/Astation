//! A host's two routes: `GET /api/cred/v1/device` and `POST /api/cred/v1/read`,
//! with its pairing session and `?id=<atem_device_id>`. The session's host is the
//! managers' claim (`relayBind`), judged at the Station's device-list head.
use super::store::{self, Hmac};
use super::{answer, db, hex, hmac, Refusal, RowWire, MAX_REQUEST, VERSION};
use crate::AppState;
use atem_client::credentials::statements::Directory;
use atem_client::membership::Membership;
use axum::{
    body::Body,
    extract::{Query, State},
    http::{HeaderMap, Uri},
    response::{IntoResponse, Response},
};
use serde_json::{json, Map, Value};
use sqlx::PgConnection;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::Mutex;

pub(crate) const MAX_SCOPES: usize = 64;
pub(crate) const MAX_NAMES: usize = 1024;
/// Requests a minute for one host, across both routes and every replica.
pub(crate) const DEVICE_LIMIT_PER_MINUTE: u64 = 600;
/// A value read's tries when concurrent reads of one value contend for its log entry.
const READ_ATTEMPTS: u32 = 8;

/// One `POST read`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Form {
    Manifests(Vec<Hmac>),
    Names(Hmac, Vec<Hmac>),
    Value(Hmac, Hmac),
}

/// A `POST read` body as the agreed wire reads it, with the same refusals as
/// Atem's `wire::parse_request`: strict JSON, exactly its form's fields, `v` 1,
/// 64 lowercase hex characters each, 1 to 64 scopes or 1 to 1024 names, none twice.
pub(super) fn parse(bytes: &[u8]) -> Result<Form, Refusal> {
    let value = super::strict(bytes, MAX_REQUEST)?;
    let object = value.as_object().ok_or_else(|| Refusal::invalid("not a JSON object"))?;
    let fields: &[&str] = match object.get("form").and_then(Value::as_str) {
        Some("manifests") => &["v", "form", "scopes"],
        Some("names") => &["v", "form", "scope", "names"],
        Some("value") => &["v", "form", "scope", "name"],
        _ => return Err(Refusal::invalid("an unknown form")),
    };
    if object.keys().any(|k| !fields.contains(&k.as_str())) {
        return Err(Refusal::invalid("an unknown field"));
    }
    if fields.iter().any(|f| !object.contains_key(*f)) {
        return Err(Refusal::invalid("a field of another type"));
    }
    if object["v"].as_u64() != Some(VERSION) {
        return Err(if object["v"].is_u64() { Refusal::invalid("v is 1") } else { Refusal::invalid("a field of another type") });
    }
    let text = |key: &str| object[key].as_str().ok_or_else(|| Refusal::invalid("a field of another type"));
    let list = |key: &str| -> Result<Vec<&str>, Refusal> {
        object[key]
            .as_array()
            .and_then(|a| a.iter().map(Value::as_str).collect::<Option<Vec<_>>>())
            .ok_or_else(|| Refusal::invalid("a field of another type"))
    };
    let one = |text: &str| hmac(text).ok_or_else(|| Refusal::invalid("an hmac isn't 64 lowercase hex characters"));
    let many = |texts: Vec<&str>, most: usize| -> Result<Vec<Hmac>, Refusal> {
        if texts.is_empty() || texts.len() > most {
            return Err(Refusal::invalid(format!("1 to {most} hmacs a request")));
        }
        let hmacs = texts.into_iter().map(one).collect::<Result<Vec<_>, _>>()?;
        if hmacs.iter().collect::<BTreeSet<_>>().len() != hmacs.len() {
            return Err(Refusal::invalid("an hmac asked twice"));
        }
        Ok(hmacs)
    };
    match object["form"].as_str() {
        Some("manifests") => Ok(Form::Manifests(many(list("scopes")?, MAX_SCOPES)?)),
        Some("names") => {
            let scope = one(text("scope")?)?;
            Ok(Form::Names(scope, many(list("names")?, MAX_NAMES)?))
        }
        _ => Ok(Form::Value(one(text("scope")?)?, one(text("name")?)?)),
    }
}

/// The caller: its session's bound host and device list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Caller {
    pub data_account: String,
    pub host: String,
    pub genesis: String,
}

fn session(headers: &HeaderMap) -> Option<&str> {
    let auth = headers.get("authorization")?.to_str().ok()?;
    let id = auth.strip_prefix("session ").or_else(|| auth.strip_prefix("Session "))?.trim();
    (!id.is_empty()).then_some(id)
}

/// `?id=`, percent-decoded, given exactly once.
fn device_id(uri: &Uri) -> Result<String, Refusal> {
    let Query(pairs) = Query::<Vec<(String, String)>>::try_from_uri(uri)
        .map_err(|_| Refusal::invalid("a query that doesn't decode"))?;
    let mut ids = pairs.into_iter().filter(|(k, _)| k == "id").map(|(_, v)| v);
    match (ids.next(), ids.next()) {
        (Some(id), None) => Ok(id),
        (None, _) => Err(Refusal::invalid("missing ?id=")),
        _ => Err(Refusal::invalid("?id= given twice")),
    }
}

pub(super) async fn caller(state: &AppState, headers: &HeaderMap, uri: &Uri) -> Result<Caller, Refusal> {
    let session = session(headers).ok_or_else(Refusal::unauthorized)?;
    let id = device_id(uri)?;
    let bound = state
        .identity
        .resolve_session(session, chrono::Utc::now().timestamp())
        .await
        .map_err(|e| {
            tracing::error!("credentials: resolving a session: {}", e);
            Refusal::unavailable()
        })?
        .ok_or_else(Refusal::unauthorized)?;
    let host = bound.host;
    if host.host.as_bytes() != id.as_bytes() {
        return Err(Refusal::forbidden("?id= isn't this session's host"));
    }
    let data_account = state.accounts.resolve_data_account(&bound.astation_id).await.map_err(|e| {
        tracing::error!("credentials: resolving a data account: {}", e);
        Refusal::unavailable()
    })?;
    Ok(Caller { data_account, host: host.host, genesis: host.genesis })
}

/// Judged at the Station's device-list head: the bound host must be a current
/// host of a list of the session's data account, and never a member.
async fn admit(conn: &mut PgConnection, caller: &Caller) -> Result<Membership, Refusal> {
    let Some(list) = store::list(conn, &caller.genesis).await? else {
        return Err(Refusal::forbidden("this session's device list isn't on this Station"));
    };
    if list.log.account_id() != caller.data_account {
        return Err(Refusal::forbidden("this session's device list is another account's"));
    }
    if caller.host.starts_with("svc-") || list.log.member(&caller.host).is_some() {
        return Err(Refusal::forbidden("a service or a manager reads through its own routes"));
    }
    if list.log.host(&caller.host).is_none() {
        return Err(Refusal::forbidden("this session's host isn't current in its device list"));
    }
    Ok(list.log)
}

/// One replica's window when no shared limiter runs (a single instance, or Redis
/// down): the per-IP governor still applies in front of it.
static LOCAL: Mutex<Option<Windows>> = Mutex::new(None);
static FALLBACK_WARNED: AtomicI64 = AtomicI64::new(i64::MIN);

#[derive(Default)]
struct Windows {
    /// The minute past windows were last dropped in: at most one sweep a minute.
    swept: i64,
    counts: HashMap<String, (i64, u64)>,
}

pub(super) fn local_hit(key: &str, now: i64) -> crate::cluster::ratelimit::RateDecision {
    let minute = now.div_euclid(60);
    let mut guard = LOCAL.lock().unwrap_or_else(|e| e.into_inner());
    let windows = guard.get_or_insert_with(Windows::default);
    if windows.swept != minute && windows.counts.len() > 10_000 {
        windows.counts.retain(|_, (m, _)| *m == minute);
        windows.swept = minute;
    }
    let window = windows.counts.entry(key.to_string()).or_insert((minute, 0));
    if window.0 != minute {
        *window = (minute, 0);
    }
    window.1 += 1;
    crate::cluster::ratelimit::window_decision(window.1, DEVICE_LIMIT_PER_MINUTE, now)
}

async fn limit(state: &AppState, caller: &Caller) -> Result<(), Refusal> {
    use crate::cluster::ratelimit::RateDecision;
    let key = format!("{}/{}", caller.genesis, caller.host);
    let now = chrono::Utc::now().timestamp();
    let limiter = state.relay.rate_limiter();
    let decision = if limiter.backend_name() == "memory" {
        local_hit(&key, now)
    } else {
        match limiter.hit("cred-device", &key, DEVICE_LIMIT_PER_MINUTE, now).await {
            Ok(decision) => decision,
            Err(e) => {
                // Once a minute: each replica then counts on its own.
                if FALLBACK_WARNED.swap(now.div_euclid(60), Ordering::Relaxed) != now.div_euclid(60) {
                    tracing::warn!("credentials: shared device limit unavailable, each replica limits alone: {}", e);
                }
                local_hit(&key, now)
            }
        }
    };
    match decision {
        RateDecision::Allowed => Ok(()),
        RateDecision::Limited { retry_after_secs } => Err(Refusal::rate_limited(retry_after_secs)),
    }
}

async fn begin(state: &AppState) -> Result<sqlx::Transaction<'static, sqlx::Postgres>, Refusal> {
    let pool = state.recovery.pool().ok_or_else(Refusal::unavailable)?;
    let mut tx = pool.begin().await.map_err(db)?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ").execute(&mut *tx).await.map_err(db)?;
    Ok(tx)
}

/// This host's grants at the directory's current kids, sealed to the device key of
/// its certificate: a host removed and added again has none until it is verified again.
async fn served_grants(
    conn: &mut PgConnection,
    caller: &Caller,
    log: &Membership,
    directory: &Directory,
) -> Result<Vec<store::StoredGrant>, Refusal> {
    let certificate = store::certificates(conn, &caller.genesis, Some(&caller.host))
        .await?
        .remove(&caller.host)
        .filter(|c| c.bound(log, &caller.host));
    let Some(certificate) = certificate else { return Ok(Vec::new()) };
    Ok(store::grants(conn, &caller.genesis, &caller.host)
        .await?
        .into_iter()
        .filter(|g| {
            g.grant.device_id == caller.host
                && g.grant.device_pub == certificate.device_pub
                && store::current(directory, &g.grant)
        })
        .collect())
}

/// `GET device`'s body: the newest directory, this host's grants at its current
/// kids, and its newest lock statement (host-lock-station.md, section 1).
async fn device_answer(conn: &mut PgConnection, caller: &Caller, log: &Membership) -> Result<Value, Refusal> {
    let lock = crate::remote_api::recovery::host_lock::stored(conn, &caller.genesis, &caller.host).await.map_err(db)?;
    let Some(stored) = store::directory(conn, &caller.genesis).await? else {
        return Ok(json!({"v": VERSION, "directory": null, "grants": [], "lock": lock}));
    };
    let grants: Vec<_> = served_grants(conn, caller, log, &stored.directory).await?.iter().map(|g| g.wire()).collect();
    Ok(json!({"v": VERSION, "directory": stored.signed.wire(), "grants": grants, "lock": lock}))
}

/// Why a read's transaction ended without an answer.
enum Fault {
    Refused(Refusal),
    /// A concurrent read recorded the same fetch after this one's snapshot.
    Contended,
}

impl From<Refusal> for Fault {
    fn from(refusal: Refusal) -> Self {
        Fault::Refused(refusal)
    }
}

fn logged(error: sqlx::Error) -> Fault {
    let code = error.as_database_error().and_then(|e| e.code());
    if matches!(code.as_deref(), Some("40001" | "40P01")) {
        Fault::Contended
    } else {
        Fault::Refused(db(error))
    }
}

/// `POST read`'s body. A value read records its fetch in the caller's transaction.
async fn read_answer(conn: &mut PgConnection, caller: &Caller, log: &Membership, form: &Form) -> Result<Value, Fault> {
    let mut body = Map::new();
    body.insert("v".into(), json!(VERSION));
    let Some(stored) = store::directory(conn, &caller.genesis).await? else { return Ok(Value::Object(body)) };
    let directory = &stored.directory;
    let granted: BTreeSet<Hmac> = served_grants(conn, caller, log, directory)
        .await?
        .into_iter()
        .filter_map(|g| g.grant.scope_hmac.map(|s| s.0))
        .collect();
    let scopes: Vec<Hmac> = match form {
        Form::Manifests(scopes) => scopes.clone(),
        Form::Names(scope, _) | Form::Value(scope, _) => vec![*scope],
    };
    let readable: Vec<Hmac> = scopes.into_iter().filter(|s| granted.contains(s)).collect();
    let manifests: BTreeMap<_, _> = store::manifests(conn, &caller.genesis, Some(&readable))
        .await?
        .into_iter()
        .filter(|(_, m)| store::pinned(directory, m))
        .collect();
    match form {
        Form::Manifests(_) => {
            let served: Map<String, Value> =
                manifests.iter().map(|(scope, m)| (hex(scope), json!(m.signed.wire()))).collect();
            if !served.is_empty() {
                body.insert("manifests".into(), Value::Object(served));
            }
        }
        Form::Names(scope, names) => {
            if let Some(manifest) = manifests.get(scope) {
                let rows = store::rows(conn, &caller.genesis, scope, Some(names)).await?;
                insert_rows(&mut body, rows.into_iter().filter(|(_, r)| store::listed(&manifest.manifest, &r.row)), false);
            }
        }
        Form::Value(scope, name) => {
            if let Some(manifest) = manifests.get(scope) {
                let rows = store::rows(conn, &caller.genesis, scope, Some(&[*name])).await?;
                let served: Vec<_> = rows.into_iter().filter(|(_, r)| store::listed(&manifest.manifest, &r.row)).collect();
                let now = chrono::Utc::now().timestamp_millis();
                for (_, row) in &served {
                    sqlx::query(
                        "INSERT INTO cred_fetch_log (genesis_hash, device_id, scope_hmac, name_hmac, version, first_at, last_at, count)
                         VALUES ($1,$2,$3,$4,$5,$6,$6,1)
                         ON CONFLICT (genesis_hash, device_id, scope_hmac, name_hmac, version) DO UPDATE SET
                           last_at = GREATEST(cred_fetch_log.last_at, EXCLUDED.last_at), count = cred_fetch_log.count + 1,
                           seq = nextval('cred_fetch_log_seq')",
                    )
                    .bind(&caller.genesis)
                    .bind(&caller.host)
                    .bind(row.row.scope_hmac.0.to_vec())
                    .bind(row.row.name_hmac.0.to_vec())
                    .bind(row.row.version as i64)
                    .bind(now)
                    .execute(&mut *conn)
                    .await
                    .map_err(logged)?;
                }
                insert_rows(&mut body, served.into_iter(), true);
            }
        }
    }
    Ok(Value::Object(body))
}

fn insert_rows(body: &mut Map<String, Value>, rows: impl Iterator<Item = (Hmac, store::StoredRow)>, value: bool) {
    let served: Map<String, Value> = rows
        .map(|(name, r)| {
            let wire = RowWire { row: r.signed.wire(), value: value.then_some(r.value), name: r.name };
            (hex(&name), json!(wire))
        })
        .collect();
    if !served.is_empty() {
        body.insert("rows".into(), Value::Object(served));
    }
}

pub(crate) async fn device(State(state): State<AppState>, headers: HeaderMap, uri: Uri) -> Response {
    async {
        let caller = caller(&state, &headers, &uri).await?;
        limit(&state, &caller).await?;
        let mut tx = begin(&state).await?;
        let log = admit(&mut tx, &caller).await?;
        let body = device_answer(&mut tx, &caller, &log).await?;
        tx.commit().await.map_err(db)?;
        Ok::<_, Refusal>(answer(body))
    }
    .await
    .unwrap_or_else(IntoResponse::into_response)
}

pub(crate) async fn read(State(state): State<AppState>, headers: HeaderMap, uri: Uri, body: Body) -> Response {
    async {
        let caller = caller(&state, &headers, &uri).await?;
        limit(&state, &caller).await?;
        let bytes = super::body(body, MAX_REQUEST).await?;
        super::json_body(&headers)?;
        let form = parse(&bytes)?;
        let mut attempt = 1;
        loop {
            let mut tx = begin(&state).await?;
            let log = admit(&mut tx, &caller).await?;
            // No log entry, no value: the answer goes out only once the log commits.
            let result = match read_answer(&mut tx, &caller, &log, &form).await {
                Ok(body) => tx.commit().await.map(|_| body).map_err(logged),
                Err(fault) => Err(fault),
            };
            match result {
                Ok(body) => return Ok::<_, Refusal>(answer(body)),
                Err(Fault::Contended) if attempt < READ_ATTEMPTS => attempt += 1,
                Err(Fault::Contended) => return Err(Refusal::unavailable()),
                Err(Fault::Refused(refusal)) => return Err(refusal),
            }
        }
    }
    .await
    .unwrap_or_else(IntoResponse::into_response)
}
