//! Who calls the memory, skill, vault and repos-document routes, and what each
//! caller is sent (Atem's v0.20.0 contracts: scopes.md, projects.md section 3).
//! A host calls with its pairing session and `?id=<atem_id>`, an app with its
//! account login, `?id=<device id>&genesis=<its device list>` and that device's
//! signature over the request. The session or login is checked before a body is
//! read (`authenticate`); then both are judged at the Station's device-list
//! head, at each call (`caller`), and again by each write, under the list's lock
//! (`Judged::hold`).

use crate::account_store::VerifyError;
use crate::identity_store::BoundSession;
use crate::knowledge_store::KnowledgeStore;
use crate::remote_api::recovery::RecoveryStore;
use crate::vault_routes::{err, ErrResp};
use crate::vault_store::VaultStore;
use crate::AppState;
use atem_client::canonical::{jcs, sha256_hex};
use atem_client::encoding::{b64u_decode_array, enc};
use atem_client::membership::{MemberStatus, Membership};
use atem_client::PublicKey;
use axum::extract::OriginalUri;
use axum::http::{request::Parts, StatusCode};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

/// A row's four scope fields, all in the clear (scopes.md, "The scope on a row").
/// Two rows are in the same scope when all four are equal.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize, sqlx::FromRow)]
pub struct Scope {
    /// `global`, `host`, `project` or `repo`.
    pub scope: String,
    /// The host's `atem_id` when `scope` is `host`, else `""`.
    #[serde(default)]
    pub host: String,
    /// The project's id when `scope` is `project`, else `""`.
    #[serde(default)]
    pub project: String,
    /// The keyed hash of the repo key when `scope` is `repo`, else `""`.
    #[serde(default)]
    pub repo: String,
}

impl Scope {
    #[cfg(test)]
    pub(crate) fn global() -> Self {
        Self { scope: "global".into(), ..Default::default() }
    }

    #[cfg(test)]
    pub(crate) fn host(id: &str) -> Self {
        Self { scope: "host".into(), host: id.into(), ..Default::default() }
    }

    #[cfg(test)]
    pub(crate) fn project(id: &str) -> Self {
        Self { scope: "project".into(), project: id.into(), ..Default::default() }
    }

    #[cfg(test)]
    pub(crate) fn repo(hash: &str) -> Self {
        Self { scope: "repo".into(), repo: hash.into(), ..Default::default() }
    }

    /// Exactly the field its `scope` uses is set. Postgres can't store a NUL.
    pub(crate) fn well_formed(&self) -> bool {
        let set = match self.scope.as_str() {
            "global" => [false, false, false],
            "host" => [true, false, false],
            "project" => [false, true, false],
            "repo" => [false, false, true],
            _ => return false,
        };
        [&self.host, &self.project, &self.repo]
            .iter()
            .zip(set)
            .all(|(field, used)| field.is_empty() != used && !field.contains('\0'))
    }
}

/// What a caller is sent (scopes.md, "What Station sends").
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reach {
    /// A manager: every row.
    Manager,
    /// A current host: `global` and `repo` rows, its own `host` rows, and the
    /// `project` rows of the live projects whose `hosts` hold it.
    Host { id: String, projects: Vec<String> },
}

impl Reach {
    #[cfg(test)]
    pub(crate) fn of_host(id: &str, projects: &[&str]) -> Self {
        Reach::Host { id: id.into(), projects: projects.iter().map(|project| project.to_string()).collect() }
    }

    pub fn sent(&self, scope: &Scope) -> bool {
        match (self, scope.scope.as_str()) {
            (Reach::Manager, _) => true,
            (Reach::Host { .. }, "global" | "repo") => true,
            (Reach::Host { id, .. }, "host") => scope.host == *id,
            (Reach::Host { projects, .. }, "project") => projects.contains(&scope.project),
            _ => false,
        }
    }

    /// The host a query filters by; `None` reads every row.
    pub(crate) fn host(&self) -> Option<&str> {
        match self {
            Reach::Manager => None,
            Reach::Host { id, .. } => Some(id),
        }
    }

    /// That host's projects, for the same query.
    pub(crate) fn projects(&self) -> &[String] {
        match self {
            Reach::Manager => &[],
            Reach::Host { projects, .. } => projects,
        }
    }
}

