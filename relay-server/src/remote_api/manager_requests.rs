//! Account-private promotion requests from enrolled devices. A decision records
//! consent. Native clients still require a signed role entry and a sealed handoff.
use super::{error, subject, Operation, Reply, MAX_INTEGER};
use crate::AppState;
use atem_client::{
    canonical::{jcs, StrictValue},
    encoding::{b64u_decode_array, enc},
    membership::{MemberStatus, Membership},
    Hash32, PublicKey,
};
use axum::{
    body::{to_bytes, Body},
    extract::{Path, State},
    http::{HeaderMap, StatusCode},
    Json,
};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::BTreeMap,
    future::{ready, Future},
};

const LIFETIME_MS: u64 = 300_000;
const MAX_RECORDS: usize = 32;
const MAX_BODY: usize = 64 * 1024;
const REQUEST: &[u8] = b"astation-manager-request-v1";
const DECISION: &[u8] = b"astation-manager-decision-v1";
const OPENING: &[u8] = b"astation-manager-code-opening-v1";

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Signed<T> {
    body: T,
    sig: String,
}

impl<T: Serialize> Signed<T> {
    fn canonical_body(&self) -> Result<String, Reply> {
        jcs(&serde_json::to_value(&self.body).map_err(|_| invalid())?).map_err(|_| invalid())
    }

