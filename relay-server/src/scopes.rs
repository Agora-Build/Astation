//! Who calls the memory, skill, vault and repos-document routes (Atem's v0.20.0
//! contracts: scopes.md "Who calls", projects.md section 3). A host calls with its
//! pairing session and `?id=<atem_id>`, an app with its account login and
//! `?id=<device id>`. Both are judged at the Station's device-list head, at each call.

use crate::account_store::VerifyError;
use crate::vault_routes::{err, ErrResp};
use crate::AppState;
use atem_client::membership::{MemberStatus, Membership};
use axum::http::{HeaderMap, StatusCode};
use std::collections::BTreeSet;

/// A device list at the Station's head, as these routes read it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Directory {
    /// The list's data account.
    pub account: String,
    /// Current hosts.
    pub hosts: BTreeSet<String>,
    /// Native members in effect that hold `manage`.
    pub managers: BTreeSet<String>,
    /// Native members in effect that don't.
    pub members: BTreeSet<String>,
}

impl Directory {
    pub(crate) fn of(log: &Membership) -> Self {
        let native = |id: &&str| {
            log.member(id).is_some_and(|m| m.status == MemberStatus::Active && m.member.is_native())
        };
        let (managers, members) = log
            .members()
            .into_iter()
            .filter(native)
            .map(str::to_owned)
            .partition(|id| log.current_manager_key(id).is_some());
        Self {
            account: log.account_id().to_owned(),
            hosts: log.hosts().map(|host| host.host_id.clone()).collect(),
            managers,
            members,
        }
    }
}

#[derive(Debug, serde::Deserialize)]
pub struct CallerQuery {
    /// A host's `atem_id`, or an app's device id.
    pub id: Option<String>,
}

/// What the device list names the caller.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Role {
    Host,
    Manager,
    /// An app's device that isn't a manager.
    Member,
}

pub(crate) struct Caller {
    /// The data account whose rows the call reads and writes.
    pub account: String,
    pub role: Role,
}

fn unavailable() -> ErrResp {
    err(StatusCode::SERVICE_UNAVAILABLE, "temporarily unavailable")
}

fn forbidden(words: &str) -> ErrResp {
    err(StatusCode::FORBIDDEN, words)
}

/// The caller of a request, or its refusal: 401 without a session or login, 400
/// without `?id=`, 403 when the device list doesn't name the caller, 503 when a
/// store is down. Nothing is read or written before this passes.
pub(crate) async fn caller(state: &AppState, headers: &HeaderMap, id: Option<&str>) -> Result<Caller, ErrResp> {
    let auth = headers.get("authorization").and_then(|h| h.to_str().ok()).unwrap_or("");
    let session =
        auth.strip_prefix("session ").or_else(|| auth.strip_prefix("Session ")).map(str::trim).filter(|s| !s.is_empty());
    let login = auth.strip_prefix("Bearer ").filter(|s| !s.is_empty());
    if session.is_none() && login.is_none() {
        return Err(err(StatusCode::UNAUTHORIZED, "missing session authorization"));
    }
    let id = id.filter(|s| !s.is_empty()).ok_or_else(|| err(StatusCode::BAD_REQUEST, "missing ?id=<client_id>"))?.to_string();
    match (session, login) {
        (Some(session), _) => host(state, session, id).await,
        (None, Some(token)) => app(state, token, id).await,
        (None, None) => Err(err(StatusCode::UNAUTHORIZED, "missing session authorization")),
    }
}

async fn data_account(state: &AppState, device: &str) -> Result<String, ErrResp> {
    state.accounts.resolve_data_account(device).await.map_err(|e| {
        tracing::error!("Account store error resolving data account: {}", e);
        unavailable()
    })
}

async fn host(state: &AppState, session: &str, id: String) -> Result<Caller, ErrResp> {
    let bound = state
        .identity
        .resolve_session(session, chrono::Utc::now().timestamp())
        .await
        .map_err(|e| {
            tracing::error!("Identity store error resolving a session: {}", e);
            unavailable()
        })?
        .ok_or_else(|| err(StatusCode::UNAUTHORIZED, "invalid or unbound session"))?;
    if bound.host.host != id {
        return Err(forbidden("?id= isn't this session's host"));
    }
    let account = data_account(state, &bound.astation_id).await?;
    let directory = state.recovery.directory(&bound.host.genesis).await.map_err(|e| {
        tracing::error!("Recovery store error reading a device list: {}", e);
        unavailable()
    })?;
    match directory {
        Some(list) if list.account == account && list.hosts.contains(&id) => Ok(Caller { account, role: Role::Host }),
        _ => Err(forbidden("this session's host isn't current in its device list")),
    }
}

/// An app's login owns its device list, and that list names the device.
async fn app(state: &AppState, token: &str, id: String) -> Result<Caller, ErrResp> {
    let subject = state.accounts.verify_access_token(token).await.map(|a| a.subject).map_err(|e| match e {
        VerifyError::Rejected | VerifyError::MissingBearer | VerifyError::MalformedBearer => {
            err(StatusCode::UNAUTHORIZED, "account login required")
        }
        VerifyError::InsufficientScope => forbidden("this login lacks the scope"),
        _ => unavailable(),
    })?;
    let account = data_account(state, &id).await?;
    let lists = state.recovery.directories_of(&subject, &account).await.map_err(|e| {
        tracing::error!("Recovery store error reading a login's device lists: {}", e);
        unavailable()
    })?;
    let mut named = lists.iter().filter(|list| list.managers.contains(&id) || list.members.contains(&id));
    match (named.next(), named.next()) {
        (Some(list), None) => {
            let role = if list.managers.contains(&id) { Role::Manager } else { Role::Member };
            Ok(Caller { account, role })
        }
        _ => Err(forbidden("this login's device list doesn't name this device")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use atem_client::membership::{Entry, HostNow};
    use atem_client::Hash32;

    /// Atem's vectors' list: managers mgr-1 and mgr-ed, viewer-1 without `manage`,
    /// mgr-old removed, svc-1 a service, dev-1 the current host, host-old removed.
    #[test]
    fn a_directory_holds_the_lists_current_hosts_and_native_members() {
        let f: serde_json::Value =
            serde_json::from_str(include_str!("credentials/fixtures/device-list-v1.json")).unwrap();
        let entries: Vec<Entry> = f["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| Entry::parse_bytes(e.to_string().as_bytes()).unwrap())
            .collect();
        let now = HostNow {
            wall_ms: f["now"]["wall_ms"].as_u64().unwrap(),
            mono_ms: f["now"]["mono_ms"].as_u64().unwrap(),
            boot_id: f["now"]["boot_id"].as_str().unwrap().into(),
        };
        let genesis = Hash32::from_hex(f["genesis_hash"].as_str().unwrap()).unwrap();
        let log = Membership::verify_chain(f["account_id"].as_str().unwrap(), &genesis, &entries, &now).unwrap().membership;
        let set = |ids: &[&str]| ids.iter().map(|id| id.to_string()).collect::<BTreeSet<_>>();
        assert_eq!(
            Directory::of(&log),
            Directory {
                account: "acct-1".into(),
                hosts: set(&["dev-1"]),
                managers: set(&["mgr-1", "mgr-ed"]),
                members: set(&["viewer-1"]),
            }
        );
    }
}
