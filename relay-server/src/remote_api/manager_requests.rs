//! Account-private promotion requests from enrolled devices. A decision records
//! consent. Native clients still require a signed role entry and a sealed handoff.
//! The inbox also tells each kind of manager device when to show a notice
//! (designs/protocol/mobile-device-enrollment.md, "Routing manager request notices").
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
    collections::{BTreeMap, BTreeSet},
    future::{ready, Future},
};

const LIFETIME_MS: u64 = 300_000;
const MAX_RECORDS: usize = 32;
const MAX_BODY: usize = 64 * 1024;
const REQUEST: &[u8] = b"astation-manager-request-v1";
const DECISION: &[u8] = b"astation-manager-decision-v1";
const OPENING: &[u8] = b"astation-manager-code-opening-v1";
const PRESENCE: &[u8] = b"astation-manager-presence-v1";
const SEEN: &[u8] = b"astation-manager-seen-v1";
/// A desktop reports every 10 s, so presence survives two missed reports.
const PRESENCE_MS: u64 = 30_000;
const MAX_SKEW_MS: u64 = 30_000;
const MOBILE_DELAY_MS: u64 = 60_000;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Signed<T> {
    pub(super) body: T,
    pub(super) sig: String,
}

impl<T: Serialize> Signed<T> {
    pub(super) fn canonical_body(&self) -> Result<String, Reply> {
        jcs(&serde_json::to_value(&self.body).map_err(|_| invalid())?).map_err(|_| invalid())
    }

