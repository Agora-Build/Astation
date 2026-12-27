//! Unlock custody's slots (e2e-encryption.md "Unlock custody (#234)", "The
//! Station"): one host's copy for one custodian, kept as the exact bytes its
//! `custody_put` carried. Each put is one atomic step on its slot, as the
//! core's `ReferenceStore`: the slot's row is locked (or an absent slot
//! inserted only if still absent) at the list's head, held shared until commit.
use super::*;
use atem_client::{
    custody::{custodian, keeps, put_check, slot_of, Code, Outcome, PutAnswer, Slot},
    domain::ASTATION_CUSTODY_READ,
    encoding::{b64u, b64u_decode_array, enc},
    push::EpisodeKind,
};
use axum::response::{IntoResponse, Response};
use sqlx::PgConnection;

/// A put's tries when another put of the same slot or a serialization
/// conflict gets in first.
const ATTEMPTS: u32 = 8;
/// Atem keeps at most 8 live puts per link generation; the margin covers
/// answers still in flight when a put times out and is sent again.
pub(crate) const LIVE_PUTS: usize = 16;
/// Puts judged against the store at once on this replica, each holding one
/// pooled connection: a small share of the pool, whatever the hosts send.
pub(crate) const STORE_PUTS: usize = 2;
pub(crate) const CHALLENGE_MS: u64 = 60_000;
pub(crate) const MAX_CHALLENGES: i64 = 8;
pub(crate) const MAX_ID_BYTES: usize = 256;

#[derive(Debug)]
pub(crate) struct Unavailable;

pub(crate) enum Step {
    Answer(PutAnswer),
    /// The slot changed under the judgment: judge again.
    Moved,
}

fn contended(error: &sqlx::Error) -> bool {
    let code = error.as_database_error().and_then(|e| e.code());
    matches!(code.as_deref(), Some("40001" | "40P01"))
}

async fn slot_bytes(
    db: &mut PgConnection,
    genesis: &str,
    slot: &Slot,
    lock: bool,
) -> Result<Option<Vec<u8>>, sqlx::Error> {
    let sql = if lock {
        "SELECT object FROM station_custody_slots
         WHERE genesis_hash=$1 AND host_id=$2 AND device_id=$3 FOR UPDATE"
    } else {
        "SELECT object FROM station_custody_slots
         WHERE genesis_hash=$1 AND host_id=$2 AND device_id=$3"
    };
    sqlx::query_scalar(sql)
        .bind(genesis)
        .bind(&slot.host_id)
        .bind(&slot.device_id)
        .fetch_optional(&mut *db)
        .await
}

/// `put_check`'s first two steps, which read neither the list nor the slot:
/// a put that isn't a copy, or is another host's, is answered without the store.
pub(crate) fn judged_alone(object: &[u8], link_host: &str) -> Option<Outcome> {
    match slot_of(object) {
        None => Some(Outcome::Refused(Code::Malformed)),
        Some(slot) if slot.host_id != link_host => Some(Outcome::Refused(Code::NotThisHost)),
        Some(_) => None,
    }
}

