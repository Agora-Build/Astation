//! The network check (designs/projects/host-lock-station.md, sections 2 and 3):
//! the network a host's link comes from, as a keyed hash, compared with the one
//! recorded at the last reported unlock. PostgreSQL only: the link may be on
//! one replica and the read on the other.
use super::custody::{custody_error, invalid_custody, Read};
use super::host_presence::{connected, Listed};
use super::*;
use crate::relay::RelayHub;
use axum::response::{IntoResponse, Response};
use ring::hmac;
use sqlx::PgConnection;
use std::{net::IpAddr, time::Duration};

/// Astation's label: the core reserves the string and never signs or reads it.
const ASTATION_HOST_UNLOCKED: &str = "astation-host-unlocked-v1";

/// The network a link comes from: its public IPv4 address, or its IPv6 /64.
/// `None` for an address that names no public network (a proxy that didn't
/// pass the client's on, a private or loopback one): Station can't tell.
fn network(address: &str) -> Option<Vec<u8>> {
    let address: IpAddr = address.parse().ok()?;
    let address = match address {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(address, IpAddr::V4),
        v4 => v4,
    };
    match address {
        IpAddr::V4(v4) => {
            let local =
                v4.is_private() || v4.is_loopback() || v4.is_link_local() || v4.is_unspecified();
            (!local).then(|| v4.octets().to_vec())
        }
        IpAddr::V6(v6) => {
            let local = v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_unique_local()
                || v6.is_unicast_link_local();
            (!local).then(|| v6.octets()[..8].to_vec())
        }
    }
}

/// The key of the network hashes, made by whichever replica needs it first.
async fn link_key(pool: &PgPool) -> Result<hmac::Key, sqlx::Error> {
    let fresh: [u8; 32] = rand::Rng::gen(&mut rand::thread_rng());
    sqlx::query("INSERT INTO station_link_key (key) VALUES ($1) ON CONFLICT DO NOTHING")
        .bind(fresh.as_slice())
        .execute(pool)
        .await?;
    let key: Vec<u8> = sqlx::query_scalar("SELECT key FROM station_link_key")
        .fetch_one(pool)
        .await?;
    Ok(hmac::Key::new(hmac::HMAC_SHA256, &key))
}

/// A current host's route as presence lists it, read in the caller's
/// transaction. `None`: not a current host.
async fn listed(
    db: &mut PgConnection,
    genesis: &str,
    log: &Membership,
    host: &str,
) -> Result<Option<Listed>, sqlx::Error> {
    if log.host(host).is_none() {
        return Ok(None);
    }
    let routes: Option<Value> = sqlx::query_scalar(
        "SELECT state->'routes' FROM remote_recovery_roots WHERE genesis_hash=$1",
    )
    .bind(genesis)
    .fetch_optional(&mut *db)
    .await?
    .flatten();
    let routes: BTreeMap<String, HostBinding> = match routes {
        Some(routes) => {
            serde_json::from_value(routes).map_err(|e| sqlx::Error::Protocol(e.to_string()))?
        }
        None => BTreeMap::new(),
    };
    Ok(Listed::of(&routes, log, host))
}

fn unavailable_link() -> Response {
    custody_error(StatusCode::SERVICE_UNAVAILABLE, "link_unavailable")
}

impl RecoveryStore {
    /// A link that proved to be a host and the network it comes from, kept
    /// where both replicas read it. A failure leaves the network unknown.
    pub(crate) async fn record_host_link(&self, binding: &HostBinding, address: &str) {
        let Some(pool) = &self.pool else { return };
        let recorded = async {
            let network = match network(address) {
                Some(network) => {
                    let key = link_key(pool).await?;
                    Some(hmac::sign(&key, &network).as_ref().to_vec())
                }
                None => None,
            };
            sqlx::query(
                "INSERT INTO station_host_links (genesis_hash, host_id, link, link_network)
                 VALUES ($1,$2,$3,$4) ON CONFLICT (genesis_hash, host_id) DO UPDATE SET
                   link=EXCLUDED.link, link_network=EXCLUDED.link_network",
            )
            .bind(&binding.genesis)
            .bind(&binding.host)
            .bind(binding.connection.encode())
            .bind(network)
            .execute(pool)
            .await
        };
        match tokio::time::timeout(Duration::from_secs(3), recorded).await {
            Ok(Ok(_)) => {}
            Ok(Err(error)) => tracing::warn!(%error, "host link network not recorded"),
            Err(_) => tracing::warn!("host link network not recorded in time"),
        }
    }

    /// The mark of a second copy: an earlier link of the host still answered
    /// Station's ping when a new one proved. It stays until the host's lock is
    /// cleared: a statement with `locked` clear stored after one that had it set.
    pub(crate) async fn mark_copy(&self, genesis: &str, host: &str) {
        let Some(pool) = &self.pool else { return };
        let marked = sqlx::query(
            "INSERT INTO station_host_links (genesis_hash, host_id, copies) VALUES ($1,$2,true)
             ON CONFLICT (genesis_hash, host_id) DO UPDATE SET copies=true",
        )
        .bind(genesis)
        .bind(host)
        .execute(pool)
        .await;
        match marked {
            Ok(_) => tracing::warn!(%host, "a second copy of a host is connected: host marked"),
            Err(error) => tracing::warn!(%error, "second copy of a host not marked"),
        }
    }

    /// The marked hosts of a list, current or not.
    pub(super) async fn marked_hosts(&self, genesis: &str) -> Result<Vec<String>, sqlx::Error> {
        let Some(pool) = &self.pool else {
            return Ok(Vec::new());
        };
        sqlx::query_scalar(
            "SELECT host_id FROM station_host_links WHERE genesis_hash=$1 AND copies",
        )
        .bind(genesis)
        .fetch_all(pool)
        .await
    }