    pub(super) fn verify(&self, label: &[u8], key: &PublicKey) -> Result<(), Reply> {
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

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Presence {
    station: String,
    account: String,
    genesis: String,
    device: String,
    at: u64,
    active: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Seen {
    station: String,
    account: String,
    genesis: String,
    request: String,
    device: String,
    at: u64,
}

/// A desktop manager's latest presence report, by device ID.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(super) struct Desk {
    at: u64,
    until: u64,
}

impl Desk {
    /// Kept while a request created during it can be open, so phones learn when it
    /// ended, and until a replay of its report would be refused for clock skew anyway.
    fn retain_until(&self) -> u64 {
        self.until.saturating_add(LIFETIME_MS).max(self.at.saturating_add(MAX_SKEW_MS))
    }
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub(super) struct Routing {
    /// Station's time when it accepted the request. The schedule never uses the requester's clock.
    received: u64,
    /// An active desktop manager was present when Station accepted the request.
    desktop: bool,
    /// When the request fell due on phones, fixed before a presence report or a seen could
    /// move it: phones that showed the notice keep it until the request closes.
    mobile: Option<u64>,
    /// Managers that showed the request to an active user, with Station's first time.
    seen: BTreeMap<String, u64>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(super) struct Record {
    request: Signed<Request>,
    decision: Option<Signed<Decision>>,
    #[serde(default)]
    routing: Routing,
}

pub(super) enum Command {
    Inbox,
    Get(String),
    Create(String, Signed<Request>),
    Decide(String, Signed<Decision>),
    Seen(String, Signed<Seen>),
    Presence(Signed<Presence>),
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

fn skewed() -> Reply {
    error(StatusCode::BAD_REQUEST, "manager_clock_skew")
}

fn fresh(at: u64, now: u64) -> Result<(), Reply> {
    if at.abs_diff(now) > MAX_SKEW_MS {
        return Err(skewed());
    }
    Ok(())
}

fn same_list(station: &str, account: &str, genesis: &str, log: &Membership, origin: &str) -> bool {
    station == origin && account == log.account_id() && genesis == log.genesis_hash().to_hex()
}

/// When the last current desktop manager's presence ends, if any reported.
fn desktop_until(presence: &BTreeMap<String, Desk>, log: &Membership) -> Option<u64> {
    presence
        .iter()
        .filter(|(device, _)| log.current_manager_key(device).is_some())
        .map(|(_, desk)| desk.until)
        .max()
}

/// The Station time from which a phone shows the notice, or none after a seen that came first.
fn mobile_due(record: &Record, desktop: Option<u64>, now: u64) -> Option<u64> {
    let routing = &record.routing;
    if routing.mobile.is_some() {
        return routing.mobile;
    }
    if !routing.seen.is_empty() {
        return None;
    }
    if !routing.desktop {
        return Some(routing.received);
    }
    let escalate = routing.received.saturating_add(MOBILE_DELAY_MS);
    Some(match desktop {
        Some(until) if until > now => escalate,
        Some(until) => until.clamp(routing.received, escalate),
        None => routing.received,
    })
}

/// Between reports the schedule only moves earlier, so fixing the due time before a
/// presence report or a seen keeps a phone notice from being withdrawn.
fn settle(record: &mut Record, desktop: Option<u64>, now: u64) {
    if record.routing.mobile.is_none() {
        record.routing.mobile = mobile_due(record, desktop, now).filter(|due| *due <= now);
    }
}

fn digest(signed: &Signed<Request>) -> Result<String, Reply> {
    Ok(Hash32::of_enc(&[REQUEST, signed.canonical_body()?.as_bytes()]).to_hex())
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

pub(super) fn collect(records: &mut BTreeMap<String, Record>, presence: &mut BTreeMap<String, Desk>, now: u64) {
    // Keep the winning receipt briefly so a device can reconcile a lost HTTP reply.
    records.retain(|_, r| now < r.request.body.expires.saturating_add(LIFETIME_MS));
    presence.retain(|_, desk| now < desk.retain_until());
}

/// Devices with an undecided request at the current head. An offer to one of them is refused.
pub(super) fn open_targets(records: &BTreeMap<String, Record>, log: &Membership, origin: &str, now: u64) -> BTreeSet<String> {
    records
        .values()
        .filter(|r| r.decision.is_none() && current(&r.request.body, log, origin, now))
        .map(|r| r.request.body.target.clone())
        .collect()
}

/// The PostgreSQL side of `open_targets`, read under the list lock the caller holds.
pub(super) async fn open_targets_stored(
    connection: &mut sqlx::PgConnection,
    log: &Membership,
    origin: &str,
    now: u64,
) -> Result<BTreeSet<String>, sqlx::Error> {
    let rows: Vec<(String, sqlx::types::Json<Record>)> = sqlx::query_as(
        "SELECT request_id, record FROM station_manager_requests WHERE genesis_hash=$1 AND retain_until_ms > $2",
    )
    .bind(log.genesis_hash().to_hex())
    .bind(now as i64)
    .fetch_all(&mut *connection)
    .await?;
    let records = rows.into_iter().map(|(id, record)| (id, record.0)).collect();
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
        Command::Get(id) | Command::Decide(id, _) | Command::Seen(id, _) => Some(id.as_str()),
        Command::Create(..) | Command::Inbox | Command::Presence(_) => None,
    };
    let offered = match &command {
        Command::Create(..) => super::manager_offers::open_targets_stored(connection, log, origin, now).await?,
        _ => BTreeSet::new(),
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
    let mut records: BTreeMap<String, Record> = rows
        .into_iter()
        .map(|(id, record)| (id, record.0))
        .collect();
    let desks: Vec<(String, i64, i64)> = sqlx::query_as(
        "SELECT device_id, signed_at_ms, live_until_ms FROM station_manager_presence
         WHERE genesis_hash=$1 AND retain_until_ms > $2",
    )
    .bind(&genesis)
    .bind(now as i64)
    .fetch_all(&mut *connection)
    .await?;
    let mut presence = desks
        .into_iter()
        .map(|(device, at, until)| (device, Desk { at: at as u64, until: until as u64 }))
        .collect();
    let before = records.clone();
    let reporter = match &command {
        Command::Presence(signed) => Some(signed.body.device.clone()),
        _ => None,
    };
    let reply = match apply(&mut records, &mut presence, &offered, log, origin, command, now) {
        Ok(reply) => reply,
        Err(error) => return Ok(error),
    };
    if let Some(device) = reporter {
        let desk = &presence[&device];
        sqlx::query("INSERT INTO station_manager_presence
            (genesis_hash, device_id, signed_at_ms, live_until_ms, retain_until_ms) VALUES ($1,$2,$3,$4,$5)
            ON CONFLICT (genesis_hash, device_id) DO UPDATE SET signed_at_ms=EXCLUDED.signed_at_ms,
            live_until_ms=EXCLUDED.live_until_ms, retain_until_ms=EXCLUDED.retain_until_ms")
            .bind(&genesis).bind(&device).bind(desk.at as i64).bind(desk.until as i64)
            .bind(desk.retain_until() as i64).execute(&mut *connection).await?;
    }
    for (id, record) in records.iter().filter(|(id, record)| before.get(*id) != Some(*record)) {
        sqlx::query("INSERT INTO station_manager_requests (genesis_hash, request_id, retain_until_ms, record)
            VALUES ($1,$2,$3,$4) ON CONFLICT (genesis_hash, request_id) DO UPDATE
            SET retain_until_ms=EXCLUDED.retain_until_ms, record=EXCLUDED.record
            WHERE station_manager_requests.record IS DISTINCT FROM EXCLUDED.record")
            .bind(&genesis).bind(id).bind((record.request.body.expires + LIFETIME_MS) as i64)
            .bind(sqlx::types::Json(record)).execute(&mut *connection).await?;
    }
    Ok(reply)
}

/// The signed request and winning decision. Routing stays on Station.
fn receipt(record: &Record) -> Result<Reply, Reply> {
    Ok((StatusCode::OK, Json(json!({"request": record.request, "decision": record.decision}))))
}

fn presence_report(
    records: &mut BTreeMap<String, Record>,
    presence: &mut BTreeMap<String, Desk>,
    log: &Membership,
    origin: &str,
    signed: Signed<Presence>,
    now: u64,
) -> Result<Reply, Reply> {
    let p = &signed.body;
    if !same_list(&p.station, &p.account, &p.genesis, log, origin) {
        return Err(invalid());
    }
    let key = log.current_manager_key(&p.device).ok_or_else(invalid)?;
    signed.verify(PRESENCE, &key)?;
    fresh(p.at, now)?;
    let last = presence.get(&p.device).cloned();
    // Only an active report must be newer, so a replay can't extend presence. An away
    // report ends it even after the desktop's clock stepped back.
    if p.active && last.as_ref().is_some_and(|desk| p.at <= desk.at) {
        return Err(error(StatusCode::CONFLICT, "manager_presence_stale"));
    }
    let desktop = desktop_until(presence, log);
    for record in records.values_mut().filter(|r| r.decision.is_none() && current(&r.request.body, log, origin, now)) {
        settle(record, desktop, now);
    }
    let until = match (&last, p.active) {
        (_, true) => now + PRESENCE_MS,
        (Some(desk), false) => desk.until.min(now),
        (None, false) => now,
    };
    let at = last.map_or(p.at, |desk| desk.at.max(p.at));
    presence.insert(p.device.clone(), Desk { at, until });
    Ok((StatusCode::OK, Json(json!({"until": until}))))
}

fn listing(records: &BTreeMap<String, Record>, presence: &BTreeMap<String, Desk>, log: &Membership, origin: &str,
    now: u64) -> Reply {
    let desktop = desktop_until(presence, log);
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
            let notify = json!({"desktop": record.routing.received, "mobile": mobile_due(record, desktop, now)});
            requests.push(json!({"id":b.id,"target":b.target,"name":b.name,"created":b.created,
                "expires":b.expires,"notify":notify}));
        }
    }
    (StatusCode::OK, Json(json!({"now": now, "requests": requests, "recently_expired": recently_expired})))
}

/// `offered` holds the devices with an open manager offer at the current head.
pub(super) fn apply(
    records: &mut BTreeMap<String, Record>,
    presence: &mut BTreeMap<String, Desk>,
    offered: &BTreeSet<String>,
    log: &Membership,
    origin: &str,
    command: Command,
    now: u64,
) -> Result<Reply, Reply> {
    collect(records, presence, now);
    let id = match command {
        Command::Inbox => return Ok(listing(records, presence, log, origin, now)),
        Command::Presence(signed) => return presence_report(records, presence, log, origin, signed, now),
        Command::Get(ref id) | Command::Create(ref id, _) | Command::Decide(ref id, _) | Command::Seen(ref id, _) => {
            id.clone()
        }
    };
    b64u_decode_array::<32>(&id).map_err(|_| invalid())?;
    if let Command::Create(id, signed) = command {
        let desktop = desktop_until(presence, log).is_some_and(|until| until > now);
        return create_request(records, offered, log, origin, id, signed, desktop, now);
    }
    let record = records
        .get_mut(&id)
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
    if let Command::Seen(_, signed) = command {
        let s = &signed.body;
        if !same_list(&s.station, &s.account, &s.genesis, log, origin) || s.request != digest(&record.request)? {
            return Err(invalid());
        }
        let key = log.current_manager_key(&s.device).ok_or_else(invalid)?;
        signed.verify(SEEN, &key)?;
        fresh(s.at, now)?;
        settle(record, desktop_until(presence, log), now);
        let first = *record.routing.seen.entry(s.device.clone()).or_insert(now);
        return Ok((StatusCode::OK, Json(json!({"seen": first}))));
    }
    if let Command::Decide(_, signed) = command {
        let d = &signed.body;
        if d.request != digest(&record.request)? {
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

#[allow(clippy::too_many_arguments)]
fn create_request(
    records: &mut BTreeMap<String, Record>,
    offered: &BTreeSet<String>,
    log: &Membership,
    origin: &str,
    id: String,
    signed: Signed<Request>,
    desktop: bool,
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
    if offered.contains(&b.target) {
        return Err(error(StatusCode::CONFLICT, "manager_offer_open"));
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
        routing: Routing { received: now, desktop, mobile: None, seen: BTreeMap::new() },
    }))
}

/// 1 to 80 UTF-8 bytes, no surrounding whitespace, no control or format characters.
pub(super) fn valid_name(name: &str) -> bool {
    name.trim() == name
        && !name.is_empty()
        && name.len() <= 80
        && !name.chars().any(|c| c.is_control() || is_format(c))
}

/// Unicode general category Cf, which clients also refuse in names: these characters
/// can hide or reorder text.
fn is_format(c: char) -> bool {
    matches!(c, '\u{ad}' | '\u{600}'..='\u{605}' | '\u{61c}' | '\u{6dd}' | '\u{70f}' | '\u{890}'..='\u{891}'
        | '\u{8e2}' | '\u{180e}' | '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2060}'..='\u{2064}'
        | '\u{2066}'..='\u{206f}' | '\u{feff}' | '\u{fff9}'..='\u{fffb}' | '\u{110bd}' | '\u{110cd}'
        | '\u{13430}'..='\u{1343f}' | '\u{1bca0}'..='\u{1bca3}' | '\u{1d173}'..='\u{1d17a}' | '\u{e0001}'
        | '\u{e0020}'..='\u{e007f}')
}

/// Strict JSON of at most 64 KiB. `Err(true)` when the body is too large.
pub(super) async fn read_strict<T: DeserializeOwned>(body: Body) -> Result<T, bool> {
    let bytes = to_bytes(body, MAX_BODY).await.map_err(|_| true)?;
    let value = StrictValue::parse(&bytes, MAX_BODY).map_err(|_| false)?;
    serde_json::from_value(value.value().clone()).map_err(|_| false)
}

async fn parse<T: DeserializeOwned>(body: Body) -> Result<T, Reply> {
    read_strict(body).await.map_err(|too_large| {
        if too_large { error(StatusCode::PAYLOAD_TOO_LARGE, "manager_request_too_large") } else { invalid() }
    })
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

pub(crate) async fn seen(
    State(state): State<AppState>,
    Path((genesis, id)): Path<(String, String)>,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    perform(&state, &genesis, &headers, async {
        Ok(Command::Seen(id, parse(body).await?))
    })
    .await
}

pub(crate) async fn presence(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    perform(&state, &genesis, &headers, async {
        Ok(Command::Presence(parse(body).await?))
    })
    .await
}

#[cfg(test)]
#[path = "manager_requests_tests.rs"]
pub(super) mod tests;
