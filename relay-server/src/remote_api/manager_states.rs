//! Each native manager's signed `atem-account-state-v2` (K rotation v2, Atem
//! e2e-encryption.md "K rotation v2 (#234)"), checked with the shared core at
//! the Station's head. A manager restored from the Recovery Kit holds the
//! account keys but no mode: it reads a current manager's copy here and
//! verifies it again. Per signer the Station keeps its `enabling` for the
//! newest `k_backup`'s first kid and its newest `on` while that kid is still
//! listed, so the newest `on` is still readable after a rotation began.
//!
//! Storing a state is also what moves the encryption replica of the list's data
//! account (the upload gate), in the same transaction: no unsigned message
//! moves it any more.
use super::{error, subject, Operation, Reply};
use crate::encryption::Refused;
use crate::AppState;
use atem_client::{
    account_key::{check_state, listed_kids, AccountStateV2, KeyCode, KeyMode, KeyRefusal, SignedStatement},
    canonical::StrictValue,
    credentials::statements::id_ok,
    custody::custodians::custodians,
    membership::Membership,
};
use axum::{
    body::{to_bytes, Body},
    extract::{Path, RawQuery, State},
    http::{HeaderMap, StatusCode},
    Json,
};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex};

/// Two fields of at most 1 KiB each, in standard base64.
const MAX_BODY: usize = 4 * 1024;

/// One signer's kept states, at most one per mode.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Kept {
    enabling: Option<SignedStatement>,
    on: Option<SignedStatement>,
}

impl Kept {
    fn get(&self, mode: KeyMode) -> Option<&SignedStatement> {
        match mode {
            KeyMode::Enabling => self.enabling.as_ref(),
            KeyMode::On => self.on.as_ref(),
        }
    }

    fn slot(&mut self, mode: KeyMode) -> &mut Option<SignedStatement> {
        match mode {
            KeyMode::Enabling => &mut self.enabling,
            KeyMode::On => &mut self.on,
        }
    }

    fn is_empty(&self) -> bool {
        self.enabling.is_none() && self.on.is_none()
    }

    fn to_json(&self) -> Value {
        let mut record = Map::new();
        for mode in KeyMode::ALL {
            if let Some(state) = self.get(mode) {
                record.insert(mode.as_str().into(), state.to_json());
            }
        }
        Value::Object(record)
    }
}

/// A replica move, for the Astations of its data account.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ReplicaChange {
    pub data_account: String,
    pub mode: String,
    pub kid: String,
    pub astations: Vec<String>,
}

/// Filled in only by a committed PUT that moved the replica.
pub(super) type Notice = Arc<Mutex<Option<ReplicaChange>>>;

pub(super) enum Command {
    Get(String),
    /// `leave_obsolete`: the owner chose to leave fields no host could migrate
    /// behind, so an `on` finishes with them left (`?leave_obsolete=true`).
    Put { signer: String, state: SignedStatement, notice: Notice, leave_obsolete: bool },
}

impl Command {
    #[cfg(test)]
    pub(super) fn put(signer: &str, state: SignedStatement) -> Self {
        Command::Put { signer: signer.into(), state, notice: Notice::default(), leave_obsolete: false }
    }

    fn signer(&self) -> &str {
        match self {
            Command::Get(signer) | Command::Put { signer, .. } => signer,
        }
    }
}

fn invalid() -> Reply {
    error(StatusCode::BAD_REQUEST, "invalid_account_state")
}

fn not_found() -> Reply {
    error(StatusCode::NOT_FOUND, "account_state_not_found")
}

fn detailed(status: StatusCode, code: &str, detail: Value) -> Reply {
    (status, Json(json!({"error": {"code": code, "detail": detail}})))
}

/// The core's code as `detail`. The list decides the 409s: the signer isn't a
/// P-256 manager at the Station's head, or the kid isn't `kids[0]`.
fn refused(refusal: &KeyRefusal) -> Reply {
    let (status, code) = match refusal.code {
        KeyCode::SignerUnknown
        | KeyCode::SignerNotManager
        | KeyCode::SignerNotP256
        | KeyCode::KidNotListed
        | KeyCode::NotCurrentKid => (StatusCode::CONFLICT, "account_state_changed"),
        _ => (StatusCode::BAD_REQUEST, "invalid_account_state"),
    };
    detailed(status, code, json!(refusal.code()))
}

