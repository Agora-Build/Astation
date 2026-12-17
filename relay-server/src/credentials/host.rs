//! A host's two routes: `GET /api/cred/v1/device` and `POST /api/cred/v1/read`,
//! with its pairing session and `?id=<atem_device_id>`. The session's host is the
//! managers' claim (`relayBind`), judged at the Station's device-list head.
use super::store::{self, Hmac};
use super::{answer, db, hex, hmac, Refusal, RowWire, MAX_REQUEST, VERSION};
use crate::AppState;
use axum::{
    body::Body,
    extract::{Query, State},
    http::{HeaderMap, Uri},
    response::{IntoResponse, Response},
};
use serde_json::{json, Map, Value};
use sqlx::PgConnection;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::Mutex;

pub(crate) const MAX_SCOPES: usize = 64;
pub(crate) const MAX_NAMES: usize = 1024;
/// Requests a minute for one host, across both routes and every replica.
pub(crate) const DEVICE_LIMIT_PER_MINUTE: u64 = 600;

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
    let Some(host) = bound.host else {
        return Err(Refusal::forbidden("this session names no host yet"));
    };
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
async fn admit(conn: &mut PgConnection, caller: &Caller) -> Result<(), Refusal> {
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
    Ok(())
}

/// One replica's window when no shared limiter runs (a single instance, or Redis
/// down): the per-IP governor still applies in front of it.
static LOCAL: Mutex<Option<HashMap<String, (i64, u64)>>> = Mutex::new(None);

pub(super) fn local_hit(key: &str, now: i64) -> crate::cluster::ratelimit::RateDecision {
    let minute = now.div_euclid(60);
    let mut guard = LOCAL.lock().unwrap_or_else(|e| e.into_inner());
    let windows = guard.get_or_insert_with(HashMap::new);
    if windows.len() > 10_000 {
        windows.retain(|_, (m, _)| *m == minute);
    }
    let window = windows.entry(key.to_string()).or_insert((minute, 0));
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
                tracing::debug!("credentials: shared limit unavailable, this replica's applies: {}", e);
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

/// `GET device`'s body: the newest directory and this host's grants at its current kids.
pub(super) async fn device_answer(conn: &mut PgConnection, caller: &Caller) -> Result<Value, Refusal> {
    let Some(stored) = store::directory(conn, &caller.genesis).await? else {
        return Ok(json!({"v": VERSION, "directory": null, "grants": []}));
    };
    let grants: Vec<_> = store::grants(conn, &caller.genesis, &caller.host)
        .await?
        .into_iter()
        .filter(|g| g.grant.device_id == caller.host && store::current(&stored.directory, &g.grant))
        .map(|g| g.wire())
        .collect();
    Ok(json!({"v": VERSION, "directory": stored.signed.wire(), "grants": grants}))
}

/// `POST read`'s body. A value read writes its fetch-log row in the caller's transaction.
pub(super) async fn read_answer(conn: &mut PgConnection, caller: &Caller, form: Form) -> Result<Value, Refusal> {
    let mut body = Map::new();
    body.insert("v".into(), json!(VERSION));
    let Some(stored) = store::directory(conn, &caller.genesis).await? else { return Ok(Value::Object(body)) };
    let directory = &stored.directory;
    let granted: BTreeSet<Hmac> = store::grants(conn, &caller.genesis, &caller.host)
        .await?
        .into_iter()
        .filter(|g| g.grant.device_id == caller.host && store::current(directory, &g.grant))
        .filter_map(|g| g.grant.scope_hmac.map(|s| s.0))
        .collect();
    let scopes: Vec<Hmac> = match &form {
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
            if let Some(manifest) = manifests.get(&scope) {
                let rows = store::rows(conn, &caller.genesis, &scope, Some(&names)).await?;
                insert_rows(&mut body, rows.into_iter().filter(|(_, r)| store::listed(&manifest.manifest, &r.row)), false);
            }
        }
        Form::Value(scope, name) => {
            if let Some(manifest) = manifests.get(&scope) {
                let rows = store::rows(conn, &caller.genesis, &scope, Some(&[name])).await?;
                let served: Vec<_> = rows.into_iter().filter(|(_, r)| store::listed(&manifest.manifest, &r.row)).collect();
                for (_, row) in &served {
                    sqlx::query(
                        "INSERT INTO cred_fetch_log (genesis_hash, device_id, scope_hmac, name_hmac, version, fetched_at)
                         VALUES ($1,$2,$3,$4,$5,$6)",
                    )
                    .bind(&caller.genesis)
                    .bind(&caller.host)
                    .bind(row.row.scope_hmac.0.to_vec())
                    .bind(row.row.name_hmac.0.to_vec())
                    .bind(row.row.version as i64)
                    .bind(chrono::Utc::now().timestamp_millis())
                    .execute(&mut *conn)
                    .await
                    .map_err(db)?;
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
        admit(&mut tx, &caller).await?;
        let body = device_answer(&mut tx, &caller).await?;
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
        let mut tx = begin(&state).await?;
        admit(&mut tx, &caller).await?;
        let body = read_answer(&mut tx, &caller, form).await?;
        // No log row, no value: the answer goes out only once the log commits.
        tx.commit().await.map_err(db)?;
        Ok::<_, Refusal>(answer(body))
    }
    .await
    .unwrap_or_else(IntoResponse::into_response)
}