/// A WHERE clause's test that a row is sent to the host bound as `$host`
/// (NULL for a manager), whose projects are bound as `$projects`. Kept beside
/// [`Reach::sent`]: the two are one rule.
pub(crate) fn sent_sql(host: &str, projects: &str) -> String {
    format!(
        "({host}::text IS NULL OR scope IN ('global', 'repo') OR (scope = 'host' AND host = {host}) \
         OR (scope = 'project' AND project = ANY({projects}::text[])))"
    )
}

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
    /// The `auth_key` of each native member in effect.
    pub keys: BTreeMap<String, PublicKey>,
    /// Each live project's hosts, by the project's id.
    pub projects: BTreeMap<String, BTreeSet<String>>,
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
        let keys = log
            .members()
            .into_iter()
            .filter(native)
            .filter_map(|id| Some((id.to_owned(), log.member(id)?.member.auth_key.clone())))
            .collect();
        Self {
            account: log.account_id().to_owned(),
            hosts: log.hosts().map(|host| host.host_id.clone()).collect(),
            managers,
            members,
            keys,
            projects: log.projects().map(|project| (project.id.clone(), project.hosts.iter().cloned().collect())).collect(),
        }
    }

    /// Whether a scope's host or project is live in this list.
    fn live(&self, scope: &Scope) -> bool {
        match scope.scope.as_str() {
            "host" => self.hosts.contains(&scope.host),
            "project" => self.projects.contains_key(&scope.project),
            _ => true,
        }
    }

    /// What the host `id` is sent.
    fn host_reach(&self, id: &str) -> Reach {
        let projects =
            self.projects.iter().filter(|(_, hosts)| hosts.contains(id)).map(|(project, _)| project.clone()).collect();
        Reach::Host { id: id.to_owned(), projects }
    }
}

/// Erases every row in the scope of a host or a project that a stored change
/// removed from the list, history included (scopes.md, "When things change").
/// No deletion rows are left: each host acts on the device list.
pub(crate) async fn erase(conn: &mut sqlx::PgConnection, before: &Directory, after: &Directory) -> Result<(), sqlx::Error> {
    let hosts: Vec<&str> = before.hosts.difference(&after.hosts).map(String::as_str).collect();
    let projects: Vec<&str> =
        before.projects.keys().filter(|id| !after.projects.contains_key(*id)).map(String::as_str).collect();
    if hosts.is_empty() && projects.is_empty() {
        return Ok(());
    }
    let gone = "((scope = 'host' AND host = ANY($2)) OR (scope = 'project' AND project = ANY($3)))";
    for sql in [
        format!("DELETE FROM memories WHERE account_id = $1 AND {gone}"),
        format!("DELETE FROM skill_versions WHERE account_id = $1 AND {gone}"),
        format!("DELETE FROM vault_entries WHERE vault_id IN (SELECT vault_id FROM vaults WHERE work_session_id = $1 AND {gone})"),
        format!("DELETE FROM vaults WHERE work_session_id = $1 AND {gone}"),
    ] {
        sqlx::query(&sql).bind(&after.account).bind(&hosts).bind(&projects).execute(&mut *conn).await?;
    }
    Ok(())
}

#[derive(Debug, serde::Deserialize)]
pub struct CallerQuery {
    /// A host's `atem_id`, or an app's device id.
    pub id: Option<String>,
    /// An app's device list. A host's session already names its list.
    pub genesis: Option<String>,
}

/// What the device list names the caller.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Role {
    Host,
    Manager,
    /// An app's device that isn't a manager.
    Member,
}

/// A caller as the device list judged it, for a write to judge again.
#[derive(Debug, Clone)]
pub struct Judged {
    genesis: String,
    account: String,
    id: String,
    role: Role,
}

/// Why a write, under the list's lock, is refused.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Stale {
    /// The list no longer names the caller what it was judged: 403.
    Caller,
    /// A new row's host or project is no longer live, or the host left the project: `out of scope`.
    Scope,
}

/// The 403 of a write whose caller the list stopped naming after it was judged.
pub(crate) const NOT_CURRENT: &str = "the device list no longer names this caller";