/// One put at the list `list`, in the caller's transaction: the slot's copy
/// deleted if `keeps` no longer keeps it, the put judged by `put_check`, and
/// a `stored` put written only over exactly the bytes judged.
pub(crate) async fn put_at(
    db: &mut PgConnection,
    genesis: &str,
    link_host: &str,
    list: &Membership,
    object: &[u8],
) -> Result<Step, sqlx::Error> {
    let named = slot_of(object).filter(|slot| slot.host_id == link_host);
    let mut read = match &named {
        Some(slot) => slot_bytes(db, genesis, slot, true).await?,
        None => None,
    };
    if let (Some(slot), Some(bytes)) = (&named, &read) {
        if !keeps(slot, bytes, list) {
            delete_slot(db, genesis, slot, bytes).await?;
            read = None;
        }
    }
    let answer = put_check(object, link_host, list, read.as_deref());
    let Some(slot) = answer.slot.clone() else {
        return Ok(Step::Answer(answer));
    };
    let held = if answer.outcome == Outcome::Stored {
        let written = match &read {
            None => sqlx::query(
                "INSERT INTO station_custody_slots (genesis_hash, host_id, device_id, object)
                 VALUES ($1,$2,$3,$4) ON CONFLICT DO NOTHING",
            )
            .bind(genesis)
            .bind(&slot.host_id)
            .bind(&slot.device_id)
            .bind(object)
            .execute(&mut *db)
            .await?,
            Some(old) => sqlx::query(
                "UPDATE station_custody_slots SET object=$4
                 WHERE genesis_hash=$1 AND host_id=$2 AND device_id=$3 AND object=$5",
            )
            .bind(genesis)
            .bind(&slot.host_id)
            .bind(&slot.device_id)
            .bind(object)
            .bind(old)
            .execute(&mut *db)
            .await?,
        };
        written.rows_affected() == 1
    } else {
        // A locked row can't move before commit; an empty slot can fill.
        read.is_some() || slot_bytes(db, genesis, &slot, false).await?.is_none()
    };
    if !held {
        return Ok(Step::Moved);
    }
    if answer.outcome == Outcome::Stored && answer.slot_unreadable {
        tracing::warn!(
            host = %slot.host_id,
            device = %slot.device_id,
            "a custody put replaced slot bytes that didn't read as its copy"
        );
    }
    Ok(Step::Answer(answer))
}

async fn delete_slot(
    db: &mut PgConnection,
    genesis: &str,
    slot: &Slot,
    bytes: &[u8],
) -> Result<(), sqlx::Error> {
    sqlx::query(
        "DELETE FROM station_custody_slots
         WHERE genesis_hash=$1 AND host_id=$2 AND device_id=$3 AND object=$4",
    )
    .bind(genesis)
    .bind(&slot.host_id)
    .bind(&slot.device_id)
    .bind(bytes)
    .execute(&mut *db)
    .await?;
    Ok(())
}

/// The deletions at a new head: every copy `keeps` no longer keeps.
pub(crate) async fn sync(db: &mut PgConnection, genesis: &str, list: &Membership) -> Result<(), sqlx::Error> {
    let rows: Vec<(String, String, Vec<u8>)> = sqlx::query_as(
        "SELECT host_id, device_id, object FROM station_custody_slots WHERE genesis_hash=$1",
    )
    .bind(genesis)
    .fetch_all(&mut *db)
    .await?;
    for (host_id, device_id, bytes) in rows {
        let slot = Slot { host_id, device_id };
        if !keeps(&slot, &bytes, list) {
            delete_slot(db, genesis, &slot, &bytes).await?;
        }
    }
    Ok(())
}

fn list_of(genesis: &str, root: &Root) -> Option<Membership> {
    let hash = Hash32::from_hex(genesis).ok()?;
    let mut log = Membership::from_stored(&root.account, &hash, &root.membership).ok()?;
    log.advance(&now());
    Some(log)
}

impl RecoveryStore {
    /// A host's put on its current link, answered with the put's outcome.
    /// `Ok(None)`: the link is no longer current, so the put gets no answer.
    pub(crate) async fn custody_put(&self, link: &HostBinding, object: &[u8]) -> Result<Option<PutAnswer>, Unavailable> {
        let origin = self.delegated_origin.get().ok_or(Unavailable)?;
        if let Some(memory) = &self.memory {
            let mut roots = memory.lock().await;
            let Some((_, root)) = roots.get_mut(&link.genesis) else { return Ok(None) };
            let Some(log) = list_of(&link.genesis, root) else { return Ok(None) };
            if !delegated::current_link(root, &log, origin, link) {
                return Ok(None);
            }
            return Ok(Some(root.custody.put(object, &link.host, &log)));
        }
        let pool = self.pool.as_ref().ok_or(Unavailable)?;
        for _ in 0..ATTEMPTS {
            match self.custody_put_once(pool, origin, link, object).await {
                Ok(Some(Step::Answer(answer))) => return Ok(Some(answer)),
                Ok(Some(Step::Moved)) => {}
                Ok(None) => return Ok(None),
                Err(error) if contended(&error) => {}
                Err(error) => {
                    tracing::warn!(%error, "custody put failed");
                    return Err(Unavailable);
                }
            }
        }
        tracing::warn!("custody put still contended after {ATTEMPTS} tries");
        Err(Unavailable)
    }

