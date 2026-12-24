//! A host's lock statement (designs/projects/host-lock-station.md, section 1):
//! the newest `atem-host-lock-v1` statement of each host id of a list, kept as
//! the bytes it was given. PostgreSQL only, as the custody slots: both replicas
//! read one database.
use super::*;
use crate::credentials::SignedWire;
use axum::response::{IntoResponse, Response};
use sqlx::{PgConnection, Postgres, Transaction};

const MAX_BODY: usize = 4096;

/// What the core's `verify_host_lock(log, statement)` gives back. The Station
/// reads only what its own rules need.
#[allow(dead_code)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Checked {
    pub host_id: String,
    pub counter: u64,
    pub locked: bool,
    pub auto: bool,
    pub time: u64,
    pub signer: Standing,
}

/// The signer's standing at the list's head.
#[allow(dead_code)] // `Former` comes only from the core's check.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Standing {
    Current,
    Former,
}

#[allow(dead_code)] // `Invalid` and `Refused` come only from the core's check.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Refusal {
    /// Malformed, or another account's statement.
    Invalid,
    /// The signer isn't a P-256 manager of the list, or the signature doesn't verify.
    Refused,
    /// This build can't check a statement.
    Unavailable,
}

/// The check of a statement's bytes and its signature against the list at its head.
pub(crate) type Check = fn(&Membership, &[u8], &[u8]) -> Result<Checked, Refusal>;

/// Until the SDK pin that brings `verify_host_lock`, every statement is refused, so nothing unverified is stored.
pub(crate) fn unverified(_: &Membership, _: &[u8], _: &[u8]) -> Result<Checked, Refusal> {
    Err(Refusal::Unavailable)
}

/// Why a list couldn't be opened for its login.
pub(super) enum Fault {
    NotFound,
    Unavailable,
}

impl From<sqlx::Error> for Fault {
    fn from(error: sqlx::Error) -> Self {
        tracing::warn!(%error, "host lock storage failed");
        Fault::Unavailable
    }
}

impl Fault {
    pub(super) fn reply(self, unavailable: &'static str) -> Response {
        match self {
            Fault::NotFound => {
                error(StatusCode::NOT_FOUND, "recovery_record_not_found").into_response()
            }
            Fault::Unavailable => {
                error(StatusCode::SERVICE_UNAVAILABLE, unavailable).into_response()
            }
        }
    }
}

fn refused(status: StatusCode, code: &'static str) -> Response {
    error(status, code).into_response()
}

fn unavailable_lock() -> Response {
    refused(StatusCode::SERVICE_UNAVAILABLE, "lock_unavailable")
}

/// The stored statement of a host id as the wire carries it, or `null`.
pub(crate) async fn stored(
    db: &mut PgConnection,
    genesis: &str,
    host: &str,
) -> Result<Value, sqlx::Error> {
    let held: Option<(Vec<u8>, Vec<u8>)> = sqlx::query_as(
        "SELECT statement, signature FROM station_host_locks WHERE genesis_hash=$1 AND host_id=$2",
    )
    .bind(genesis)
    .bind(host)
    .fetch_optional(&mut *db)
    .await?;
    Ok(held.map_or(Value::Null, |(statement, signature)| {
        json!(SignedWire::of(&statement, &signature))
    }))
}

impl RecoveryStore {
    fn host_lock_check(&self) -> Check {
        *self.host_lock_check.get_or_init(|| unverified)
    }

    #[cfg(test)]
    pub(crate) fn set_host_lock_check(&self, check: Check) {
        self.host_lock_check
            .set(check)
            .expect("set before the first statement is checked");
    }