impl Judged {
    /// Takes the device list's lock for the rest of `conn`'s transaction (the
    /// lock an append holds while it erases a removed host's or project's rows), then judges
    /// again at the head: the caller is what it was, and a new row's `scope` is
    /// live and still sent to it. Call it first in a write: the list's lock comes
    /// before an account's.
    pub(crate) async fn hold(&self, conn: &mut sqlx::PgConnection, scope: Option<&Scope>) -> Result<Result<(), Stale>, sqlx::Error> {
        let Some(directory) = RecoveryStore::locked_directory(conn, &self.genesis).await? else {
            return Ok(Err(Stale::Caller));
        };
        let named = match self.role {
            Role::Host => &directory.hosts,
            Role::Manager => &directory.managers,
            Role::Member => &directory.members,
        };
        let sent = |scope: &Scope| self.role != Role::Host || directory.host_reach(&self.id).sent(scope);
        Ok(if directory.account != self.account || !named.contains(&self.id) {
            Err(Stale::Caller)
        } else if scope.is_some_and(|scope| !(directory.live(scope) && sent(scope))) {
            Err(Stale::Scope)
        } else {
            Ok(())
        })
    }
}

fn held_vault(state: &AppState, judged: &Option<Judged>) -> Arc<dyn VaultStore> {
    judged.as_ref().and_then(|judged| state.vault.held(judged)).unwrap_or_else(|| state.vault.clone())
}

/// A device the list names.
pub(crate) struct Caller {
    /// The data account whose rows the call reads and writes.
    pub account: String,
    /// `?id=`: a host's `atem_id`, or an app's device id.
    pub id: String,
    pub role: Role,
    directory: Directory,
    /// `None` where the list isn't in Postgres, so no write can lock it.
    judged: Option<Judged>,
}

impl Caller {
    /// The vault store for this caller's writes: each judges it again under the list's lock.
    pub(crate) fn vault(&self, state: &AppState) -> Arc<dyn VaultStore> {
        held_vault(state, &self.judged)
    }
}

/// The caller of a memory, skill or vault call: a current host or a manager's app.
pub(crate) struct RowsCaller {
    pub account: String,
    /// Recorded as a vault's `created_by` and an entry's `writer_id`.
    pub id: String,
    /// What the caller is sent.
    pub reach: Reach,
    directory: Directory,
    judged: Option<Judged>,
}

impl RowsCaller {
    /// The stores for this caller's writes: each judges it again under the list's lock.
    pub(crate) fn knowledge(&self, state: &AppState) -> Arc<dyn KnowledgeStore> {
        self.judged.as_ref().and_then(|judged| state.knowledge.held(judged)).unwrap_or_else(|| state.knowledge.clone())
    }

    pub(crate) fn vault(&self, state: &AppState) -> Arc<dyn VaultStore> {
        held_vault(state, &self.judged)
    }

    pub(crate) fn sent(&self, scope: &Scope) -> bool {
        self.reach.sent(scope)
    }

    /// A new row may take this scope: the caller is sent it, and its host or project is live.
    pub(crate) fn may_write(&self, scope: &Scope) -> bool {
        self.sent(scope) && self.directory.live(scope)
    }
}

fn unavailable() -> ErrResp {
    err(StatusCode::SERVICE_UNAVAILABLE, "temporarily unavailable")
}

fn forbidden(words: &str) -> ErrResp {
    err(StatusCode::FORBIDDEN, words)
}

/// The label of the message an app's device signs with a request (README, "Calls from an app").
const ROWS_REQUEST: &str = "astation-rows-request-v1";
/// How far a signed request's time may be from the Station's clock.
const SIGNED_WITHIN_MS: u64 = 120_000;
const UNSIGNED: &str = "this request isn't signed by a device of this login's device list";

/// The message an app's device signs with a request:
/// `enc([label, jcs({body_sha256, device_id, genesis_hash, method, path, time})])`.
fn signed_message(id: &str, genesis: &str, method: &str, path: &str, body: &[u8], time: u64) -> Option<Vec<u8>> {
    let message = jcs(&serde_json::json!({
        "body_sha256": sha256_hex(body),
        "device_id": id,
        "genesis_hash": genesis,
        "method": method,
        "path": path,
        "time": time,
    }))
    .ok()?;
    Some(enc(&[ROWS_REQUEST.as_bytes(), message.as_bytes()]))
}