fn replica_refused(refusal: Refused) -> Reply {
    match refusal {
        Refused::Superseded => error(StatusCode::CONFLICT, "account_state_superseded"),
        Refused::MigrationNotStarted => error(StatusCode::CONFLICT, "migration_not_started"),
        Refused::MigrationIncomplete { obsolete } => (
            StatusCode::CONFLICT,
            Json(json!({"error": {"code": "migration_incomplete", "obsolete_fields": obsolete}})),
        ),
    }
}

fn served(kept: &Kept) -> Reply {
    if kept.is_empty() {
        return not_found();
    }
    (StatusCode::OK, Json(kept.to_json()))
}

fn kid(state: &SignedStatement) -> Option<String> {
    AccountStateV2::parse(&state.statement).ok().map(|state| state.kid)
}

/// Whether `signer`'s kept `mode` state is still served at `log`'s head: the
/// core accepts it there, or, for `on`, refuses it only because its kid is
/// listed but no longer first.
fn retained(log: &Membership, signer: &str, mode: KeyMode, state: &SignedStatement) -> bool {
    let checked = match check_state(log, state) {
        Ok(checked) => checked,
        Err(refusal) if mode == KeyMode::On && refusal.code == KeyCode::NotCurrentKid => {
            match AccountStateV2::parse(&state.statement) {
                Ok(checked) => checked,
                Err(_) => return false,
            }
        }
        Err(_) => return false,
    };
    checked.signer == signer && checked.mode == mode
}

fn prune(kept: &mut Kept, signer: &str, log: &Membership) {
    for mode in KeyMode::ALL {
        if kept.get(mode).is_some_and(|state| !retained(log, signer, mode, state)) {
            *kept.slot(mode) = None;
        }
    }
    // `on` supersedes `enabling` for one kid.
    if kept.enabling.as_ref().and_then(kid).is_some_and(|enabling| kept.on.as_ref().and_then(kid) == Some(enabling)) {
        kept.enabling = None;
    }
}

/// Keeps the in-memory store small; `retained` alone decides what is served.
pub(super) fn prune_all(states: &mut BTreeMap<String, Kept>, log: &Membership) {
    states.retain(|signer, kept| {
        prune(kept, signer, log);
        !kept.is_empty()
    });
}

enum Admit {
    /// The kept copy's exact bytes: a retry.
    Same,
    New(AccountStateV2),
}

/// The core's judgement at the Station's head. Only `kids[0]` is accepted; an
/// `enabling` after the signer's own `on` for the kid is superseded.
fn admit(kept: &Kept, log: &Membership, signer: &str, state: &SignedStatement) -> Result<Admit, Reply> {
    let parsed = AccountStateV2::parse(&state.statement).map_err(|refusal| refused(&refusal))?;
    if parsed.signer != signer {
        return Err(detailed(StatusCode::BAD_REQUEST, "invalid_account_state", json!(KeyCode::Mismatch.as_str())));
    }
    let checked = check_state(log, state).map_err(|refusal| refused(&refusal))?;
    if kept.get(checked.mode) == Some(state) {
        return Ok(Admit::Same);
    }
    if checked.mode == KeyMode::Enabling && kept.on.as_ref().and_then(kid).as_ref() == Some(&checked.kid) {
        return Err(replica_refused(Refused::Superseded));
    }
    Ok(Admit::New(checked))
}

fn keep(kept: &mut Kept, checked: &AccountStateV2, state: SignedStatement) {
    // Both name `kids[0]`, so an `on` ends the signer's `enabling`.
    if checked.mode == KeyMode::On {
        kept.enabling = None;
    }
    *kept.slot(checked.mode) = Some(state);
}