    async fn custody_put_once(
        &self,
        pool: &PgPool,
        origin: &str,
        link: &HostBinding,
        object: &[u8],
    ) -> Result<Option<Step>, sqlx::Error> {
        let mut tx = pool.begin().await?;
        self.lock_delegated_recovery(&mut tx).await?;
        let policy = self.lock_route_policy(&mut tx).await?;
        // Shared: puts of other slots run together; a list change waits for them.
        let saved: Option<(String, Value)> = sqlx::query_as(
            "SELECT account_subject, state FROM remote_recovery_roots WHERE genesis_hash=$1 FOR SHARE",
        )
        .bind(&link.genesis)
        .fetch_optional(&mut *tx)
        .await?;
        let Some((owner, state)) = saved else { return Ok(None) };
        let root: Root = serde_json::from_value(state).map_err(|e| sqlx::Error::Protocol(e.to_string()))?;
        let Some(log) = list_of(&link.genesis, &root) else { return Ok(None) };
        if !delegated::current_link(&root, &log, origin, link) {
            return Ok(None);
        }
        let service =
            Self::route_service(&mut tx, policy.as_ref(), &owner, &root.account, &link.genesis, &link.room).await?;
        if !service.allows_relay() {
            return Ok(None);
        }
        let step = put_at(&mut tx, &link.genesis, &link.host, &log, object).await?;
        if matches!(step, Step::Answer(_)) {
            tx.commit().await?;
        }
        Ok(Some(step))
    }

    /// The owner's list and the transaction it was read in. `Err` is the reply,
    /// with `unavailable` as its 503 code.
    pub(super) async fn custody_root(
        &self,
        genesis: &str,
        owner: &str,
        unavailable: &'static str,
    ) -> Result<(sqlx::Transaction<'static, sqlx::Postgres>, Membership), Response> {
        let storage = || custody_error(StatusCode::SERVICE_UNAVAILABLE, unavailable);
        let (Some(pool), true) = (&self.pool, self.delegated_enabled()) else {
            return Err(storage());
        };
        let mut tx = pool.begin().await.map_err(|_| storage())?;
        let saved: Option<(String, Value)> = sqlx::query_as(
            "SELECT account_subject, state FROM remote_recovery_roots WHERE genesis_hash=$1",
        )
        .bind(genesis)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| storage())?;
        let Some((_, state)) = saved.filter(|(subject, _)| subject == owner) else {
            return Err(custody_error(StatusCode::NOT_FOUND, "recovery_record_not_found"));
        };
        let root: Root = serde_json::from_value(state).map_err(|_| storage())?;
        let log = list_of(genesis, &root).ok_or_else(storage)?;
        Ok((tx, log))
    }

    pub(crate) async fn custody_challenge(&self, genesis: &str, owner: &str, device: &str) -> Response {
        let (mut tx, log) = match self.custody_root(genesis, owner, "custody_unavailable").await {
            Ok(found) => found,
            Err(reply) => return reply,
        };
        if custodian(&log, device).is_none() {
            return custody_error(StatusCode::FORBIDDEN, "custody_read_refused");
        }
        let now = now().wall_ms;
        let challenge = b64u(&rand::Rng::gen::<[u8; 32]>(&mut rand::thread_rng()));
        let expires_at = now + CHALLENGE_MS;
        let minted = async {
            sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
                .bind(format!("custody-challenges/{genesis}/{device}"))
                .execute(&mut *tx)
                .await?;
            sqlx::query("DELETE FROM station_custody_challenges WHERE genesis_hash=$1 AND expires_at_ms<=$2")
                .bind(genesis)
                .bind(now as i64)
                .execute(&mut *tx)
                .await?;
            let live: i64 = sqlx::query_scalar(
                "SELECT count(*) FROM station_custody_challenges WHERE genesis_hash=$1 AND device_id=$2",
            )
            .bind(genesis)
            .bind(device)
            .fetch_one(&mut *tx)
            .await?;
            if live >= MAX_CHALLENGES {
                return Ok(false);
            }
            sqlx::query(
                "INSERT INTO station_custody_challenges (challenge, genesis_hash, device_id, expires_at_ms)
                 VALUES ($1,$2,$3,$4)",
            )
            .bind(&challenge)
            .bind(genesis)
            .bind(device)
            .bind(expires_at as i64)
            .execute(&mut *tx)
            .await?;
            tx.commit().await.map(|_| true)
        };
        match minted.await {
            Ok(true) => (StatusCode::OK, Json(json!({"challenge": challenge, "expires_at": expires_at}))).into_response(),
            Ok(false) => custody_error(StatusCode::TOO_MANY_REQUESTS, "custody_challenge_limit"),
            Err(error) => {
                tracing::warn!(%error, "custody challenge failed");
                custody_error(StatusCode::SERVICE_UNAVAILABLE, "custody_unavailable")
            }
        }
    }

    pub(crate) async fn custody_read(&self, genesis: &str, owner: &str, read: Read) -> Response {
        let (mut tx, log) = match self.custody_root(genesis, owner, "custody_unavailable").await {
            Ok(found) => found,
            Err(reply) => return reply,
        };
        let served = async {
            let signed = read.signed(&mut tx, genesis, &log, ASTATION_CUSTODY_READ).await?;
            let slot = Slot { host_id: read.host.clone(), device_id: read.device.clone() };
            let copy = if signed {
                slot_bytes(&mut tx, genesis, &slot, false).await?.filter(|bytes| keeps(&slot, bytes, &log))
            } else {
                None
            };
            tx.commit().await?;
            Ok::<_, sqlx::Error>((signed, copy))
        };
        match served.await {
            Ok((false, _)) => custody_error(StatusCode::FORBIDDEN, "custody_read_refused"),
            Ok((true, None)) => custody_error(StatusCode::NOT_FOUND, "custody_not_found"),
            Ok((true, Some(bytes))) => {
                (StatusCode::OK, [(axum::http::header::CONTENT_TYPE, "application/json")], bytes).into_response()
            }
            Err(error) => {
                tracing::warn!(%error, "custody read failed");
                custody_error(StatusCode::SERVICE_UNAVAILABLE, "custody_unavailable")
            }
        }
    }
}