/// Whether the device `id` of `directory` signed this request, within two minutes of now:
/// [`signed_message`] under its `auth_key`.
fn signed(directory: &Directory, genesis: &str, id: &str, parts: &Parts, body: &[u8]) -> bool {
    let header = |name: &str| parts.headers.get(name).and_then(|value| value.to_str().ok());
    let time = header("astation-device-time")
        .filter(|text| !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit()))
        .and_then(|text| text.parse::<u64>().ok());
    let signature = header("astation-device-signature").and_then(|text| b64u_decode_array::<64>(text).ok());
    let (Some(time), Some(signature), Some(key)) = (time, signature, directory.keys.get(id)) else { return false };
    let now = chrono::Utc::now().timestamp_millis().max(0) as u64;
    if now.abs_diff(time) > SIGNED_WITHIN_MS {
        return false;
    }
    // As sent: a nested router strips its prefix from `parts.uri`.
    let uri = parts.extensions.get::<OriginalUri>().map_or(&parts.uri, |original| &original.0);
    let path = uri.path_and_query().map_or("", |sent| sent.as_str());
    signed_message(id, genesis, parts.method.as_str(), path, body, time)
        .is_some_and(|message| key.verify_raw(&message, &signature).is_ok())
}

/// A session or login that passed, before the device list judges whose it is.
pub(crate) enum Credential {
    /// A host's pairing session, as it was bound.
    Session(BoundSession),
    /// An app's account login: its subject.
    Login(String),
}

/// The request's session or login: 401 without one that passes, 503 when a store
/// is down. It needs no body, so a caller refused here never has its body read.
pub(crate) async fn authenticate(state: &AppState, parts: &Parts) -> Result<Credential, ErrResp> {
    let auth = parts.headers.get("authorization").and_then(|h| h.to_str().ok()).unwrap_or("");
    let session =
        auth.strip_prefix("session ").or_else(|| auth.strip_prefix("Session ")).map(str::trim).filter(|s| !s.is_empty());
    let login = auth.strip_prefix("Bearer ").filter(|s| !s.is_empty());
    match (session, login) {
        (Some(session), _) => state
            .identity
            .resolve_session(session, chrono::Utc::now().timestamp())
            .await
            .map_err(|e| {
                tracing::error!("Identity store error resolving a session: {}", e);
                unavailable()
            })?
            .map(Credential::Session)
            .ok_or_else(|| err(StatusCode::UNAUTHORIZED, "invalid or unbound session")),
        (None, Some(token)) => {
            state.accounts.verify_access_token(token).await.map(|a| Credential::Login(a.subject)).map_err(|e| match e {
                VerifyError::Rejected | VerifyError::MissingBearer | VerifyError::MalformedBearer => {
                    err(StatusCode::UNAUTHORIZED, "account login required")
                }
                VerifyError::InsufficientScope => forbidden("this login lacks the scope"),
                _ => unavailable(),
            })
        }
        (None, None) => Err(err(StatusCode::UNAUTHORIZED, "missing session authorization")),
    }
}

/// The caller the device list names for `who`, or its refusal: 400 without
/// `?id=`, 403 when the list doesn't name the caller, 503 when a store is down.
/// Nothing is read or written before this passes. `signed_body` is the body as
/// received, which an app's device must have signed with the request; `None`
/// asks an app for no signature.
pub(crate) async fn caller(
    state: &AppState,
    who: Credential,
    parts: &Parts,
    signed_body: Option<&[u8]>,
    id: Option<&str>,
    genesis: Option<&str>,
) -> Result<Caller, ErrResp> {
    let id = id.filter(|s| !s.is_empty()).ok_or_else(|| err(StatusCode::BAD_REQUEST, "missing ?id=<client_id>"))?.to_string();
    match who {
        Credential::Session(bound) => host(state, bound, id).await,
        Credential::Login(subject) => app(state, &subject, id, genesis, signed_body.map(|body| (parts, body))).await,
    }
}

