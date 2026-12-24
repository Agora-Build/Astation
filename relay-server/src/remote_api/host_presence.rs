//! `GET /api/remote/v1/hosts/presence`: the account's own listed hosts that a
//! channel opened now would reach, and those marked for a second copy. It
//! grants nothing (every channel still resolves and fences its own route), so
//! it reads without locks or writes.
use super::*;
use crate::cluster::{
    directory::RoomInfo,
    ratelimit::{window_decision, RateDecision},
    StoreError,
};
use axum::{
    http::header::RETRY_AFTER,
    response::{IntoResponse, Response},
};
use std::collections::BTreeSet;

/// Per account subject across every replica. Each app polls every 15 s while
/// a host list is on screen, so this leaves room for about 15 at once.
const LIMIT_PER_MINUTE: u64 = 60;
const BUCKET: &str = "host-presence";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct PresenceQuery {
    genesis: String,
}

/// Where `host_target` sends a channel for one listed host.
pub(super) struct Listed {
    pub(super) host: String,
    room: String,
    pub(super) binding: Option<HostBinding>,
}

impl Listed {
    /// `None`: not a current host.
    pub(super) fn of(
        routes: &BTreeMap<String, HostBinding>,
        log: &Membership,
        host: &str,
    ) -> Option<Self> {
        let (room, binding, _) = route_of(routes, log, host).ok()?;
        Some(Listed {
            host: host.to_owned(),
            room: binding.map_or(room, |binding| binding.room.clone()),
            binding: binding.cloned(),
        })
    }
}

pub(crate) async fn presence(
    State(state): State<AppState>,
    Query(query): Query<PresenceQuery>,
    headers: HeaderMap,
) -> Response {
    if state.relay.is_draining() {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    }
    let subject = match subject(&state, &headers).await {
        Ok(subject) => subject,
        Err(reply) => return reply.into_response(),
    };
    if let RateDecision::Limited { retry_after_secs } =
        limit(&state, &subject, chrono::Utc::now().timestamp()).await
    {
        let retry_after = retry_after_secs.max(1).to_string();
        return (StatusCode::TOO_MANY_REQUESTS, [(RETRY_AFTER, retry_after)],
            error(StatusCode::TOO_MANY_REQUESTS, "rate_limited").1).into_response();
    }
    let listed = match state.recovery.listed_routes(&query.genesis, &subject).await {
        Ok(listed) => listed,
        Err(reply) => return reply.into_response(),
    };
    // The hosts marked for a second copy (host-lock-station.md), current ones only.
    let copies: BTreeSet<String> = match state.recovery.marked_hosts(&query.genesis).await {
        Ok(marked) => marked
            .into_iter()
            .filter(|host| listed.iter().any(|l| l.host == *host))
            .collect(),
        Err(e) => {
            tracing::error!("host presence: marks read failed: {}", e);
            return unavailable().into_response();
        }
    };
    match connected(&state.relay, &listed).await {
        Ok(hosts) => {
            let answer = json!({"connected": hosts, "copies": copies});
            (StatusCode::OK, Json(answer)).into_response()
        }
        Err(e) => {
            tracing::warn!("host presence: relay state unavailable: {}", e);
            error(StatusCode::SERVICE_UNAVAILABLE, "relay_state_unavailable").into_response()
        }
    }
}