    /// The login's own list at its head, in the transaction that read it: one
    /// snapshot for a read. A write takes the lock list appends take
    /// (`locked_root`), so the list can't change under it.
    pub(super) async fn owned_list(
        &self,
        genesis: &str,
        owner: &str,
        write: bool,
    ) -> Result<(Transaction<'static, Postgres>, Membership), Fault> {
        let pool = self.pool.as_ref().ok_or(Fault::Unavailable)?;
        if !delegated_recovery::canonical_genesis(genesis) {
            return Err(Fault::NotFound);
        }
        let hash = Hash32::from_hex(genesis).map_err(|_| Fault::NotFound)?;
        let mut tx = pool.begin().await?;
        let scope = if write {
            sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))").bind(genesis)
        } else {
            sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        };
        scope.execute(&mut *tx).await?;
        let saved: Option<(String, String, Value)> = sqlx::query_as(
            "SELECT account_subject, state->>'account', state->'membership' FROM remote_recovery_roots WHERE genesis_hash=$1",
        )
        .bind(genesis)
        .fetch_optional(&mut *tx)
        .await?;
        let Some((_, account, membership)) = saved.filter(|(subject, ..)| subject == owner) else {
            return Err(Fault::NotFound);
        };
        let mut log = Membership::from_stored(&account, &hash, &membership)
            .map_err(|_| Fault::Unavailable)?;
        log.advance(&now());
        Ok((tx, log))
    }

    async fn put_host_lock(
        &self,
        genesis: &str,
        owner: &str,
        host: &str,
        sent: Option<(Vec<u8>, Vec<u8>)>,
    ) -> Response {
        let (mut tx, log) = match self.owned_list(genesis, owner, true).await {
            Ok(found) => found,
            Err(fault) => return fault.reply("lock_unavailable"),
        };
        let Some((statement, signature)) = sent else {
            return refused(StatusCode::BAD_REQUEST, "invalid_lock");
        };
        if log.host(host).is_none() {
            return refused(StatusCode::NOT_FOUND, "host_not_found");
        }
        let held: Result<Option<(i64, Vec<u8>, Vec<u8>)>, _> = sqlx::query_as(
            "SELECT counter, statement, signature FROM station_host_locks WHERE genesis_hash=$1 AND host_id=$2",
        )
        .bind(genesis)
        .bind(host)
        .fetch_optional(&mut *tx)
        .await;
        let Ok(held) = held else {
            return unavailable_lock();
        };
        // A retry: these bytes were checked when they were stored.
        if let Some((counter, ..)) = held
            .as_ref()
            .filter(|(_, s, g)| *s == statement && *g == signature)
        {
            return (StatusCode::OK, Json(json!({"counter": counter}))).into_response();
        }
        let checked = match (self.host_lock_check())(&log, &statement, &signature) {
            Ok(checked) if checked.host_id != host => {
                return refused(StatusCode::BAD_REQUEST, "invalid_lock")
            }
            Ok(checked) if checked.signer != Standing::Current => {
                return refused(StatusCode::FORBIDDEN, "lock_refused")
            }
            Ok(checked) => checked,
            Err(Refusal::Invalid) => return refused(StatusCode::BAD_REQUEST, "invalid_lock"),
            Err(Refusal::Refused) => return refused(StatusCode::FORBIDDEN, "lock_refused"),
            Err(Refusal::Unavailable) => return unavailable_lock(),
        };
        let next = held.as_ref().map_or(1, |(counter, ..)| counter + 1);
        if i64::try_from(checked.counter) != Ok(next) {
            let lock = held.map_or(Value::Null, |(_, statement, signature)| {
                json!(SignedWire::of(&statement, &signature))
            });
            return (
                StatusCode::CONFLICT,
                Json(json!({"error": {"code": "lock_conflict"}, "lock": lock})),
            )
                .into_response();
        }
        let written = async {
            sqlx::query(
                "INSERT INTO station_host_locks (genesis_hash, host_id, counter, statement, signature)
                 VALUES ($1,$2,$3,$4,$5) ON CONFLICT (genesis_hash, host_id) DO UPDATE SET
                   counter=EXCLUDED.counter, statement=EXCLUDED.statement, signature=EXCLUDED.signature",
            )
            .bind(genesis)
            .bind(host)
            .bind(next)
            .bind(&statement)
            .bind(&signature)
            .execute(&mut *tx)
            .await?;
            if !checked.locked {
                // Signed under the owner's confirmation: the mark of a second copy ends.
                sqlx::query(
                    "UPDATE station_host_links SET copies=false WHERE genesis_hash=$1 AND host_id=$2",
                )
                .bind(genesis)
                .bind(host)
                .execute(&mut *tx)
                .await?;
            }
            tx.commit().await
        };
        match written.await {
            Ok(()) => (StatusCode::OK, Json(json!({"counter": next}))).into_response(),
            Err(error) => {
                tracing::warn!(%error, "host lock write failed");
                unavailable_lock()
            }
        }
    }

    async fn host_lock(&self, genesis: &str, owner: &str, host: &str) -> Response {
        let (mut tx, _) = match self.owned_list(genesis, owner, false).await {
            Ok(found) => found,
            Err(fault) => return fault.reply("lock_unavailable"),
        };
        match stored(&mut tx, genesis, host).await {
            Ok(lock) => (StatusCode::OK, Json(json!({"lock": lock}))).into_response(),
            Err(error) => {
                tracing::warn!(%error, "host lock read failed");
                unavailable_lock()
            }
        }
    }
}

/// Exactly `{"statement","signature"}`, a credential statement's form on the wire.
async fn wire(body: Body) -> Option<(Vec<u8>, Vec<u8>)> {
    let bytes = to_bytes(body, MAX_BODY).await.ok()?;
    let value = StrictValue::parse(&bytes, MAX_BODY).ok()?.into_value();
    let (statement, signature) = serde_json::from_value::<SignedWire>(value)
        .ok()?
        .decode()
        .ok()?;
    (!statement.is_empty() && !signature.is_empty()).then_some((statement, signature))
}

pub(crate) async fn put(
    State(state): State<AppState>,
    Path((genesis, host)): Path<(String, String)>,
    headers: HeaderMap,
    body: Body,
) -> Response {
    let owner = match subject(&state, &headers).await {
        Ok(owner) => owner,
        Err(reply) => return reply.into_response(),
    };
    state
        .recovery
        .put_host_lock(&genesis, &owner, &host, wire(body).await)
        .await
}

pub(crate) async fn get(
    State(state): State<AppState>,
    Path((genesis, host)): Path<(String, String)>,
    headers: HeaderMap,
) -> Response {
    let owner = match subject(&state, &headers).await {
        Ok(owner) => owner,
        Err(reply) => return reply.into_response(),
    };
    state.recovery.host_lock(&genesis, &owner, &host).await
}

#[cfg(test)]
#[path = "host_lock_tests.rs"]
pub(crate) mod tests;