async fn data_account(state: &AppState, device: &str) -> Result<String, ErrResp> {
    state.accounts.resolve_data_account(device).await.map_err(|e| {
        tracing::error!("Account store error resolving data account: {}", e);
        unavailable()
    })
}

fn judged(state: &AppState, genesis: &str, account: &str, id: &str, role: Role) -> Option<Judged> {
    state.recovery.locks(genesis).then(|| Judged { genesis: genesis.into(), account: account.into(), id: id.into(), role })
}

async fn host(state: &AppState, bound: BoundSession, id: String) -> Result<Caller, ErrResp> {
    if bound.host.host != id {
        return Err(forbidden("?id= isn't this session's host"));
    }
    let account = data_account(state, &bound.astation_id).await?;
    let directory = state.recovery.directory(&bound.host.genesis).await.map_err(|e| {
        tracing::error!("Recovery store error reading a device list: {}", e);
        unavailable()
    })?;
    match directory {
        Some((_, directory)) if directory.account == account && directory.hosts.contains(&id) => {
            let judged = judged(state, &bound.host.genesis, &account, &id, Role::Host);
            Ok(Caller { account, id, role: Role::Host, directory, judged })
        }
        _ => Err(forbidden("this session's host isn't current in its device list")),
    }
}

/// An app names its device list: its login owns that list, the list names the
/// device, and (when `asked`) the device signed the request. One refusal covers a
/// missing or malformed header, a time too far off, a device the list doesn't
/// name and a signature that doesn't verify.
async fn app(
    state: &AppState,
    subject: &str,
    id: String,
    genesis: Option<&str>,
    asked: Option<(&Parts, &[u8])>,
) -> Result<Caller, ErrResp> {
    let genesis = genesis
        .filter(|s| !s.is_empty())
        .ok_or_else(|| err(StatusCode::BAD_REQUEST, "missing ?genesis=<device list>"))?;
    let listed = state.recovery.directory(genesis).await.map_err(|e| {
        tracing::error!("Recovery store error reading a device list: {}", e);
        unavailable()
    })?;
    let role = |directory: &Directory| {
        if directory.managers.contains(&id) {
            Some(Role::Manager)
        } else {
            directory.members.contains(&id).then_some(Role::Member)
        }
    };
    let refusal = if asked.is_some() { UNSIGNED } else { "this login's device list doesn't name this device" };
    match listed {
        Some((owner, directory))
            if owner == subject && asked.is_none_or(|(parts, body)| signed(&directory, genesis, &id, parts, body)) =>
        {
            match role(&directory) {
                Some(role) => {
                    let judged = judged(state, genesis, &directory.account, &id, role);
                    Ok(Caller { account: directory.account.clone(), id, role, directory, judged })
                }
                None => Err(forbidden(refusal)),
            }
        }
        _ => Err(forbidden(refusal)),
    }
}

/// Other devices, services and browser grants have no access to these rows.
/// `body` is the request's body as received (empty for a GET).
pub(crate) async fn rows_caller(
    state: &AppState,
    who: Credential,
    parts: &Parts,
    body: &[u8],
    id: Option<&str>,
    genesis: Option<&str>,
) -> Result<RowsCaller, ErrResp> {
    let caller = caller(state, who, parts, Some(body), id, genesis).await?;
    let reach = match caller.role {
        Role::Host => caller.directory.host_reach(&caller.id),
        Role::Manager => Reach::Manager,
        Role::Member => return Err(forbidden("only a host or a manager's app reads and writes these rows")),
    };
    Ok(RowsCaller { account: caller.account, id: caller.id, reach, directory: caller.directory, judged: caller.judged })
}

/// What an app's device sends with a call, for the tests of the routes it calls.
#[cfg(test)]
pub(crate) mod signing {
    use super::*;
    use atem_client::encoding::{b64u, hex_decode_array};
    use atem_client::{KeyId, KeyProvider, SoftwareKeys};
    use axum::body::Body;
    use axum::http::{request::Builder, Method, Request};
    use p256::ecdsa::{signature::Signer, Signature, SigningKey};