    /// A custodian's report of an unlock the host accepted: the network of the
    /// host's link now becomes the recorded one.
    async fn host_unlocked(
        &self,
        hub: &RelayHub,
        genesis: &str,
        owner: &str,
        call: Read,
    ) -> Response {
        let (mut tx, log) = match self.custody_root(genesis, owner, "link_unavailable").await {
            Ok(found) => found,
            Err(reply) => return reply,
        };
        let asked = async {
            let signed = call
                .signed(&mut tx, genesis, &log, ASTATION_HOST_UNLOCKED)
                .await?;
            let host = match signed {
                true => listed(&mut tx, genesis, &log, &call.host).await?,
                false => None,
            };
            tx.commit().await?;
            Ok::<_, sqlx::Error>((signed, host))
        };
        let host = match asked.await {
            Ok((false, _)) => return custody_error(StatusCode::FORBIDDEN, "custody_read_refused"),
            Ok((true, None)) => return custody_error(StatusCode::NOT_FOUND, "host_not_found"),
            Ok((true, Some(host))) => host,
            Err(error) => {
                tracing::warn!(%error, "unlock report failed");
                return unavailable_link();
            }
        };
        let link = match connected(hub, std::slice::from_ref(&host)).await {
            Ok(hosts) if hosts.contains(&host.host) => host.binding.as_ref(),
            Ok(_) => None,
            Err(error) => {
                tracing::warn!("unlock report: relay state unavailable: {error}");
                return unavailable_link();
            }
        };
        let (Some(link), Some(pool)) = (link, &self.pool) else {
            return custody_error(StatusCode::CONFLICT, "host_not_connected");
        };
        // Only the link that is the host's now, from a network Station could tell.
        let recorded = sqlx::query(
            "UPDATE station_host_links SET unlock_network=link_network, unlocked_at_ms=$4
             WHERE genesis_hash=$1 AND host_id=$2 AND link=$3 AND link_network IS NOT NULL",
        )
        .bind(genesis)
        .bind(&host.host)
        .bind(link.connection.encode())
        .bind(now().wall_ms as i64)
        .execute(pool)
        .await;
        match recorded {
            Ok(done) if done.rows_affected() == 1 => StatusCode::NO_CONTENT.into_response(),
            Ok(_) => custody_error(StatusCode::CONFLICT, "host_not_connected"),
            Err(error) => {
                tracing::warn!(%error, "unlock report not recorded");
                unavailable_link()
            }
        }
    }

    /// Conditions 2 and 3 of an automatic unlock, with the lock statement
    /// taken in the same snapshot.
    async fn host_link(&self, hub: &RelayHub, genesis: &str, owner: &str, host: &str) -> Response {
        let (mut tx, log) = match self.owned_list(genesis, owner, false).await {
            Ok(found) => found,
            Err(fault) => return fault.reply("link_unavailable"),
        };
        type Row = (Option<String>, Option<Vec<u8>>, Option<Vec<u8>>, bool);
        let read = async {
            let Some(listed) = listed(&mut tx, genesis, &log, host).await? else {
                return Ok(None);
            };
            let lock = host_lock::stored(&mut tx, genesis, host).await?;
            let row: Option<Row> = sqlx::query_as(
                "SELECT link, link_network, unlock_network, copies FROM station_host_links
                 WHERE genesis_hash=$1 AND host_id=$2",
            )
            .bind(genesis)
            .bind(host)
            .fetch_optional(&mut *tx)
            .await?;
            Ok::<_, sqlx::Error>(Some((listed, lock, row.unwrap_or_default())))
        };
        let (listed, lock, (link, link_network, unlock_network, copies)) = match read.await {
            Ok(Some(read)) => read,
            Ok(None) => return custody_error(StatusCode::NOT_FOUND, "host_not_found"),
            Err(error) => {
                tracing::warn!(%error, "host link read failed");
                return unavailable_link();
            }
        };
        drop(tx);
        let connected = match connected(hub, std::slice::from_ref(&listed)).await {
            Ok(hosts) => hosts.contains(&listed.host),
            Err(error) => {
                tracing::warn!("host link: relay state unavailable: {error}");
                return unavailable_link();
            }
        };
        // The recorded hash is of the host's link only while that link is the one connected.
        let current = connected
            && listed
                .binding
                .is_some_and(|binding| link == Some(binding.connection.encode()));
        let network = match (link_network, unlock_network) {
            (Some(now), Some(recorded)) if current && now == recorded => "same",
            (Some(_), Some(_)) if current => "changed",
            _ => "unknown",
        };
        let answer =
            json!({"connected": connected, "network": network, "copies": copies, "lock": lock});
        (StatusCode::OK, Json(answer)).into_response()
    }
}

pub(crate) async fn unlocked(
    State(state): State<AppState>,
    Path((genesis, host, device)): Path<(String, String, String)>,
    headers: HeaderMap,
) -> Response {
    let owner = match subject(&state, &headers).await {
        Ok(owner) => owner,
        Err(reply) => return reply.into_response(),
    };
    let Some(call) = Read::parse(&genesis, host, device, &headers) else {
        return invalid_custody();
    };
    state
        .recovery
        .host_unlocked(&state.relay, &genesis, &owner, call)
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
    state
        .recovery
        .host_link(&state.relay, &genesis, &owner, &host)
        .await
}

#[cfg(test)]
#[path = "host_link_tests.rs"]
mod tests;