impl RecoveryStore {
    pub(crate) async fn custody_unlocks(&self, genesis: &str, owner: &str, device: &str) -> Response {
        self.device_hints(genesis, owner, "custody_unlocks_unavailable", |push, now| {
            push.episode_hints(EpisodeKind::Unlock, device, now)
        })
        .await
    }

    pub(crate) async fn cred_request_hints(&self, genesis: &str, owner: &str, device: &str) -> Response {
        self.device_hints(genesis, owner, "cred_request_hints_unavailable", |push, now| {
            push.episode_hints(EpisodeKind::CredRequest, device, now)
        })
        .await
    }

    pub(crate) async fn task_hints(&self, genesis: &str, owner: &str, device: &str) -> Response {
        self.device_hints(genesis, owner, "task_hints_unavailable", |push, now| push.task_hints(device, now)).await
    }

    pub(crate) async fn key_hints(&self, genesis: &str, owner: &str, device: &str) -> Response {
        self.device_hints(genesis, owner, "key_hints_unavailable", |push, now| {
            push.episode_hints(EpisodeKind::KeyNeed, device, now)
        })
        .await
    }

    pub(crate) async fn astation_message_hints(&self, genesis: &str, owner: &str, device: &str) -> Response {
        self.device_hints(genesis, owner, "message_hints_unavailable", |push, now| {
            push.astation_message_hints(device, now)
        })
        .await
    }