    /// A test device's P-256 secret. `phone` is the manager of the signed fixture
    /// lists (`push_ingress::tests::Fixture`), which fix its key.
    pub(crate) fn secret(device: &str) -> [u8; 32] {
        if device == "phone" {
            return [1; 32];
        }
        hex_decode_array(&sha256_hex(device.as_bytes())).unwrap()
    }

    /// The `auth_key` a test list holds for `device`.
    pub(crate) fn key(device: &str) -> PublicKey {
        let (mut keys, id) = (SoftwareKeys::new(), KeyId::new(device));
        keys.insert_p256(id.clone(), &secret(device)).unwrap();
        keys.public_key(&id).unwrap()
    }

    pub(crate) fn now() -> u64 {
        chrono::Utc::now().timestamp_millis() as u64
    }

    /// The two headers of `device`'s signature, made with `secret` at `time`.
    pub(crate) fn headers(
        secret: &[u8; 32],
        device: &str,
        genesis: &str,
        method: &str,
        path: &str,
        body: &[u8],
        time: u64,
    ) -> [(&'static str, String); 2] {
        let message = jcs(&serde_json::json!({
            "body_sha256": sha256_hex(body),
            "device_id": device,
            "genesis_hash": genesis,
            "method": method,
            "path": path,
            "time": time,
        }))
        .unwrap();
        let signature: Signature =
            SigningKey::from_slice(secret).unwrap().sign(&enc(&[ROWS_REQUEST.as_bytes(), message.as_bytes()]));
        let low = signature.normalize_s().unwrap_or(signature);
        [("astation-device-time", time.to_string()), ("astation-device-signature", b64u(&low.to_bytes()))]
    }

    /// `request` with `body`. One with an account login is signed now by the device
    /// its `?id=` names, as an honest app's is.
    pub(crate) fn request(mut request: Builder, body: impl Into<Vec<u8>>) -> Request<Body> {
        let body = body.into();
        let login = request
            .headers_ref()
            .and_then(|headers| headers.get("authorization"))
            .is_some_and(|value| value.as_bytes().starts_with(b"Bearer "));
        if let (Some(uri), true) = (request.uri_ref().cloned(), login) {
            let field = |name: &str| {
                let pairs = uri.query().unwrap_or("").split('&');
                pairs.filter_map(|pair| pair.strip_prefix(name)?.strip_prefix('=')).next().unwrap_or("").to_owned()
            };
            let (id, genesis) = (field("id"), field("genesis"));
            let method = request.method_ref().cloned().unwrap_or_default();
            // The body of a GET or a DELETE isn't read, so it is signed as empty.
            let signed: &[u8] = if [Method::GET, Method::DELETE].contains(&method) { b"" } else { &body };
            let path = uri.path_and_query().unwrap().as_str();
            for (name, value) in headers(&secret(&id), &id, &genesis, method.as_str(), path, signed, now()) {
                request = request.header(name, value);
            }
        }
        request.body(Body::from(body)).unwrap()
    }
}

#[cfg(test)]
mod postgres_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::remote_api::push_ingress::tests::Fixture;
    use atem_client::membership::{Action, Entry, HostNow, Project};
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
        // Each native member in effect has its own `auth_key`; mgr-old and svc-1 have none here.
        let keys = ["mgr-1", "mgr-ed", "viewer-1"]
            .iter()
            .map(|id| (id.to_string(), log.member(id).unwrap().member.auth_key.clone()))
            .collect();
        assert_eq!(
            Directory::of(&log),
            Directory {
                account: "acct-1".into(),
                hosts: set(&["dev-1"]),
                managers: set(&["mgr-1", "mgr-ed"]),
                members: set(&["viewer-1"]),
                keys,
                projects: BTreeMap::new(),
            }
        );
    }

    pub(super) const P1: &str = "11111111-1111-4111-8111-111111111111";
    const P2: &str = "22222222-2222-4222-8222-222222222222";

    /// A `project_set` of the project `id`, addressed `address`, holding `hosts`.
    pub(super) fn project_set(id: &str, address: &str, hosts: &[&str]) -> Action {
        Action::ProjectSet {
            project: Project {
                id: id.into(),
                name: address.into(),
                address: address.into(),
                hosts: hosts.iter().map(|host| host.to_string()).collect(),
                messaging: true,
                repos_hash: None,
            },
        }
    }

    /// A directory's projects are the list's live ones, each with its hosts: a
    /// removed project isn't one, and a removed host is in none. The fixture's
    /// list has the manager `phone` and the host `host-a`.
    #[test]
    fn a_directory_holds_the_lists_live_projects_and_their_hosts() {
        let mut f = Fixture::new(1_700_000_000_000);
        let hosts = |ids: &[&str]| ids.iter().map(|id| id.to_string()).collect::<BTreeSet<_>>();
        assert!(Directory::of(&f.log).projects.is_empty());
        f.append("manager", "phone", project_set(P1, "alpha", &["host-a"]));
        f.append("manager", "phone", project_set(P2, "beta", &[]));
        let directory = Directory::of(&f.log);
        assert_eq!(directory.projects, [(P1.to_string(), hosts(&["host-a"])), (P2.to_string(), hosts(&[]))].into());

        // A host is sent its projects' rows, and a new row's project must be live.
        let reach = directory.host_reach("host-a");
        assert_eq!(reach, Reach::of_host("host-a", &[P1]));
        assert!(reach.sent(&Scope::project(P1)) && !reach.sent(&Scope::project(P2)));
        assert!(Reach::Manager.sent(&Scope::project(P2)));
        assert!(directory.live(&Scope::project(P2)));
        assert!(!directory.live(&Scope::project("33333333-3333-4333-8333-333333333333")));

        f.append("manager", "phone", Action::ProjectRemove { project_id: P2.into() });
        f.append("manager", "phone", Action::RemoveHost { host_id: "host-a".into() });
        let directory = Directory::of(&f.log);
        assert_eq!(directory.projects, [(P1.to_string(), hosts(&[]))].into());
        assert!(!directory.live(&Scope::project(P2)));
    }

    /// The apps' vector: native-remote, the Mac and Android assert the same bytes.
    #[test]
    fn the_signed_message_is_the_apps_vector() {
        let fixture = include_str!("scopes/fixtures/rows-request-v1.json");
        assert_eq!(
            fixture,
            include_str!("../../native-remote/Tests/AstationRemoteTests/Fixtures/rows-request-v1.json"),
            "the two copies are one file"
        );
        let f: serde_json::Value = serde_json::from_str(fixture).unwrap();
        let text = |name: &str| f[name].as_str().unwrap();
        let message = signed_message(
            text("device_id"),
            text("genesis_hash"),
            text("method"),
            text("path"),
            text("body").as_bytes(),
            f["time"].as_u64().unwrap(),
        )
        .unwrap();
        assert_eq!(atem_client::encoding::hex(&message), text("message"));
    }

    /// Storing a `project_remove` or a `remove_host` erases the rows in that
    /// project's or host's scope, history included, and nothing else.
    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_storing_a_removal_erases_that_projects_or_hosts_rows() {
        use crate::knowledge_store::{KnowledgeStore, MemoryRow, PgKnowledgeStore, SkillRow};
        use crate::remote_api::recovery::RecoveryStore;
        use crate::vault_store::{PgVaultStore, VaultStore};

        let database = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
        let pool = database.pool.clone();
        let mut f = Fixture::new(1_700_000_000_000);
        let genesis = f.log.genesis_hash().to_hex();
        f.append("manager", "phone", project_set(P1, "alpha", &["host-a"]));
        f.append("manager", "phone", project_set(P2, "beta", &["host-a"]));
        sqlx::query("INSERT INTO remote_recovery_roots (genesis_hash, account_subject, state) VALUES ($1, 'alice', $2)")
            .bind(&genesis)
            .bind(serde_json::json!({"account": "account-test", "membership": f.log.to_stored(), "blobs": {}}))
            .execute(&pool)
            .await
            .unwrap();

        let knowledge = PgKnowledgeStore::new(pool.clone());
        let vault = PgVaultStore::new(pool.clone());
        let memory = |id: &str, scope: &Scope| MemoryRow {
            id: id.into(),
            scope: scope.clone(),
            content: format!("fact {id}"),
            content_hash: format!("h:{id}"),
            confidence: "medium".into(),
            source_agent: "claude".into(),
            source_machine: "host-a".into(),
            created_at: 1_700_000_000,
            deleted: false,
            deleted_at: None,
            valid_at: None,
            invalid_at: None,
            superseded_by: None,
            seq: 0,
        };
        let skill = |version: i64, scope: &Scope| SkillRow {
            scope: scope.clone(),
            name: "notes".into(),
            version,
            files: serde_json::json!({"SKILL.md": "aGk="}),
            content_hash: format!("h:{version}"),
            source_agent: "claude".into(),
            source_machine: "host-a".into(),
            created_at: 1_700_000_000,
            deleted: false,
            purged: false,
            seq: 0,
        };
        // The removed project's and host's scopes, another project's and host's, global and repo,
        // and the same ids in another account.
        let scopes = [
            Scope::project(P1),
            Scope::project(P2),
            Scope::host("host-a"),
            Scope::host("host-z"),
            Scope::global(),
            Scope::repo("repo-a"),
        ];
        for account in ["account-test", "account-other"] {
            for (n, scope) in scopes.iter().enumerate() {
                let id = format!("{account}-{n}");
                knowledge.add_memory(account, memory(&id, scope)).await.unwrap();
                knowledge.add_memory(account, memory(&format!("{id}-old"), scope)).await.unwrap();
                knowledge.invalidate_memory(account, &Reach::Manager, &format!("{id}-old"), 1_700_000_100, Some(&id)).await.unwrap();
                knowledge.push_skill(account, skill(1, scope), 0).await.unwrap();
                knowledge.push_skill(account, skill(2, scope), 1).await.unwrap();
                let vault_id = vault.create_vault(account, "host-a", scope, "summary").await.unwrap();
                vault.append(account, &vault_id, "host-a", "v1").await.unwrap();
                vault.override_entry(account, &vault_id, 1, "host-a", "v2").await.unwrap();
            }
        }
        let counts = || {
            let pool = pool.clone();
            async move {
                let mut counts = Vec::new();
                for sql in [
                    "SELECT count(*) FROM memories WHERE account_id = $1 AND scope = $2 AND host = $3 AND project = $4",
                    "SELECT count(*) FROM skill_versions WHERE account_id = $1 AND scope = $2 AND host = $3 AND project = $4",
                    "SELECT count(*) FROM vaults WHERE work_session_id = $1 AND scope = $2 AND host = $3 AND project = $4",
                    "SELECT count(*) FROM vault_entries JOIN vaults USING (vault_id) \
                     WHERE work_session_id = $1 AND scope = $2 AND host = $3 AND project = $4",
                ] {
                    for (account, scope, host, project) in [
                        ("account-test", "project", "", P1),
                        ("account-test", "host", "host-a", ""),
                        ("account-test", "project", "", P2),
                        ("account-test", "host", "host-z", ""),
                        ("account-test", "global", "", ""),
                        ("account-test", "repo", "", ""),
                        ("account-other", "project", "", P1),
                        ("account-other", "host", "host-a", ""),
                    ] {
                        let n: i64 =
                            sqlx::query_scalar(sql).bind(account).bind(scope).bind(host).bind(project).fetch_one(&pool).await.unwrap();
                        counts.push(n);
                    }
                }
                counts
            }
        };
        // Per table, each scope's rows: the removed project's, the removed host's, then the six that stay.
        let rows = |project: i64, host: i64| {
            [2, 2, 1, 2].iter().flat_map(|n| [project * n, host * n, *n, *n, *n, *n, *n, *n]).collect::<Vec<i64>>()
        };
        assert_eq!(counts().await, rows(1, 1));

        let recovery = RecoveryStore::postgres(pool.clone());
        for (action, kept) in [
            (Action::ProjectRemove { project_id: P1.into() }, rows(0, 1)),
            // The host leaves the other project, which stays live with its rows.
            (Action::RemoveHost { host_id: "host-a".into() }, rows(0, 0)),
        ] {
            let head = f.log.head();
            let entry = f.append("manager", "phone", action);
            assert_eq!(recovery.append_test_entry(&genesis, "alice", entry, head).await, StatusCode::OK);
            assert_eq!(counts().await, kept);
        }
        database.cleanup().await;
    }
}