    fn verify(&self, label: &[u8], key: &PublicKey) -> Result<(), Reply> {
        let sig = b64u_decode_array::<64>(&self.sig).map_err(|_| invalid())?;
        key.verify_raw(&enc(&[label, self.canonical_body()?.as_bytes()]), &sig)
            .map_err(|_| invalid())
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Request {
    station: String,
    account: String,
    genesis: String,
    head: String,
    id: String,
    target: String,
    name: String,
    created: u64,
    expires: u64,
    // Each manager gets a separate commitment. Account login cannot test code guesses.
    commitments: BTreeMap<String, String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
enum Answer {
    Approve { opening: String },
    Deny {},
    Cancel {},
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Decision {
    request: String,
    signer: String,
    answer: Answer,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Record {
    request: Signed<Request>,
    decision: Option<Signed<Decision>>,
}

pub(super) enum Command {
    Inbox,
    Get(String),
    Create(String, Signed<Request>),
    Decide(String, Signed<Decision>),
}

fn invalid() -> Reply {
    error(StatusCode::BAD_REQUEST, "invalid_manager_request")
}

fn changed() -> Reply {
    error(StatusCode::CONFLICT, "manager_request_changed")
}

fn expired() -> Reply {
    error(StatusCode::GONE, "manager_request_expired")
}

fn current(request: &Request, log: &Membership, origin: &str, now: u64) -> bool {
    request.created <= now && now < request.expires && matches_list(request, log, origin)
}

fn matches_list(request: &Request, log: &Membership, origin: &str) -> bool {
    request.station == origin
        && request.account == log.account_id()
        && request.genesis == log.genesis_hash().to_hex()
        && request.head == log.head().hash.to_hex()
        && log.frozen().is_none()
        && log.member(&request.target).is_some_and(|m| {
            m.status == MemberStatus::Active && m.member.is_native() && !m.member.is_manager()
        })
}

pub(super) fn collect(records: &mut BTreeMap<String, Record>, now: u64) {
    // Keep the winning receipt briefly so a device can reconcile a lost HTTP reply.
    records.retain(|_, r| now < r.request.body.expires.saturating_add(LIFETIME_MS));
}

/// The caller holds the same PostgreSQL lock used to append membership entries.
pub(super) async fn database(
    connection: &mut sqlx::PgConnection,
    log: &Membership,
    origin: &str,
    command: Command,
    now: u64,
) -> Result<Reply, sqlx::Error> {
    let genesis = log.genesis_hash().to_hex();
    let only_id = match &command {
        Command::Get(id) | Command::Decide(id, _) => Some(id.as_str()),
        Command::Create(..) | Command::Inbox => None,
    };
    let rows: Vec<(String, sqlx::types::Json<Record>)> = sqlx::query_as(
        "SELECT request_id, record FROM station_manager_requests WHERE genesis_hash=$1
         AND retain_until_ms > $2 AND ($3::text IS NULL OR request_id=$3)",
    )
    .bind(&genesis)
    .bind(now as i64)
    .bind(only_id)
    .fetch_all(&mut *connection)
    .await?;
    let mut records = rows
        .into_iter()
        .map(|(id, record)| (id, record.0))
        .collect();
    let write_id = match &command {
        Command::Create(id, _) | Command::Decide(id, _) => Some(id.clone()),
        _ => None,
    };
    let reply = match apply(&mut records, log, origin, command, now) {
        Ok(reply) => reply,
        Err(error) => return Ok(error),
    };
    if let Some(id) = write_id {
        let record = &records[&id];
        sqlx::query("INSERT INTO station_manager_requests (genesis_hash, request_id, retain_until_ms, record)
            VALUES ($1,$2,$3,$4) ON CONFLICT (genesis_hash, request_id) DO UPDATE
            SET retain_until_ms=EXCLUDED.retain_until_ms, record=EXCLUDED.record
            WHERE station_manager_requests.record IS DISTINCT FROM EXCLUDED.record")
            .bind(genesis).bind(id).bind((record.request.body.expires + LIFETIME_MS) as i64)
            .bind(sqlx::types::Json(record)).execute(&mut *connection).await?;
    }
    Ok(reply)
}

fn receipt(record: &Record) -> Result<Reply, Reply> {
    Ok((StatusCode::OK, Json(json!(record))))
}

pub(super) fn apply(
    records: &mut BTreeMap<String, Record>,
    log: &Membership,
    origin: &str,
    command: Command,
    now: u64,
) -> Result<Reply, Reply> {
    collect(records, now);
    let id = match &command {
        Command::Inbox => {
            let mut requests = Vec::new();
            let mut recently_expired = false;
            for record in records.values() {
                let b = &record.request.body;
                if record.decision.is_some() || b.created > now || !matches_list(b, log, origin) {
                    continue;
                }
                if now >= b.expires {
                    recently_expired = true;
                } else {
                    requests.push(json!({"id":b.id,"target":b.target,"name":b.name,"created":b.created,"expires":b.expires}));
                }
            }
            return Ok((StatusCode::OK, Json(json!({"requests": requests, "recently_expired": recently_expired}))));
        }
        Command::Get(id) | Command::Create(id, _) | Command::Decide(id, _) => id,
    };
    b64u_decode_array::<32>(id).map_err(|_| invalid())?;
    if let Command::Create(id, signed) = command {
        return create_request(records, log, origin, id, signed, now);
    }
    let record = records
        .get_mut(id)
        .filter(|r| r.request.body.station == origin)
        .ok_or_else(|| error(StatusCode::NOT_FOUND, "manager_request_not_found"))?;
    if let Some(winner) = &record.decision {
        return match &command {
            Command::Get(_) => receipt(record),
            Command::Decide(_, retry) if retry == winner => receipt(record),
            _ => Err(changed()),
        };
    }
    let request = &record.request.body;
    if now >= request.expires {
        return Err(expired());
    }
    if !current(request, log, origin, now) {
        return Err(changed());
    }
    if let Command::Decide(_, signed) = command {
        let d = &signed.body;
        if d.request
            != Hash32::of_enc(&[REQUEST, record.request.canonical_body()?.as_bytes()]).to_hex()
        {
            return Err(invalid());
        }
        let key = match &d.answer {
            Answer::Cancel {} if d.signer == request.target => log
                .member(&request.target)
                .map(|m| m.member.auth_key.clone()),
            Answer::Cancel {} => None,
            Answer::Deny {} | Answer::Approve { .. } => log.current_manager_key(&d.signer),
        }
        .ok_or_else(invalid)?;
        signed.verify(DECISION, &key)?;
        if let Answer::Approve { opening } = &d.answer {
            let bytes = b64u_decode_array::<32>(opening).map_err(|_| invalid())?;
            if request.commitments.get(&d.signer)
                != Some(&Hash32::of_enc(&[OPENING, &bytes]).to_hex())
            {
                return Err(invalid());
            }
        }
        record.decision = Some(signed);
    }
    receipt(record)
}

fn create_request(
    records: &mut BTreeMap<String, Record>,
    log: &Membership,
    origin: &str,
    id: String,
    signed: Signed<Request>,
    now: u64,
) -> Result<Reply, Reply> {
    let b = &signed.body;
    if b.id != id
        || b.name.trim() != b.name
        || b.name.is_empty()
        || b.name.len() > 80
        || b.name.chars().any(char::is_control)
        || b.expires <= b.created
        || b.expires > MAX_INTEGER
        || b.expires - b.created > LIFETIME_MS
    {
        return Err(invalid());
    }
    if now >= b.expires {
        return Err(expired());
    }
    if !current(b, log, origin, now) {
        return Err(changed());
    }
    let target = log.member(&b.target).ok_or_else(changed)?;
    signed.verify(REQUEST, &target.member.auth_key)?;
    let managers = log
        .members()
        .into_iter()
        .filter(|id| log.current_manager_key(id).is_some());
    if b.commitments.is_empty()
        || !managers.eq(b.commitments.keys().map(String::as_str))
        || b.commitments.values().any(|v| Hash32::from_hex(v).is_err())
    {
        return Err(invalid());
    }
    if let Some(old) = records.get(&id) {
        return if old.request.body == *b {
            receipt(old)
        } else {
            Err(changed())
        };
    }
    if records.len() >= MAX_RECORDS {
        return Err(error(
            StatusCode::TOO_MANY_REQUESTS,
            "manager_request_limit",
        ));
    }
    if records.values().any(|r| {
        r.decision.is_none()
            && r.request.body.target == b.target
            && current(&r.request.body, log, origin, now)
    }) {
        return Err(changed());
    }
    receipt(records.entry(id).or_insert(Record {
        request: signed,
        decision: None,
    }))
}

async fn parse<T: DeserializeOwned>(body: Body) -> Result<T, Reply> {
    let bytes = to_bytes(body, MAX_BODY)
        .await
        .map_err(|_| error(StatusCode::PAYLOAD_TOO_LARGE, "manager_request_too_large"))?;
    let value = StrictValue::parse(&bytes, MAX_BODY).map_err(|_| invalid())?;
    serde_json::from_value(value.value().clone()).map_err(|_| invalid())
}

async fn perform(
    state: &AppState,
    genesis: &str,
    headers: &HeaderMap,
    command: impl Future<Output = Result<Command, Reply>>,
) -> Reply {
    let owner = match subject(state, headers).await {
        Ok(owner) => owner,
        Err(e) => return e,
    };
    let Some(origin) = state.recovery.manager_request_origin.clone() else {
        return super::unavailable();
    };
    match command.await {
        Ok(command) => {
            state
                .recovery
                .perform(
                    genesis,
                    &owner,
                    Operation::ManagerRequest { origin, command },
                )
                .await
        }
        Err(e) => e,
    }
}

pub(crate) async fn inbox(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
) -> Reply {
    perform(&state, &genesis, &headers, ready(Ok(Command::Inbox))).await
}

pub(crate) async fn get(
    State(state): State<AppState>,
    Path((genesis, id)): Path<(String, String)>,
    headers: HeaderMap,
) -> Reply {
    perform(&state, &genesis, &headers, ready(Ok(Command::Get(id)))).await
}

pub(crate) async fn create(
    State(state): State<AppState>,
    Path((genesis, id)): Path<(String, String)>,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    perform(&state, &genesis, &headers, async {
        Ok(Command::Create(id, parse(body).await?))
    })
    .await
}

pub(crate) async fn decide(
    State(state): State<AppState>,
    Path((genesis, id)): Path<(String, String)>,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    perform(&state, &genesis, &headers, async {
        Ok(Command::Decide(id, parse(body).await?))
    })
    .await
}