    /// The owner's own root's hints for one device, `{"hints": [r9_hint text, …]}`.
    async fn device_hints(
        &self,
        genesis: &str,
        owner: &str,
        unavailable_code: &'static str,
        read: impl Fn(&super::super::push_ingress::PushState, u64) -> Vec<String>,
    ) -> Response {
        let unavailable = || custody_error(StatusCode::SERVICE_UNAVAILABLE, unavailable_code);
        let not_found = || custody_error(StatusCode::NOT_FOUND, "recovery_record_not_found");
        let now = now().wall_ms;
        let hints = if let Some(memory) = &self.memory {
            match memory.lock().await.get(genesis) {
                Some((subject, root)) if subject == owner => read(&root.push, now),
                _ => return not_found(),
            }
        } else if let Some(pool) = &self.pool {
            let saved: Result<Option<(String, Value)>, _> = sqlx::query_as(
                "SELECT account_subject, state FROM remote_recovery_roots WHERE genesis_hash=$1",
            )
            .bind(genesis)
            .fetch_optional(pool)
            .await;
            match saved {
                Ok(Some((subject, state))) if subject == owner => {
                    match serde_json::from_value::<Root>(state) {
                        Ok(root) => read(&root.push, now),
                        Err(_) => return unavailable(),
                    }
                }
                Ok(_) => return not_found(),
                Err(_) => return unavailable(),
            }
        } else {
            return unavailable();
        };
        (StatusCode::OK, Json(json!({"hints": hints}))).into_response()
    }
}

pub(crate) async fn unlocks(
    State(state): State<AppState>,
    Path((genesis, device)): Path<(String, String)>,
    headers: HeaderMap,
) -> Response {
    let owner = match subject(&state, &headers).await {
        Ok(owner) => owner,
        Err(reply) => return reply.into_response(),
    };
    if !delegated_recovery::canonical_genesis(&genesis) || !id_ok(&device) {
        return invalid_custody();
    }
    state.recovery.custody_unlocks(&genesis, &owner, &device).await
}

/// A native task sender's `task_status` hints (offline-tasks.md §4.4), read
/// while its app is open. They are sealed to the sender's `enc_key`.
pub(crate) async fn tasks(
    State(state): State<AppState>,
    Path((genesis, device)): Path<(String, String)>,
    headers: HeaderMap,
) -> Response {
    let owner = match subject(&state, &headers).await {
        Ok(owner) => owner,
        Err(reply) => return reply.into_response(),
    };
    if !delegated_recovery::canonical_genesis(&genesis) || !id_ok(&device) {
        return invalid_custody();
    }
    state.recovery.task_hints(&genesis, &owner, &device).await
}

/// A custodian's `key_needed` hints (K rotation v2). There is no provider
/// push for them: the app reads them while it runs.
pub(crate) async fn keys(
    State(state): State<AppState>,
    Path((genesis, device)): Path<(String, String)>,
    headers: HeaderMap,
) -> Response {
    let owner = match subject(&state, &headers).await {
        Ok(owner) => owner,
        Err(reply) => return reply.into_response(),
    };
    if !delegated_recovery::canonical_genesis(&genesis) || !id_ok(&device) {
        return invalid_custody();
    }
    state.recovery.key_hints(&genesis, &owner, &device).await
}

/// A custodian's `cred_requested` hints (credentials.md "Requests"), read
/// while its app is open. The request itself is sealed to its `enc_key`.
pub(crate) async fn cred_requests(
    State(state): State<AppState>,
    Path((genesis, device)): Path<(String, String)>,
    headers: HeaderMap,
) -> Response {
    let owner = match subject(&state, &headers).await {
        Ok(owner) => owner,
        Err(reply) => return reply.into_response(),
    };
    if !delegated_recovery::canonical_genesis(&genesis) || !id_ok(&device) {
        return invalid_custody();
    }
    state.recovery.cred_request_hints(&genesis, &owner, &device).await
}

/// A manager device's `astation_message` hints (Atem messages.md §4.3), read
/// while its app is open. They are sealed to that device's `enc_key`.
pub(crate) async fn messages(
    State(state): State<AppState>,
    Path((genesis, device)): Path<(String, String)>,
    headers: HeaderMap,
) -> Response {
    let owner = match subject(&state, &headers).await {
        Ok(owner) => owner,
        Err(reply) => return reply.into_response(),
    };
    if !delegated_recovery::canonical_genesis(&genesis) || !id_ok(&device) {
        return invalid_custody();
    }
    state.recovery.astation_message_hints(&genesis, &owner, &device).await
}

pub(super) fn custody_error(status: StatusCode, code: &'static str) -> Response {
    error(status, code).into_response()
}