impl RecoveryStore {
    /// Every current host of the subject's own list with the route a channel
    /// would take. Unknown and foreign lists answer as every recovery read does.
    async fn listed_routes(&self, genesis: &str, subject: &str) -> Result<Vec<Listed>, Reply> {
        let hash = Hash32::from_hex(genesis).map_err(|_| invalid())?;
        let not_found = || error(StatusCode::NOT_FOUND, "recovery_record_not_found");
        let (account, membership, routes) = if let Some(memory) = &self.memory {
            match memory.lock().await.get(genesis) {
                Some((owner, root)) if owner == subject => {
                    (root.account.clone(), root.membership.clone(), root.routes.clone())
                }
                _ => return Err(not_found()),
            }
        } else if let Some(pool) = &self.pool {
            let saved: Option<(String, Value, Value, Option<Value>)> = sqlx::query_as(
                "SELECT account_subject, state->'account', state->'membership', state->'routes' \
                 FROM remote_recovery_roots WHERE genesis_hash=$1",
            )
            .bind(genesis)
            .fetch_optional(pool)
            .await
            .map_err(|e| {
                tracing::error!("host presence: recovery read failed: {}", e);
                unavailable()
            })?;
            match saved {
                Some((owner, account, membership, routes)) if owner == subject => {
                    let routes: BTreeMap<String, HostBinding> = match routes {
                        Some(routes) => serde_json::from_value(routes).map_err(|_| unavailable())?,
                        None => BTreeMap::new(),
                    };
                    (serde_json::from_value(account).map_err(|_| unavailable())?, membership, routes)
                }
                _ => return Err(not_found()),
            }
        } else {
            return Err(unavailable());
        };
        let mut log = Membership::from_stored(&account, &hash, &membership).map_err(|_| unavailable())?;
        log.advance(&now());
        Ok(log
            .hosts()
            .filter_map(|host| Listed::of(&routes, &log, &host.host_id))
            .collect())
    }
}

/// A route is live while the shared directory holds its exact connection on a
/// live replica: a host's socket leaves it on close, a dead replica's entries
/// are dropped, and a replacement overwrites it. A proved binding outlives its
/// socket in storage, so the binding alone never counts.
pub(super) async fn connected(
    hub: &crate::relay::RelayHub,
    listed: &[Listed],
) -> Result<BTreeSet<String>, StoreError> {
    let rooms: BTreeSet<&str> = listed.iter().map(|l| l.room.as_str()).collect();
    let views = futures_util::future::try_join_all(rooms.iter().map(|room| hub.room(room))).await?;
    let views: HashMap<&str, RoomInfo> = rooms
        .into_iter()
        .zip(views)
        .filter_map(|(room, view)| Some((room, view?)))
        .collect();
    // This replica also knows whether its own socket is still open.
    let open = |connection: &crate::cluster::ConnRef| {
        connection.replica != hub.replica_id() || hub.local().contains(&connection.conn)
    };
    Ok(listed
        .iter()
        .filter(|listed| {
            let Some(room) = views.get(listed.room.as_str()) else { return false };
            match &listed.binding {
                Some(binding) => room.atems.get(&binding.atem_id) == Some(&binding.connection)
                    && open(&binding.connection),
                // Carrier A: unproved, reachable only while the room's owner is present.
                None => room.owner.is_some() && room.atems.get(&listed.host).is_some_and(open),
            }
        })
        .map(|listed| listed.host.clone())
        .collect())
}

async fn limit(state: &AppState, subject: &str, now: i64) -> RateDecision {
    let limiter = state.relay.rate_limiter();
    if limiter.backend_name() != "memory" {
        match limiter.hit(BUCKET, subject, LIMIT_PER_MINUTE, now).await {
            Ok(decision) => return decision,
            Err(e) => tracing::debug!("host presence: shared limit unavailable, this replica limits alone: {}", e),
        }
    }
    local_hit(subject, now)
}

/// The minute last swept, and each subject's minute and count.
type Windows = (i64, HashMap<String, (i64, u64)>);

/// One replica's windows when no shared limiter answers (a single instance, or
/// Redis down); the general per-IP limits still apply in front of it.
static LOCAL: std::sync::Mutex<Option<Windows>> = std::sync::Mutex::new(None);

fn local_hit(subject: &str, now: i64) -> RateDecision {
    let minute = now.div_euclid(60);
    let mut guard = LOCAL.lock().unwrap_or_else(|e| e.into_inner());
    let (swept, counts) = guard.get_or_insert_with(Default::default);
    if *swept != minute {
        counts.retain(|_, (window, _)| *window == minute);
        *swept = minute;
    }
    let window = counts.entry(subject.to_owned()).or_insert((minute, 0));
    if window.0 != minute {
        *window = (minute, 0);
    }
    window.1 += 1;
    window_decision(window.1, LIMIT_PER_MINUTE, now)
}

#[cfg(test)]
#[path = "host_presence_tests.rs"]
mod tests;