/// Memory stores (tests only) keep states but have no replica to move.
pub(super) fn apply(states: &mut BTreeMap<String, Kept>, log: &Membership, command: Command) -> Result<Reply, Reply> {
    let signer = command.signer().to_owned();
    let mut kept = states.remove(&signer).unwrap_or_default();
    prune(&mut kept, &signer, log);
    let reply = match command {
        Command::Get(_) => served(&kept),
        Command::Put { state, .. } => match admit(&kept, log, &signer, &state) {
            Ok(Admit::Same) => served(&kept),
            Ok(Admit::New(checked)) => {
                keep(&mut kept, &checked, state);
                served(&kept)
            }
            Err(reply) => reply,
        },
    };
    if !kept.is_empty() {
        states.insert(signer, kept);
    }
    if reply.0 == StatusCode::OK {
        Ok(reply)
    } else {
        Err(reply)
    }
}

/// The caller holds the same PostgreSQL lock used to append membership entries,
/// so a state is judged at the head it is stored under.
pub(super) async fn database(
    connection: &mut sqlx::PgConnection,
    log: &Membership,
    command: Command,
) -> Result<Reply, sqlx::Error> {
    let genesis = log.genesis_hash().to_hex();
    let signer = command.signer().to_owned();
    let stored = load(connection, &genesis, Some(&signer)).await?.remove(&signer).unwrap_or_default();
    let mut kept = stored.clone();
    prune(&mut kept, &signer, log);
    let reply = match command {
        Command::Get(_) => served(&kept),
        Command::Put { state, notice, leave_obsolete, .. } => match admit(&kept, log, &signer, &state) {
            Err(reply) => reply,
            Ok(Admit::Same) => served(&kept),
            Ok(Admit::New(checked)) => match move_replica(connection, log, &checked, leave_obsolete).await? {
                Err(reply) => reply,
                Ok(change) => {
                    keep(&mut kept, &checked, state);
                    *notice.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = change;
                    served(&kept)
                }
            },
        },
    };
    save(connection, &genesis, &signer, &stored, &kept).await?;
    Ok(reply)
}

/// The replica of the list's data account (its `account_id`, which a v2 state
/// must name) follows the state, or the state isn't stored.
async fn move_replica(
    connection: &mut sqlx::PgConnection,
    log: &Membership,
    checked: &AccountStateV2,
    leave_obsolete: bool,
) -> Result<Result<Option<ReplicaChange>, Reply>, sqlx::Error> {
    let account = log.account_id();
    let now = chrono::Utc::now().timestamp();
    let moved = crate::account_store::apply_key_state(
        connection,
        account,
        checked.mode,
        &checked.kid,
        listed_kids(log),
        now,
        leave_obsolete,
    )
    .await
    .map_err(|error| sqlx::Error::Protocol(error.to_string()))?;
    let next = match moved {
        Err(refusal) => return Ok(Err(replica_refused(refusal))),
        Ok(None) => return Ok(Ok(None)),
        Ok(Some(next)) => next,
    };
    let astations = sqlx::query_scalar("SELECT astation_id FROM astation_accounts WHERE data_account = $1 ORDER BY astation_id")
        .bind(account)
        .fetch_all(&mut *connection)
        .await?;
    Ok(Ok(Some(ReplicaChange { data_account: account.into(), mode: next.mode, kid: checked.kid.clone(), astations })))
}

async fn load(
    connection: &mut sqlx::PgConnection,
    genesis: &str,
    signer: Option<&str>,
) -> Result<BTreeMap<String, Kept>, sqlx::Error> {
    let rows: Vec<(String, String, Vec<u8>, Vec<u8>)> = sqlx::query_as(
        "SELECT signer, mode, statement, signature FROM station_manager_account_states
         WHERE genesis_hash = $1 AND ($2::text IS NULL OR signer = $2)",
    )
    .bind(genesis)
    .bind(signer)
    .fetch_all(&mut *connection)
    .await?;
    let mut states: BTreeMap<String, Kept> = BTreeMap::new();
    for (signer, mode, statement, signature) in rows {
        if let Some(mode) = KeyMode::of_str(&mode) {
            *states.entry(signer).or_default().slot(mode) = Some(SignedStatement { statement, signature });
        }
    }
    Ok(states)
}