pub(super) fn invalid_custody() -> Response {
    custody_error(StatusCode::BAD_REQUEST, "invalid_custody_request")
}

fn id_ok(id: &str) -> bool {
    !id.is_empty() && id.len() <= MAX_ID_BYTES && !id.chars().any(char::is_control)
}

/// A custodian's signed call about one host: the read of its own slot, or the
/// report of an unlock.
pub(crate) struct Read {
    pub(super) host: String,
    pub(super) device: String,
    challenge: String,
    signature: [u8; 64],
}

impl Read {
    /// The call's path and its two headers, or `None` when one is malformed.
    pub(super) fn parse(
        genesis: &str,
        host: String,
        device: String,
        headers: &HeaderMap,
    ) -> Option<Self> {
        let header = |name| headers.get(name).and_then(|v| v.to_str().ok());
        let challenge = header("astation-custody-challenge")
            .filter(|c| b64u_decode_array::<32>(c).is_ok_and(|raw| b64u(&raw) == *c))?;
        let signature =
            header("astation-custody-signature").and_then(|s| b64u_decode_array::<64>(s).ok())?;
        if !delegated_recovery::canonical_genesis(genesis) || !id_ok(&host) || !id_ok(&device) {
            return None;
        }
        Some(Read {
            host,
            device,
            challenge: challenge.to_owned(),
            signature,
        })
    }

    /// `enc([label, jcs({challenge, device_id, genesis_hash, host_id})])`.
    pub(super) fn message(&self, genesis: &str, label: &str) -> Option<Vec<u8>> {
        let body = jcs(&json!({
            "challenge": self.challenge,
            "device_id": self.device,
            "genesis_hash": genesis,
            "host_id": self.host,
        }))
        .ok()?;
        Some(enc(&[label.as_bytes(), body.as_bytes()]))
    }

    /// Whether a custodian at the head signed this call under `label` over a
    /// fresh challenge of its own. The challenge is spent by any call that
    /// presents it, whatever the outcome.
    pub(super) async fn signed(
        &self,
        db: &mut PgConnection,
        genesis: &str,
        log: &Membership,
        label: &str,
    ) -> Result<bool, sqlx::Error> {
        let issued: Option<(String, String, i64)> = sqlx::query_as(
            "DELETE FROM station_custody_challenges WHERE challenge=$1
             RETURNING genesis_hash, device_id, expires_at_ms",
        )
        .bind(&self.challenge)
        .fetch_optional(&mut *db)
        .await?;
        let fresh = issued.is_some_and(|(g, d, expires)| {
            g == genesis && d == self.device && expires > now().wall_ms as i64
        });
        Ok(fresh
            && custodian(log, &self.device).is_some_and(|c| {
                self.message(genesis, label)
                    .is_some_and(|message| c.auth_key.verify_raw(&message, &self.signature).is_ok())
            }))
    }
}

pub(crate) async fn challenge(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    let owner = match subject(&state, &headers).await {
        Ok(owner) => owner,
        Err(reply) => return reply.into_response(),
    };
    if !delegated_recovery::canonical_genesis(&genesis) {
        return invalid_custody();
    }
    let Ok(bytes) = to_bytes(body, 1024).await else { return invalid_custody() };
    let Ok(value) = StrictValue::parse(&bytes, 1024) else { return invalid_custody() };
    let device = match value.value().as_object() {
        Some(fields) if fields.len() == 1 => fields.get("device_id").and_then(Value::as_str),
        _ => None,
    };
    let Some(device) = device.filter(|d| id_ok(d)) else { return invalid_custody() };
    state.recovery.custody_challenge(&genesis, &owner, device).await
}

pub(crate) async fn read(
    State(state): State<AppState>,
    Path((genesis, host, device)): Path<(String, String, String)>,
    headers: HeaderMap,
) -> Response {
    let owner = match subject(&state, &headers).await {
        Ok(owner) => owner,
        Err(reply) => return reply.into_response(),
    };
    let Some(read) = Read::parse(&genesis, host, device, &headers) else {
        return invalid_custody();
    };
    state.recovery.custody_read(&genesis, &owner, read).await
}

#[cfg(test)]
#[path = "custody_tests.rs"]
pub(crate) mod tests;
