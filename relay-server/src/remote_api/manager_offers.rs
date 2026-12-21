//! Manager offers: a current manager offers manager access to one enrolled device of the
//! same list, and only that device's signed acceptance answers yes. Like a request, an
//! accepted offer records consent; the offering manager then publishes the signed role
//! and the sealed handoff (designs/manager-offers.md).
use super::manager_requests::{read_strict, valid_name, Signed};
use super::{error, subject, Operation, Reply, MAX_INTEGER};
use crate::AppState;
use atem_client::{
    encoding::b64u_decode_array,
    membership::{MemberStatus, Membership},
    Hash32,
};
use axum::{
    body::Body,
    extract::{Path, State},
    http::{HeaderMap, StatusCode},
    Json,
};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet},
    future::{ready, Future},
};

const LIFETIME_MS: u64 = 300_000;
const MAX_RECORDS: usize = 32;
pub(super) const OFFER: &[u8] = b"astation-manager-offer-v1";
pub(super) const DECISION: &[u8] = b"astation-manager-offer-decision-v1";

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Offer {
    pub(super) station: String,
    pub(super) account: String,
    pub(super) genesis: String,
    /// The head fixes the target's keys and roles as the manager reviewed them.
    pub(super) head: String,
    pub(super) id: String,
    pub(super) manager: String,
    pub(super) target: String,
    /// The offering manager's display name.
    pub(super) name: String,
    pub(super) created: u64,
    pub(super) expires: u64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub(super) enum Answer {
    Accept {},
    Decline {},
    Cancel {},
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Decision {
    pub(super) offer: String,
    pub(super) signer: String,
    pub(super) answer: Answer,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(super) struct Record {
    offer: Signed<Offer>,
    decision: Option<Signed<Decision>>,
}

pub(super) enum Command {
    Inbox,
    Get(String),
    Create(String, Signed<Offer>),
    Decide(String, Signed<Decision>),
}

fn invalid() -> Reply {
    error(StatusCode::BAD_REQUEST, "invalid_manager_offer")
}

fn changed() -> Reply {
    error(StatusCode::CONFLICT, "manager_offer_changed")
}

fn expired() -> Reply {
    error(StatusCode::GONE, "manager_offer_expired")
}

pub(super) fn digest(signed: &Signed<Offer>) -> Result<String, Reply> {
    Ok(Hash32::of_enc(&[OFFER, signed.canonical_body().map_err(|_| invalid())?.as_bytes()]).to_hex())
}

fn matches_list(offer: &Offer, log: &Membership, origin: &str) -> bool {
    offer.station == origin
        && offer.account == log.account_id()
        && offer.genesis == log.genesis_hash().to_hex()
        && offer.head == log.head().hash.to_hex()
        && log.frozen().is_none()
        && offer.manager != offer.target
        && super::manager_handoffs::native_manager(log, &offer.manager)
        && log.member(&offer.target).is_some_and(|m| {
            m.status == MemberStatus::Active && m.member.is_native() && !m.member.is_manager()
        })
}

fn current(offer: &Offer, log: &Membership, origin: &str, now: u64) -> bool {
    offer.created <= now && now < offer.expires && matches_list(offer, log, origin)
}

pub(super) fn collect(records: &mut BTreeMap<String, Record>, now: u64) {
    // Kept past the deadline so either side can read the winning decision after a lost reply.
    records.retain(|_, r| now < r.offer.body.expires.saturating_add(LIFETIME_MS));
}

/// Devices with an undecided offer at the current head. A request for one of them is refused.
pub(super) fn open_targets(records: &BTreeMap<String, Record>, log: &Membership, origin: &str, now: u64) -> BTreeSet<String> {
    records
        .values()
        .filter(|r| r.decision.is_none() && current(&r.offer.body, log, origin, now))
        .map(|r| r.offer.body.target.clone())
        .collect()
}

async fn load(
    connection: &mut sqlx::PgConnection,
    genesis: &str,
    id: Option<&str>,
    now: u64,
) -> Result<BTreeMap<String, Record>, sqlx::Error> {
    let rows: Vec<(String, sqlx::types::Json<Record>)> = sqlx::query_as(
        "SELECT offer_id, record FROM station_manager_offers WHERE genesis_hash=$1
         AND retain_until_ms > $2 AND ($3::text IS NULL OR offer_id=$3)",
    )
    .bind(genesis)
    .bind(now as i64)
    .bind(id)
    .fetch_all(&mut *connection)
    .await?;
    Ok(rows.into_iter().map(|(id, record)| (id, record.0)).collect())
}

/// The PostgreSQL side of `open_targets`, read under the list lock the caller holds.
pub(super) async fn open_targets_stored(
    connection: &mut sqlx::PgConnection,
    log: &Membership,
    origin: &str,
    now: u64,
) -> Result<BTreeSet<String>, sqlx::Error> {
    let records = load(connection, &log.genesis_hash().to_hex(), None, now).await?;
    Ok(open_targets(&records, log, origin, now))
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
    let requested = match &command {
        Command::Create(..) => super::manager_requests::open_targets_stored(connection, log, origin, now).await?,
        _ => BTreeSet::new(),
    };
    let mut records = load(connection, &genesis, only_id, now).await?;
    let before = records.clone();
    let reply = match apply(&mut records, &requested, log, origin, command, now) {
        Ok(reply) => reply,
        Err(error) => return Ok(error),
    };
    for (id, record) in records.iter().filter(|(id, record)| before.get(*id) != Some(*record)) {
        sqlx::query(
            "INSERT INTO station_manager_offers (genesis_hash, offer_id, retain_until_ms, record)
             VALUES ($1,$2,$3,$4) ON CONFLICT (genesis_hash, offer_id) DO UPDATE
             SET retain_until_ms=EXCLUDED.retain_until_ms, record=EXCLUDED.record
             WHERE station_manager_offers.record IS DISTINCT FROM EXCLUDED.record",
        )
        .bind(&genesis)
        .bind(id)
        .bind(record.offer.body.expires.saturating_add(LIFETIME_MS) as i64)
        .bind(sqlx::types::Json(record))
        .execute(&mut *connection)
        .await?;
    }
    Ok(reply)
}

fn receipt(record: &Record) -> Result<Reply, Reply> {
    Ok((StatusCode::OK, Json(json!({"offer": record.offer, "decision": record.decision}))))
}

/// Open offers, signed, so the device each one names can verify it without another read.
fn listing(records: &BTreeMap<String, Record>, log: &Membership, origin: &str, now: u64) -> Reply {
    let offers: Vec<_> = records
        .values()
        .filter(|r| r.decision.is_none() && current(&r.offer.body, log, origin, now))
        .map(|r| &r.offer)
        .collect();
    (StatusCode::OK, Json(json!({"now": now, "offers": offers})))
}

/// `requested` holds the devices with an open manager request at the current head.
pub(super) fn apply(
    records: &mut BTreeMap<String, Record>,
    requested: &BTreeSet<String>,
    log: &Membership,
    origin: &str,
    command: Command,
    now: u64,
) -> Result<Reply, Reply> {
    collect(records, now);
    let id = match command {
        Command::Inbox => return Ok(listing(records, log, origin, now)),
        Command::Get(ref id) | Command::Create(ref id, _) | Command::Decide(ref id, _) => id.clone(),
    };
    b64u_decode_array::<32>(&id).map_err(|_| invalid())?;
    if let Command::Create(id, signed) = command {
        return create(records, requested, log, origin, id, signed, now);
    }
    let record = records
        .get_mut(&id)
        .filter(|r| r.offer.body.station == origin)
        .ok_or_else(|| error(StatusCode::NOT_FOUND, "manager_offer_not_found"))?;
    if let Some(winner) = &record.decision {
        return match &command {
            Command::Get(_) => receipt(record),
            Command::Decide(_, retry) if retry == winner => receipt(record),
            _ => Err(changed()),
        };
    }
    let offer = &record.offer.body;
    if now >= offer.expires {
        return Err(expired());
    }
    if !current(offer, log, origin, now) {
        return Err(changed());
    }
    if let Command::Decide(_, signed) = command {
        let d = &signed.body;
        if d.offer != digest(&record.offer)? {
            return Err(invalid());
        }
        // Only the named device answers for itself. Any current manager can withdraw.
        let key = match &d.answer {
            Answer::Accept {} | Answer::Decline {} if d.signer == offer.target => {
                log.member(&offer.target).map(|m| m.member.auth_key.clone())
            }
            Answer::Accept {} | Answer::Decline {} => None,
            Answer::Cancel {} => log.current_manager_key(&d.signer),
        }
        .ok_or_else(invalid)?;
        signed.verify(DECISION, &key).map_err(|_| invalid())?;
        record.decision = Some(signed);
    }
    receipt(record)
}

fn create(
    records: &mut BTreeMap<String, Record>,
    requested: &BTreeSet<String>,
    log: &Membership,
    origin: &str,
    id: String,
    signed: Signed<Offer>,
    now: u64,
) -> Result<Reply, Reply> {
    let b = &signed.body;
    if b.id != id
        || !valid_name(&b.name)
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
    let key = log.current_manager_key(&b.manager).ok_or_else(changed)?;
    signed.verify(OFFER, &key).map_err(|_| invalid())?;
    if let Some(old) = records.get(&id) {
        return if old.offer.body == *b { receipt(old) } else { Err(changed()) };
    }
    if requested.contains(&b.target) {
        return Err(error(StatusCode::CONFLICT, "manager_request_open"));
    }
    if open_targets(records, log, origin, now).contains(&b.target) {
        return Err(changed());
    }
    if records.len() >= MAX_RECORDS {
        return Err(error(StatusCode::TOO_MANY_REQUESTS, "manager_offer_limit"));
    }
    receipt(records.entry(id).or_insert(Record { offer: signed, decision: None }))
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
        Ok(command) => state.recovery.perform(genesis, &owner, Operation::ManagerOffer { origin, command }).await,
        Err(e) => e,
    }
}

async fn parse<T: DeserializeOwned>(body: Body) -> Result<T, Reply> {
    read_strict(body).await.map_err(|too_large| {
        if too_large { error(StatusCode::PAYLOAD_TOO_LARGE, "manager_offer_too_large") } else { invalid() }
    })
}

pub(crate) async fn inbox(State(state): State<AppState>, Path(genesis): Path<String>, headers: HeaderMap) -> Reply {
    perform(&state, &genesis, &headers, ready(Ok(Command::Inbox))).await
}

pub(crate) async fn get(
    State(state): State<AppState>,
    Path((genesis, id)): Path<(String, String)>,
    headers: HeaderMap,
) -> Reply {
    perform(&state, &genesis, &headers, ready(Ok(Command::Get(id)))).await
}

pub(crate) async fn create_offer(
    State(state): State<AppState>,
    Path((genesis, id)): Path<(String, String)>,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    perform(&state, &genesis, &headers, async { Ok(Command::Create(id, parse(body).await?)) }).await
}

pub(crate) async fn decide(
    State(state): State<AppState>,
    Path((genesis, id)): Path<(String, String)>,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    perform(&state, &genesis, &headers, async { Ok(Command::Decide(id, parse(body).await?)) }).await
}

#[cfg(test)]
#[path = "manager_offers_tests.rs"]
mod tests;