async fn save(
    connection: &mut sqlx::PgConnection,
    genesis: &str,
    signer: &str,
    stored: &Kept,
    kept: &Kept,
) -> Result<(), sqlx::Error> {
    for mode in KeyMode::ALL {
        if stored.get(mode) == kept.get(mode) {
            continue;
        }
        match kept.get(mode) {
            Some(state) => sqlx::query(
                "INSERT INTO station_manager_account_states (genesis_hash, signer, mode, statement, signature)
                 VALUES ($1, $2, $3, $4, $5)
                 ON CONFLICT (genesis_hash, signer, mode)
                 DO UPDATE SET statement = EXCLUDED.statement, signature = EXCLUDED.signature",
            )
            .bind(genesis)
            .bind(signer)
            .bind(mode.as_str())
            .bind(&state.statement)
            .bind(&state.signature)
            .execute(&mut *connection)
            .await?,
            None => sqlx::query(
                "DELETE FROM station_manager_account_states WHERE genesis_hash = $1 AND signer = $2 AND mode = $3",
            )
            .bind(genesis)
            .bind(signer)
            .bind(mode.as_str())
            .execute(&mut *connection)
            .await?,
        };
    }
    Ok(())
}

/// Runs in a list update's transaction. When the update ends a manager's role or
/// changes the newest `k_backup`'s kids, every copy `log` no longer serves is
/// deleted at once; reads prune the rest.
pub(super) async fn sync(
    connection: &mut sqlx::PgConnection,
    before: &Membership,
    log: &Membership,
) -> Result<(), sqlx::Error> {
    let managers = |list: &Membership| custodians(list).into_iter().map(|c| c.device_id).collect::<BTreeSet<_>>();
    if listed_kids(before) == listed_kids(log) && managers(before).is_subset(&managers(log)) {
        return Ok(());
    }
    let genesis = log.genesis_hash().to_hex();
    for (signer, stored) in load(connection, &genesis, None).await? {
        let mut kept = stored.clone();
        prune(&mut kept, &signer, log);
        save(connection, &genesis, &signer, &stored, &kept).await?;
    }
    Ok(())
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
    let command = if id_ok(&signer) { Ok(Command::Get(signer)) } else { Err(invalid()) };
    perform(&state, &genesis, &headers, command).await
}

/// At most `MAX_BODY` bytes of strict JSON with exactly the two fields.
async fn read_state(body: Body) -> Result<SignedStatement, Reply> {
    let bytes = to_bytes(body, MAX_BODY)
        .await
        .map_err(|_| error(StatusCode::PAYLOAD_TOO_LARGE, "account_state_too_large"))?;
    let value = StrictValue::parse(&bytes, MAX_BODY).map_err(|_| invalid())?;
    SignedStatement::from_json(value.value()).map_err(|refusal| refused(&refusal))
}

/// The only query a PUT takes. Anything else is refused, so a misspelled flag
/// can't quietly mean "wait".
pub(super) fn leave_obsolete(query: Option<&str>) -> Result<bool, Reply> {
    match query {
        None => Ok(false),
        Some("leave_obsolete=true") => Ok(true),
        Some(_) => Err(invalid()),
    }
}

pub(crate) async fn put(
    State(state): State<AppState>,
    Path((genesis, signer)): Path<(String, String)>,
    RawQuery(query): RawQuery,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    let notice = Notice::default();
    let command = async {
        let leave_obsolete = leave_obsolete(query.as_deref())?;
        if !id_ok(&signer) {
            return Err(invalid());
        }
        Ok(Command::Put { signer, state: read_state(body).await?, notice: notice.clone(), leave_obsolete })
    }
    .await;
    let reply = perform(&state, &genesis, &headers, command).await;
    let change = notice.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).take();
    if let (StatusCode::OK, Some(change)) = (reply.0, change) {
        announce(&state, change).await;
    }
    reply
}

/// Status displays only: `relayEncryptionGet` reads the replica itself.
async fn announce(state: &AppState, change: ReplicaChange) {
    let frame = json!({
        "type": "relayEncryptionChanged",
        "data_account": change.data_account,
        "mode": change.mode,
        "kid": change.kid,
    })
    .to_string();
    for astation in &change.astations {
        crate::relay::deliver_to_verified_astation(&state.relay, astation, frame.clone()).await;
    }
}

#[cfg(test)]
#[path = "manager_states_tests.rs"]
mod tests;
