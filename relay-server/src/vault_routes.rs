use axum::{
    body::{Body, Bytes},
    extract::{FromRequest, Path, Query, State},
    http::{request::Parts, Request, StatusCode},
    Json,
};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::json;

use crate::encryption::{valid_envelope, valid_hash, EncryptionState};
use crate::scopes::{authenticate, rows_caller, Reach, RowsCaller, Scope, NOT_CURRENT};
use crate::vault_store::{VaultError, VaultMeta, VaultRewriteEntry};
use crate::AppState;

pub(crate) type ErrResp = (StatusCode, Json<serde_json::Value>);

pub(crate) fn err(status: StatusCode, msg: &str) -> ErrResp {
    (status, Json(json!({ "error": msg })))
}

fn vault_error(error: VaultError) -> ErrResp {
    match error {
        VaultError::NotFound => err(StatusCode::NOT_FOUND, "vault not found"),
        VaultError::EncryptionConflict => err(
            StatusCode::CONFLICT,
            "vault content does not match the account encryption mode",
        ),
        VaultError::RepoChanged => err(StatusCode::CONFLICT, &error.to_string()),
        VaultError::NotCurrent => err(StatusCode::FORBIDDEN, NOT_CURRENT),
        VaultError::OutOfScope => err(StatusCode::FORBIDDEN, "out of scope"),
        VaultError::Db(message) => {
            tracing::error!("vault store error: {}", message);
            err(StatusCode::INTERNAL_SERVER_ERROR, "temporarily unavailable")
        }
    }
}

#[derive(Debug, Deserialize)]
pub struct VaultQuery {
    /// A host's `atem_id`, or a manager app's device id.
    pub id: Option<String>,
    /// A manager app's device list.
    pub genesis: Option<String>,
    /// Incremental read cursor (read endpoint only).
    pub since: Option<i64>,
    /// Whether to return full history (read endpoint only).
    pub history: Option<bool>,
}

/// The vault, for a caller that is sent it. Another account's vault is 403;
/// one the caller isn't sent is answered as one that doesn't exist.
async fn load_meta(state: &AppState, caller: &RowsCaller, vault_id: &str, refusal: &str) -> Result<VaultMeta, ErrResp> {
    let meta = state
        .vault
        .get_meta(vault_id)
        .await
        .map_err(vault_error)?
        .ok_or_else(|| err(StatusCode::NOT_FOUND, "vault not found"))?;
    if caller.account != meta.work_session_id {
        return Err(err(StatusCode::FORBIDDEN, refusal));
    }
    if !caller.sent(&meta.scope) {
        return Err(err(StatusCode::NOT_FOUND, "vault not found"));
    }
    Ok(meta)
}

async fn encryption_state(state: &AppState, account: &str) -> Result<EncryptionState, ErrResp> {
    state.accounts.encryption_state(account).await.map_err(|error| {
        tracing::error!("account encryption state error: {}", error);
        err(StatusCode::SERVICE_UNAVAILABLE, "temporarily unavailable")
    })
}

fn allowed_content(value: &str, encryption: &EncryptionState) -> bool {
    if value.is_empty() {
        return true;
    }
    let valid = encryption
        .kid
        .as_deref()
        .is_some_and(|kid| valid_envelope(value, kid));
    match encryption.mode.as_str() {
        "off" => !value.starts_with("e1."),
        "enabling" | "on" => valid,
        _ => false,
    }
}

/// A `repo` scope's keyed hash, as the knowledge routes hold a hashed field to the mode.
fn allowed_repo(value: &str, encryption: &EncryptionState, migration: bool) -> bool {
    if value.is_empty() {
        return true;
    }
    let valid = encryption.kid.as_deref().is_some_and(|kid| valid_hash(value, kid));
    match (encryption.mode.as_str(), migration) {
        ("enabling", _) | ("on", false) => valid,
        ("off", false) => !value.starts_with("h1."),
        _ => false,
    }
}

fn migration_content(value: &str, encryption: &EncryptionState) -> bool {
    match encryption.mode.as_str() {
        "enabling" => encryption
            .kid
            .as_deref()
            .is_some_and(|kid| value.is_empty() || valid_envelope(value, kid)),
        _ => false,
    }
}

/// A JSON body, answered as axum's `Json` extractor answers one. The handlers
/// take the bytes instead, because the caller is judged over them first.
async fn json_body<T: DeserializeOwned>(parts: Parts, bytes: Bytes) -> Result<T, ErrResp> {
    match Json::<T>::from_request(Request::from_parts(parts, Body::from(bytes)), &()).await {
        Ok(Json(body)) => Ok(body),
        Err(rejection) => Err(err(rejection.status(), &rejection.body_text())),
    }
}

// ─────────────────────────── Handlers ───────────────────────────

/// A request's four scope fields. A set that doesn't fit a scope is 400.
#[derive(Debug, Deserialize)]
pub struct ScopeFields {
    #[serde(default)]
    pub scope: String,
    #[serde(default)]
    pub host: String,
    #[serde(default)]
    pub project: String,
    #[serde(default)]
    pub repo: String,
}

impl ScopeFields {
    /// The scope a caller may give a vault: 400 when malformed, 403 `out of
    /// scope` when the caller isn't sent it or its host or project isn't live.
    fn writable(self, caller: &RowsCaller, encryption: &EncryptionState) -> Result<Scope, ErrResp> {
        let scope = Scope { scope: self.scope, host: self.host, project: self.project, repo: self.repo };
        if !scope.well_formed() {
            return Err(err(StatusCode::BAD_REQUEST, "invalid vault scope"));
        }
        if !caller.may_write(&scope) {
            return Err(err(StatusCode::FORBIDDEN, "out of scope"));
        }
        if !allowed_repo(&scope.repo, encryption, false) {
            return Err(err(StatusCode::CONFLICT, "vault repo does not match the account encryption mode"));
        }
        Ok(scope)
    }
}

#[derive(Debug, Deserialize)]
pub struct CreateVaultRequest {
    #[serde(default)]
    pub summary: String,
    #[serde(flatten)]
    pub scope: ScopeFields,
}

/// POST /api/vault  {summary, scope, host, project, repo} -> {vault_id}
pub async fn create_vault_handler(
    State(state): State<AppState>,
    parts: Parts,
    Query(query): Query<VaultQuery>,
    bytes: Bytes,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let who = authenticate(&state, &parts).await?;
    let caller = rows_caller(&state, who, &parts, &bytes, query.id.as_deref(), query.genesis.as_deref()).await?;
    let body: CreateVaultRequest = json_body(parts, bytes).await?;
    let encryption = encryption_state(&state, &caller.account).await?;
    let scope = body.scope.writable(&caller, &encryption)?;
    if !allowed_content(&body.summary, &encryption) {
        return Err(err(
            StatusCode::CONFLICT,
            "vault summary does not match the account encryption mode",
        ));
    }
    let vault_id = caller
        .vault(&state)
        .create_vault(&caller.account, &caller.id, &scope, &body.summary)
        .await
        .map_err(vault_error)?;
    Ok(Json(json!({ "vault_id": vault_id })))
}

/// POST /api/vault/:id/scope  {scope, host, project, repo} -> {}
/// The caller must be sent both the old scope and the new one.
pub async fn set_scope_handler(
    State(state): State<AppState>,
    parts: Parts,
    Path(vault_id): Path<String>,
    Query(query): Query<VaultQuery>,
    bytes: Bytes,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let who = authenticate(&state, &parts).await?;
    let caller = rows_caller(&state, who, &parts, &bytes, query.id.as_deref(), query.genesis.as_deref()).await?;
    let body: ScopeFields = json_body(parts, bytes).await?;
    load_meta(&state, &caller, &vault_id, "not authorized to write this vault").await?;
    let encryption = encryption_state(&state, &caller.account).await?;
    let scope = body.writable(&caller, &encryption)?;
    caller.vault(&state).set_scope(&caller.account, &vault_id, &scope).await.map_err(vault_error)?;
    Ok(Json(json!({})))
}

/// DELETE /api/vault/:id -> {}. Only a manager's app deletes a vault.
pub async fn delete_vault_handler(
    State(state): State<AppState>,
    parts: Parts,
    Path(vault_id): Path<String>,
    Query(query): Query<VaultQuery>,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let who = authenticate(&state, &parts).await?;
    let caller = rows_caller(&state, who, &parts, b"", query.id.as_deref(), query.genesis.as_deref()).await?;
    if !matches!(caller.reach, Reach::Manager) {
        return Err(err(StatusCode::FORBIDDEN, "only a manager's app deletes a vault"));
    }
    load_meta(&state, &caller, &vault_id, "not authorized for this vault").await?;
    caller.vault(&state).delete_vault(&caller.account, &vault_id).await.map_err(vault_error)?;
    Ok(Json(json!({})))
}

/// GET /api/vault -> [{vault_id, summary, scope, host, project, repo, entries, last_writer, last_written_at}]
pub async fn list_vaults_handler(
    State(state): State<AppState>,
    parts: Parts,
    Query(query): Query<VaultQuery>,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let who = authenticate(&state, &parts).await?;
    let caller = rows_caller(&state, who, &parts, b"", query.id.as_deref(), query.genesis.as_deref()).await?;
    let items = state
        .vault
        .list_readable(&caller.account, &caller.reach)
        .await
        .map_err(vault_error)?;
    Ok(Json(serde_json::to_value(items).unwrap()))
}

/// GET /api/vault/:id [?since&history] -> [VaultEntry]
pub async fn read_vault_handler(
    State(state): State<AppState>,
    parts: Parts,
    Path(vault_id): Path<String>,
    Query(query): Query<VaultQuery>,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let who = authenticate(&state, &parts).await?;
    let caller = rows_caller(&state, who, &parts, b"", query.id.as_deref(), query.genesis.as_deref()).await?;
    load_meta(&state, &caller, &vault_id, "not authorized to read this vault").await?;
    let entries = state
        .vault
        .read(&vault_id, query.since, query.history.unwrap_or(false))
        .await
        .map_err(vault_error)?;
    Ok(Json(serde_json::to_value(entries).unwrap()))
}

#[derive(Debug, Deserialize)]
pub struct WriteVaultRequest {
    pub text: String,
    #[serde(default)]
    pub entry_id: Option<i32>,
}

/// POST /api/vault/:id  {text, entry_id?} -> {entry_no, version, seq}
pub async fn write_vault_handler(
    State(state): State<AppState>,
    parts: Parts,
    Path(vault_id): Path<String>,
    Query(query): Query<VaultQuery>,
    bytes: Bytes,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let who = authenticate(&state, &parts).await?;
    let caller = rows_caller(&state, who, &parts, &bytes, query.id.as_deref(), query.genesis.as_deref()).await?;
    let body: WriteVaultRequest = json_body(parts, bytes).await?;
    load_meta(&state, &caller, &vault_id, "not authorized to write this vault").await?;
    let encryption = encryption_state(&state, &caller.account).await?;
    if !allowed_content(&body.text, &encryption) {
        return Err(err(
            StatusCode::CONFLICT,
            "vault entry does not match the account encryption mode",
        ));
    }

    let store = caller.vault(&state);
    let result = if let Some(entry_no) = body.entry_id {
        store.override_entry(&caller.account, &vault_id, entry_no, &caller.id, &body.text).await
    } else {
        store.append(&caller.account, &vault_id, &caller.id, &body.text).await
    }
    .map_err(vault_error)?;

    Ok(Json(json!({
        "entry_no": result.entry_no,
        "version": result.version,
        "seq": result.seq,
    })))
}

#[derive(Debug, Deserialize)]
pub struct SetSummaryRequest {
    pub text: String,
}

/// POST /api/vault/:id/summary  {text} -> {}
pub async fn set_summary_handler(
    State(state): State<AppState>,
    parts: Parts,
    Path(vault_id): Path<String>,
    Query(query): Query<VaultQuery>,
    bytes: Bytes,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let who = authenticate(&state, &parts).await?;
    let caller = rows_caller(&state, who, &parts, &bytes, query.id.as_deref(), query.genesis.as_deref()).await?;
    let body: SetSummaryRequest = json_body(parts, bytes).await?;
    load_meta(&state, &caller, &vault_id, "not authorized for this vault").await?;
    let encryption = encryption_state(&state, &caller.account).await?;
    if !allowed_content(&body.text, &encryption) {
        return Err(err(
            StatusCode::CONFLICT,
            "vault summary does not match the account encryption mode",
        ));
    }
    caller
        .vault(&state)
        .set_summary(&caller.account, &vault_id, &body.text)
        .await
        .map_err(vault_error)?;
    Ok(Json(json!({})))
}

/// Byte limit on a `/api/vault/:id/encryption` body (also the route's `DefaultBodyLimit` and nginx's
/// `client_max_body_size`). A vault's history has no size cap, so a larger rewrite goes in several calls.
pub(crate) const VAULT_REWRITE_BODY_LIMIT: usize = 16 * 1024 * 1024;

#[derive(Debug, Deserialize)]
pub struct RewriteVaultRequest {
    /// Absent keeps the summary, so only one call of a split rewrite need carry it.
    #[serde(default)]
    pub summary: Option<String>,
    /// The new keyed hash of a vault whose scope is `repo`; absent keeps the stored one.
    #[serde(default)]
    pub repo: Option<String>,
    #[serde(default)]
    pub entries: Vec<VaultRewriteEntry>,
}

/// POST /api/vault/:id/encryption re-seals exactly the listed history rows, and the summary when given, in one
/// transaction; unlisted rows keep their content. An unknown row is 404, a vault whose repo changed since it was
/// read 409, and nothing changes.
pub async fn rewrite_encryption_handler(
    State(state): State<AppState>,
    parts: Parts,
    Path(vault_id): Path<String>,
    Query(query): Query<VaultQuery>,
    body: Body,
) -> Result<Json<serde_json::Value>, ErrResp> {
    // Read only once the session or login passes, as the knowledge batches do.
    let who = authenticate(&state, &parts).await?;
    let bytes = axum::body::to_bytes(body, VAULT_REWRITE_BODY_LIMIT).await.map_err(|e| {
        if crate::knowledge_routes::is_length_limit(&e) {
            err(StatusCode::PAYLOAD_TOO_LARGE, "request body too large")
        } else {
            err(StatusCode::BAD_REQUEST, "could not read request body")
        }
    })?;
    let caller = rows_caller(&state, who, &parts, &bytes, query.id.as_deref(), query.genesis.as_deref()).await?;
    let body: RewriteVaultRequest = serde_json::from_slice(&bytes)
        .map_err(|_| err(StatusCode::BAD_REQUEST, "invalid vault rewrite"))?;
    let meta = load_meta(&state, &caller, &vault_id, "not authorized to rewrite this vault").await?;
    let encryption = encryption_state(&state, &caller.account).await?;
    // A new hash goes only to a vault whose scope is `repo`, and is never empty.
    if body.repo.as_deref().is_some_and(|repo| {
        repo.is_empty() || repo.contains('\0') || meta.scope.scope != "repo" || !allowed_repo(repo, &encryption, true)
    }) || body.summary.as_deref().is_some_and(|summary| !migration_content(summary, &encryption))
        || body
            .entries
            .iter()
            .any(|entry| !migration_content(&entry.content, &encryption))
    {
        return Err(err(StatusCode::CONFLICT, "invalid encryption migration"));
    }
    caller
        .vault(&state)
        .rewrite_encrypted_fields(
            &caller.account,
            &vault_id,
            body.summary.as_deref(),
            body.repo.as_deref(),
            &body.entries,
        )
        .await
        .map_err(vault_error)?;
    Ok(Json(json!({})))
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::identity_store::IdentityError;
    use crate::relay::RelayHub;
    use crate::rtc_session::RtcSessionStore;
    use crate::vault_store::InMemoryVaultStore;
    use axum::body::Body;
    use axum::http::Request;
    use axum::routing::{get, post};
    use axum::Router;
    use std::sync::Arc;
    use tower::ServiceExt;

    pub(crate) const HOST: &str = "host-1";

    /// The id of the test list of `astation_id`'s account.
    pub(crate) fn genesis(astation_id: &str) -> String {
        astation_id.bytes().map(|b| format!("{b:02x}")).chain(std::iter::repeat("00".to_string())).take(32).collect()
    }

    /// A new session id bound to `host-1`, a current host of `astation_id`'s list
    /// (what a verified Astation's relayBind does once the host is paired).
    pub(crate) async fn bind_session(state: &AppState, astation_id: &str) -> String {
        bind_host(state, astation_id, HOST).await
    }

    /// The same for any host. The list is of `astation_id`'s data account, owned by
    /// the login `astation_id`, with the device `astation_id` its manager.
    pub(crate) async fn bind_host(state: &AppState, astation_id: &str, host: &str) -> String {
        let genesis = genesis(astation_id);
        let mut list = state.recovery.directory(&genesis).await.unwrap().map(|(_, list)| list).unwrap_or_default();
        list.account = state.accounts.resolve_data_account(astation_id).await.unwrap();
        list.hosts.insert(host.to_string());
        list.managers.insert(astation_id.to_string());
        list.keys.insert(astation_id.to_string(), crate::scopes::signing::key(astation_id));
        state.recovery.set_directory(&genesis, astation_id, list);
        let session_id = uuid::Uuid::new_v4().to_string();
        let host = crate::identity_store::SessionHost { host: host.into(), genesis };
        state.identity.bind(&session_id, astation_id, &host, chrono::Utc::now().timestamp()).await.unwrap();
        session_id
    }

    /// Makes `project` a live project of `astation_id`'s list, holding `hosts`.
    pub(crate) async fn set_project(state: &AppState, astation_id: &str, project: &str, hosts: &[&str]) {
        let genesis = genesis(astation_id);
        let (owner, mut list) = state.recovery.directory(&genesis).await.unwrap().unwrap();
        list.projects.insert(project.into(), hosts.iter().map(|host| host.to_string()).collect());
        state.recovery.set_directory(&genesis, &owner, list);
    }

    /// The query of a manager's app: device `astation_id` of its own list.
    pub(crate) fn manager(astation_id: &str) -> String {
        format!("id={astation_id}&genesis={}", genesis(astation_id))
    }

    /// An account store whose login is the bearer token itself.
    pub(crate) fn accounts(state: &AppState) -> Arc<dyn crate::account_store::AccountStore> {
        Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
            state.knowledge.clone(),
            state.vault.clone(),
            Arc::new(crate::remote_api::recovery::tests::TestAccountVerifier),
        ))
    }

    /// Build an AppState with an in-memory vault and a session bound to
    /// `astation_id`. Returns (state, session_id).
    async fn test_state(astation_id: &str) -> (AppState, String) {
        let mut state = unbound_state();
        state.accounts = accounts(&state);
        let session_id = bind_session(&state, astation_id).await;
        (state, session_id)
    }

    fn app(state: AppState) -> Router {
        Router::new()
            .route("/api/vault", post(create_vault_handler).get(list_vaults_handler))
            .route("/api/vault/:id", get(read_vault_handler).post(write_vault_handler).delete(delete_vault_handler))
            .route("/api/vault/:id/summary", post(set_summary_handler))
            .route("/api/vault/:id/scope", post(set_scope_handler))
            .route("/api/vault/:id/encryption", post(rewrite_encryption_handler))
            .with_state(state)
    }

    async fn body_json(resp: axum::response::Response) -> serde_json::Value {
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null)
    }

    fn req(method: &str, uri: &str, session: &str, body: &str) -> Request<Body> {
        authed(method, uri, &format!("session {session}"), body)
    }

    /// An app's request is signed by the device its `?id=` names.
    fn authed(method: &str, uri: &str, authorization: &str, body: &str) -> Request<Body> {
        let request = Request::builder()
            .method(method)
            .uri(uri)
            .header("authorization", authorization)
            .header("content-type", "application/json");
        crate::scopes::signing::request(request, body)
    }

    #[tokio::test]
    async fn create_then_read_roundtrip() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);

        let resp = app.clone()
            .oneshot(req("POST", "/api/vault?id=host-1", &sess, r#"{"summary":"auth refactor","scope":"global"}"#))
            .await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let vault_id = body_json(resp).await["vault_id"].as_str().unwrap().to_string();

        // Write an entry.
        let resp = app.clone()
            .oneshot(req("POST", &format!("/api/vault/{}?id=host-1", vault_id), &sess, r#"{"text":"decided: JWT in cookie"}"#))
            .await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let w = body_json(resp).await;
        assert_eq!(w["entry_no"], 1);
        assert_eq!(w["version"], 1);

        // Read current view.
        let resp = app.clone()
            .oneshot(req("GET", &format!("/api/vault/{}?id=host-1", vault_id), &sess, ""))
            .await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let entries = body_json(resp).await;
        assert_eq!(entries.as_array().unwrap().len(), 1);
        assert_eq!(entries[0]["content"], "decided: JWT in cookie");
    }

    #[tokio::test]
    async fn append_then_override_history() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);
        let vault_id = {
            let resp = app.clone()
                .oneshot(req("POST", "/api/vault?id=host-1", &sess, r#"{"scope":"global"}"#)).await.unwrap();
            body_json(resp).await["vault_id"].as_str().unwrap().to_string()
        };

        app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=host-1", vault_id), &sess, r#"{"text":"v1"}"#)).await.unwrap();
        app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=host-1", vault_id), &sess, r#"{"text":"v2","entry_id":1}"#)).await.unwrap();

        // Current view: only v2.
        let current = body_json(app.clone().oneshot(req("GET", &format!("/api/vault/{}?id=host-1", vault_id), &sess, "")).await.unwrap()).await;
        assert_eq!(current.as_array().unwrap().len(), 1);
        assert_eq!(current[0]["version"], 2);

        // History: v1 + v2.
        let history = body_json(app.clone().oneshot(req("GET", &format!("/api/vault/{}?id=host-1&history=true", vault_id), &sess, "")).await.unwrap()).await;
        assert_eq!(history.as_array().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn since_filters() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);
        let vault_id = body_json(app.clone().oneshot(req("POST", "/api/vault?id=host-1", &sess, r#"{"scope":"global"}"#)).await.unwrap()).await["vault_id"].as_str().unwrap().to_string();
        let w1 = body_json(app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=host-1", vault_id), &sess, r#"{"text":"first"}"#)).await.unwrap()).await;
        app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=host-1", vault_id), &sess, r#"{"text":"second"}"#)).await.unwrap();
        let seq1 = w1["seq"].as_i64().unwrap();

        let after = body_json(app.clone().oneshot(req("GET", &format!("/api/vault/{}?id=host-1&history=true&since={}", vault_id, seq1), &sess, "")).await.unwrap()).await;
        assert_eq!(after.as_array().unwrap().len(), 1);
        assert_eq!(after[0]["content"], "second");
    }

    #[tokio::test]
    async fn another_accounts_host_cannot_read_or_write() {
        let (state, sess1) = test_state("ws-1").await;
        // A second account's host, with the same atem_id.
        let sess2 = bind_session(&state, "ws-2").await;

        let app = app(state);
        let vault_id = body_json(app.clone().oneshot(req("POST", "/api/vault?id=host-1", &sess1, r#"{"scope":"global"}"#)).await.unwrap()).await["vault_id"].as_str().unwrap().to_string();
        app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=host-1", vault_id), &sess1, r#"{"text":"x"}"#)).await.unwrap();

        // Read FORBIDDEN.
        let read = app.clone().oneshot(req("GET", &format!("/api/vault/{}?id=host-1", vault_id), &sess2, "")).await.unwrap();
        assert_eq!(read.status(), StatusCode::FORBIDDEN);

        // ...and it isn't listed for them either.
        let list = body_json(app.clone().oneshot(req("GET", "/api/vault?id=host-1", &sess2, "")).await.unwrap()).await;
        assert_eq!(list, serde_json::json!([]));

        // Write FORBIDDEN.
        let write = app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=host-1", vault_id), &sess2, r#"{"text":"y"}"#)).await.unwrap();
        assert_eq!(write.status(), StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn a_database_error_is_never_sent_to_the_caller() {
        let (mut state, sess) = test_state("ws-1").await;
        let pool = sqlx::PgPool::connect_lazy("postgres://127.0.0.1/none").unwrap();
        pool.close().await;
        state.vault = std::sync::Arc::new(crate::vault_store::PgVaultStore::new(pool));
        let app = app(state);
        for (method, path, body) in [
            ("GET", "/api/vault", ""),
            ("GET", "/api/vault/v-1", ""),
            ("POST", "/api/vault", r#"{"scope":"global"}"#),
            ("POST", "/api/vault/v-1", r#"{"text":"x"}"#),
        ] {
            let resp = app.clone().oneshot(req(method, &format!("{path}?id=host-1"), &sess, body)).await.unwrap();
            assert_eq!(resp.status(), StatusCode::INTERNAL_SERVER_ERROR, "{method} {path}");
            assert_eq!(body_json(resp).await, json!({"error": "temporarily unavailable"}), "{method} {path}");
        }
    }

    #[tokio::test]
    async fn missing_session_is_401() {
        let (state, _sess) = test_state("ws-1").await;
        let app = app(state);
        let resp = app.oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/vault?id=host-1")
                .header("content-type", "application/json")
                .body(Body::from("{}"))
                .unwrap(),
        ).await.unwrap();
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn set_summary_ok() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);
        let vault_id = body_json(app.clone().oneshot(req("POST", "/api/vault?id=host-1", &sess, r#"{"summary":"old","scope":"global"}"#)).await.unwrap()).await["vault_id"].as_str().unwrap().to_string();
        let resp = app.clone().oneshot(req("POST", &format!("/api/vault/{}/summary?id=host-1", vault_id), &sess, r#"{"text":"new summary"}"#)).await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);

        let list = body_json(app.clone().oneshot(req("GET", "/api/vault?id=host-1", &sess, "")).await.unwrap()).await;
        assert_eq!(list[0]["summary"], "new summary");
    }

    #[tokio::test]
    async fn read_missing_vault_is_404() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);
        let resp = app.oneshot(req("GET", "/api/vault/v-doesnotexist?id=host-1", &sess, "")).await.unwrap();
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn missing_client_id_is_400() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);
        // No ?id= query param.
        let resp = app.oneshot(req("POST", "/api/vault", &sess, r#"{"summary":"x","scope":"global"}"#)).await.unwrap();
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
    }

    fn unbound_state() -> AppState {
        AppState {
            recovery: crate::remote_api::recovery::RecoveryStore::disabled(),
            relay: RelayHub::new(),
            rtc_sessions: RtcSessionStore::new(),
            vault: Arc::new(InMemoryVaultStore::new()),
            knowledge: Arc::new(crate::knowledge_store::InMemoryKnowledgeStore::new()),
            identity: Arc::new(crate::identity_store::InMemoryIdentityStore::new()),
            accounts: Arc::new(crate::account_store::InMemoryAccountStore::default()),
            ai: None,
        }
    }

    #[tokio::test]
    async fn identity_binding_authorizes_vault_create() {
        let state = unbound_state();
        let session_id = bind_session(&state, "astation-work-session").await;
        let resp = app(state)
            .oneshot(req(
                "POST",
                "/api/vault?id=host-1",
                &session_id,
                r#"{"summary":"verified","scope":"global"}"#,
            ))
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        assert!(body_json(resp).await["vault_id"].as_str().is_some());
    }

    #[tokio::test]
    async fn unbound_session_is_401_again() {
        let state = unbound_state();
        let session_id = bind_session(&state, "ws-1").await;
        assert!(state.identity.unbind(&session_id, "ws-1").await.unwrap());
        let resp = app(state).oneshot(req("GET", "/api/vault?id=host-1", &session_id, "")).await.unwrap();
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    /// An identity store that always fails (database down).
    struct FailingIdentity;

    #[async_trait::async_trait]
    impl crate::identity_store::IdentityStore for FailingIdentity {

        async fn resolve_session(&self, _: &str, _: i64) -> Result<Option<crate::identity_store::BoundSession>, IdentityError> {
            Err(IdentityError::Db("down".into()))
        }
        fn backend_name(&self) -> &'static str {
            "failing"
        }
        async fn get_key(&self, _: &str) -> Result<Option<String>, IdentityError> {
            Err(IdentityError::Db("down".into()))
        }
        async fn register_key_if_absent(
            &self,
            _: &str,
            _: &str,
            _: i64,
        ) -> Result<crate::identity_store::RegisterOutcome, IdentityError> {
            Err(IdentityError::Db("down".into()))
        }
        async fn touch_key(&self, _: &str, _: i64) -> Result<(), IdentityError> {
            Err(IdentityError::Db("down".into()))
        }
        async fn list_keys(&self) -> Result<Vec<(String, String)>, IdentityError> {
            Err(IdentityError::Db("down".into()))
        }
        async fn bind(
            &self,
            _: &str,
            _: &str,
            _: &crate::identity_store::SessionHost,
            _: i64,
        ) -> Result<crate::identity_store::BindOutcome, IdentityError> {
            Err(IdentityError::Db("down".into()))
        }
        async fn unbind(&self, _: &str, _: &str) -> Result<bool, IdentityError> {
            Err(IdentityError::Db("down".into()))
        }
        async fn replace_all(
            &self,
            _: &str,
            _: &std::collections::BTreeMap<String, crate::identity_store::SessionHost>,
            _: i64,
        ) -> Result<crate::identity_store::ReplaceOutcome, IdentityError> {
            Err(IdentityError::Db("down".into()))
        }
        async fn resolve(&self, _: &str, _: i64) -> Result<Option<String>, IdentityError> {
            Err(IdentityError::Db("down".into()))
        }
    }

    #[tokio::test]
    async fn identity_store_error_is_503() {
        let mut state = unbound_state();
        state.identity = Arc::new(FailingIdentity);
        let resp = app(state).oneshot(req("GET", "/api/vault?id=host-1", "some-session", "")).await.unwrap();
        assert_eq!(resp.status(), StatusCode::SERVICE_UNAVAILABLE);
    }

    #[tokio::test]
    async fn list_is_isolated_by_work_session() {
        let (state, sess1) = test_state("ws-1").await;
        // Second session, bound to ws-2.
        let sess2 = bind_session(&state, "ws-2").await;
        let app = app(state);

        // Create one vault in each work session.
        app.clone().oneshot(req("POST", "/api/vault?id=host-1", &sess1, r#"{"summary":"in-ws1","scope":"global"}"#)).await.unwrap();
        app.clone().oneshot(req("POST", "/api/vault?id=host-1", &sess2, r#"{"summary":"in-ws2","scope":"global"}"#)).await.unwrap();

        let list1 = body_json(app.clone().oneshot(req("GET", "/api/vault?id=host-1", &sess1, "")).await.unwrap()).await;
        assert_eq!(list1.as_array().unwrap().len(), 1);
        assert_eq!(list1[0]["summary"], "in-ws1");

        let list2 = body_json(app.clone().oneshot(req("GET", "/api/vault?id=host-1", &sess2, "")).await.unwrap()).await;
        assert_eq!(list2.as_array().unwrap().len(), 1);
        assert_eq!(list2[0]["summary"], "in-ws2");
    }

    #[tokio::test]
    async fn append_returns_incrementing_entry_nos_over_http() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);
        let vault_id = body_json(app.clone().oneshot(req("POST", "/api/vault?id=host-1", &sess, r#"{"scope":"global"}"#)).await.unwrap()).await["vault_id"].as_str().unwrap().to_string();

        let w1 = body_json(app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=host-1", vault_id), &sess, r#"{"text":"one"}"#)).await.unwrap()).await;
        let w2 = body_json(app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=host-1", vault_id), &sess, r#"{"text":"two"}"#)).await.unwrap()).await;
        assert_eq!(w1["entry_no"], 1);
        assert_eq!(w2["entry_no"], 2);
    }

    // ─────────────────────────── scopes ───────────────────────────

    use serde_json::{json, Value};

    const MGR: &str = "Bearer ws-1";

    /// Account ws-1: hosts host-1 and host-2, and its manager's app (device and login `ws-1`).
    struct Scoped {
        app: Router,
        state: AppState,
        h1: String,
        h2: String,
    }

    async fn scoped() -> Scoped {
        let (state, h1) = test_state("ws-1").await;
        let h2 = bind_host(&state, "ws-1", "host-2").await;
        Scoped { app: app(state.clone()), state, h1: format!("session {h1}"), h2: format!("session {h2}") }
    }

    impl Scoped {
        /// `who` is `h1`, `h2` or the manager.
        async fn call(&self, who: &str, method: &str, path: &str, body: Value) -> (StatusCode, Value) {
            let (query, authorization) = match who {
                "h1" => ("id=host-1".to_string(), self.h1.as_str()),
                "h2" => ("id=host-2".to_string(), self.h2.as_str()),
                _ => (manager("ws-1"), MGR),
            };
            let request = authed(method, &format!("{path}?{query}"), authorization, &body.to_string());
            let resp = self.app.clone().oneshot(request).await.unwrap();
            (resp.status(), body_json(resp).await)
        }

        async fn create(&self, who: &str, body: Value) -> String {
            let (status, made) = self.call(who, "POST", "/api/vault", body).await;
            assert_eq!(status, StatusCode::OK, "{made}");
            made["vault_id"].as_str().unwrap().to_string()
        }

        async fn listed(&self, who: &str) -> Vec<String> {
            let (status, list) = self.call(who, "GET", "/api/vault", json!(null)).await;
            assert_eq!(status, StatusCode::OK, "{list}");
            let mut summaries: Vec<String> =
                list.as_array().unwrap().iter().map(|item| item["summary"].as_str().unwrap().to_string()).collect();
            summaries.sort();
            summaries
        }
    }

    #[tokio::test]
    async fn only_a_current_host_or_a_managers_app_calls() {
        let s = scoped().await;
        let global = json!({"scope": "global"}).to_string();
        let post = |query: String, authorization: &str| {
            let request = authed("POST", &format!("/api/vault?{query}"), authorization, &global);
            let app = s.app.clone();
            async move {
                let resp = app.oneshot(request).await.unwrap();
                (resp.status(), body_json(resp).await["error"].as_str().unwrap_or("").to_string())
            }
        };

        // `?id=` is compared with the host the session is bound to.
        assert_eq!(post("id=host-2".into(), &s.h1).await, (StatusCode::FORBIDDEN, "?id= isn't this session's host".into()));

        // A manager's app: its login, its device id and its list. The id is recorded.
        let vault_id = s.create("manager", json!({"scope": "global"})).await;
        s.call("manager", "POST", &format!("/api/vault/{vault_id}"), json!({"text": "from the app"})).await;
        s.call("h1", "POST", &format!("/api/vault/{vault_id}"), json!({"text": "from the host"})).await;
        let (_, entries) = s.call("h2", "GET", &format!("/api/vault/{vault_id}"), json!(null)).await;
        assert_eq!((&entries[0]["writer_id"], &entries[1]["writer_id"]), (&json!("ws-1"), &json!("host-1")));

        // Another login, a device the list doesn't name, a host's id, another list.
        let list = genesis("ws-1");
        let unsigned = "this request isn't signed by a device of this login's device list";
        for (authorization, query) in [
            ("Bearer mallory", manager("ws-1")),
            (MGR, format!("id=phone-9&genesis={list}")),
            (MGR, format!("id=host-1&genesis={list}")),
            (MGR, format!("id=ws-1&genesis={}", genesis("ws-2"))),
        ] {
            let refused = post(query.clone(), authorization).await;
            assert_eq!(refused, (StatusCode::FORBIDDEN, unsigned.into()), "{query}");
        }
        assert_eq!(post("id=ws-1".into(), MGR).await.0, StatusCode::BAD_REQUEST);

        // A device the list names without `manage`, signing as itself.
        let (owner, mut directory) = s.state.recovery.directory(&list).await.unwrap().unwrap();
        directory.members.insert("tablet".into());
        directory.keys.insert("tablet".into(), crate::scopes::signing::key("tablet"));
        s.state.recovery.set_directory(&list, &owner, directory.clone());
        assert_eq!(
            post(format!("id=tablet&genesis={list}"), MGR).await,
            (StatusCode::FORBIDDEN, "only a host or a manager's app reads and writes these rows".into())
        );

        // A host the list no longer holds: 403, and nothing is read or written.
        directory.hosts.remove("host-2");
        s.state.recovery.set_directory(&list, &owner, directory);
        let refusal = "this session's host isn't current in its device list";
        assert_eq!(post("id=host-2".into(), &s.h2).await, (StatusCode::FORBIDDEN, refusal.into()));
        for (method, path) in [("GET", "/api/vault".to_string()), ("GET", format!("/api/vault/{vault_id}"))] {
            let (status, body) = s.call("h2", method, &path, json!(null)).await;
            assert_eq!((status, body["error"].as_str()), (StatusCode::FORBIDDEN, Some(refusal)), "{path}");
        }
        assert_eq!(s.listed("manager").await.len(), 1);
    }

    /// An app's device signs each call (README, "Calls from an app").
    #[tokio::test]
    async fn an_app_call_is_signed_by_the_device_it_names() {
        use crate::scopes::signing::{headers, key, now, secret};
        let s = scoped().await;
        let list = genesis("ws-1");
        // The list also names a second manager and a device without `manage`.
        let (owner, mut directory) = s.state.recovery.directory(&list).await.unwrap().unwrap();
        directory.managers.insert("mac-2".into());
        directory.members.insert("tablet".into());
        for device in ["mac-2", "tablet"] {
            directory.keys.insert(device.into(), key(device));
        }
        s.state.recovery.set_directory(&list, &owner, directory.clone());

        let body = json!({"scope": "global"}).to_string();
        let send = |method: &'static str, uri: &str, sent: Vec<(&'static str, String)>| {
            let mut request =
                Request::builder().method(method).uri(uri).header("authorization", MGR).header("content-type", "application/json");
            for (name, value) in sent {
                request = request.header(name, value);
            }
            let (app, request) = (s.app.clone(), request.body(Body::from(body.clone())).unwrap());
            async move {
                let resp = app.oneshot(request).await.unwrap();
                (resp.status(), body_json(resp).await["error"].as_str().unwrap_or("").to_string())
            }
        };
        let sign = |signer: &str, device: &str, method: &str, path: &str, body: &str, time: u64| {
            headers(&secret(signer), device, &list, method, path, body.as_bytes(), time).to_vec()
        };
        let refused =
            (StatusCode::FORBIDDEN, "this request isn't signed by a device of this login's device list".to_string());
        let path = format!("/api/vault?id=ws-1&genesis={list}");

        // A manager's own device, within two minutes of the Station's clock.
        for time in [now(), now() - 100_000, now() + 100_000] {
            assert_eq!(send("POST", &path, sign("ws-1", "ws-1", "POST", &path, &body, time)).await.0, StatusCode::OK);
        }
        let second = format!("/api/vault?id=mac-2&genesis={list}");
        assert_eq!(send("POST", &second, sign("mac-2", "mac-2", "POST", &second, &body, now())).await.0, StatusCode::OK);

        // The same login naming a manager's id, signed with another listed device's key.
        for other in ["tablet", "mac-2"] {
            assert_eq!(send("POST", &path, sign(other, "ws-1", "POST", &path, &body, now())).await, refused, "{other}");
        }
        // A device without `manage` that signs as itself is refused as one.
        let tablet = format!("/api/vault?id=tablet&genesis={list}");
        assert_eq!(
            send("POST", &tablet, sign("tablet", "tablet", "POST", &tablet, &body, now())).await,
            (StatusCode::FORBIDDEN, "only a host or a manager's app reads and writes these rows".into())
        );

        // Another body, path, method or list, and a time more than two minutes off.
        let reordered = format!("/api/vault?genesis={list}&id=ws-1");
        for sent in [
            sign("ws-1", "ws-1", "POST", &path, "{}", now()),
            sign("ws-1", "ws-1", "POST", &reordered, &body, now()),
            sign("ws-1", "ws-1", "POST", "/api/vault", &body, now()),
            sign("ws-1", "ws-1", "GET", &path, &body, now()),
            headers(&secret("ws-1"), "ws-1", &genesis("ws-2"), "POST", &path, body.as_bytes(), now()).to_vec(),
            sign("ws-1", "ws-1", "POST", &path, &body, now() - 125_000),
            sign("ws-1", "ws-1", "POST", &path, &body, now() + 125_000),
        ] {
            assert_eq!(send("POST", &path, sent.clone()).await, refused, "{sent:?}");
        }
        // The path is signed as sent: the same query in another order is another path.
        let sent = sign("ws-1", "ws-1", "POST", &reordered, &body, now());
        assert_eq!(send("POST", &reordered, sent).await.0, StatusCode::OK);

        // A missing or malformed header.
        let good = sign("ws-1", "ws-1", "POST", &path, &body, now());
        let (time, signature) = (good[0].clone(), good[1].clone());
        for sent in [
            vec![],
            vec![time.clone()],
            vec![signature.clone()],
            vec![(time.0, format!("+{}", time.1)), signature.clone()],
            vec![(time.0, format!("{}.0", time.1)), signature.clone()],
            vec![time.clone(), (signature.0, format!("{}=", signature.1))],
            vec![time.clone(), (signature.0, signature.1[..80].to_string())],
        ] {
            assert_eq!(send("POST", &path, sent.clone()).await, refused, "{sent:?}");
        }
        // A read is signed too, over an empty body.
        assert_eq!(send("GET", &path, vec![]).await, refused);
        assert_eq!(send("GET", &path, sign("ws-1", "ws-1", "GET", &path, &body, now())).await, refused);
        assert_eq!(send("GET", &path, sign("ws-1", "ws-1", "GET", &path, "", now())).await.0, StatusCode::OK);

        // A device the list no longer names is refused, whatever it signs.
        directory.managers.remove("mac-2");
        directory.keys.remove("mac-2");
        s.state.recovery.set_directory(&list, &owner, directory);
        assert_eq!(send("POST", &second, sign("mac-2", "mac-2", "POST", &second, &body, now())).await, refused);

        // Only the five calls that passed stored a vault.
        assert_eq!(s.listed("manager").await.len(), 5);
    }

    #[tokio::test]
    async fn a_vault_is_listed_and_read_by_its_scope() {
        let s = scoped().await;
        s.create("manager", json!({"summary": "everyone", "scope": "global"})).await;
        s.create("h1", json!({"summary": "one", "scope": "host", "host": "host-1"})).await;
        let two = s.create("h2", json!({"summary": "two", "scope": "host", "host": "host-2"})).await;
        s.create("h2", json!({"summary": "repo", "scope": "repo", "repo": "repo-a"})).await;
        s.call("h2", "POST", &format!("/api/vault/{two}"), json!({"text": "kept on host-2"})).await;

        assert_eq!(s.listed("h1").await, ["everyone", "one", "repo"]);
        assert_eq!(s.listed("h2").await, ["everyone", "repo", "two"]);
        assert_eq!(s.listed("manager").await, ["everyone", "one", "repo", "two"]);

        // Each item carries the four scope fields.
        let (_, list) = s.call("h2", "GET", "/api/vault", json!(null)).await;
        let item = list.as_array().unwrap().iter().find(|item| item["summary"] == "two").unwrap();
        assert_eq!(item, &json!({"vault_id": two, "summary": "two", "scope": "host", "host": "host-2", "project": "", "repo": "",
            "entries": 1, "last_writer": "host-2", "last_written_at": item["last_written_at"]}));

        // A vault the caller isn't sent is answered as one that doesn't exist, on every call.
        let missing = "/api/vault/v-doesnotexist";
        for (method, tail, body) in [
            ("GET", "", json!(null)),
            ("POST", "", json!({"text": "written by host-1"})),
            ("POST", "/summary", json!({"text": "renamed"})),
            ("POST", "/scope", json!({"scope": "global"})),
            ("POST", "/encryption", json!({"entries": []})),
        ] {
            let not_sent = s.call("h1", method, &format!("/api/vault/{two}{tail}"), body.clone()).await;
            assert_eq!(not_sent.0, StatusCode::NOT_FOUND, "{tail}");
            assert_eq!(not_sent, s.call("h1", method, &format!("{missing}{tail}"), body).await, "{tail}");
        }
        // Nothing changed.
        let (_, entries) = s.call("manager", "GET", &format!("/api/vault/{two}"), json!(null)).await;
        assert_eq!(entries.as_array().unwrap().len(), 1);
        assert_eq!(entries[0]["content"], "kept on host-2");
        assert_eq!(s.listed("h2").await, ["everyone", "repo", "two"]);
    }

    #[tokio::test]
    async fn a_new_vault_takes_only_a_well_formed_scope_the_caller_is_sent() {
        let s = scoped().await;
        for malformed in [
            json!({}),
            json!({"scope": "machine", "host": "host-1"}),
            json!({"scope": "host"}),
            json!({"scope": "global", "host": "host-1"}),
            json!({"scope": "repo", "repo": "repo-a", "project": "p-1"}),
            json!({"scope": "project"}),
        ] {
            let (status, body) = s.call("h1", "POST", "/api/vault", malformed.clone()).await;
            assert_eq!((status, body["error"].as_str()), (StatusCode::BAD_REQUEST, Some("invalid vault scope")), "{malformed}");
        }
        // Another host's scope, and a host the list doesn't hold.
        for (who, scope) in [("h1", json!({"scope": "host", "host": "host-2"})), ("manager", json!({"scope": "host", "host": "host-9"}))] {
            let (status, body) = s.call(who, "POST", "/api/vault", scope.clone()).await;
            assert_eq!((status, body["error"].as_str()), (StatusCode::FORBIDDEN, Some("out of scope")), "{scope}");
        }
        assert!(s.listed("manager").await.is_empty());
        // A manager is sent every scope.
        s.create("manager", json!({"summary": "for host-2", "scope": "host", "host": "host-2"})).await;
        assert_eq!(s.listed("h2").await, ["for host-2"]);
    }

    /// A project's vault is sent to the hosts in the project's `hosts` and to
    /// managers, and a vault goes only into a live project.
    #[tokio::test]
    async fn a_project_vault_is_sent_to_the_projects_hosts() {
        let s = scoped().await;
        set_project(&s.state, "ws-1", "p-1", &["host-1"]).await;
        let project = json!({"summary": "plan", "scope": "project", "project": "p-1"});
        // A host outside the project, and a project the list doesn't hold.
        let unlisted = json!({"summary": "plan", "scope": "project", "project": "p-9"});
        for (who, body) in [("h2", &project), ("h1", &unlisted), ("manager", &unlisted)] {
            let (status, body) = s.call(who, "POST", "/api/vault", body.clone()).await;
            assert_eq!((status, body["error"].as_str()), (StatusCode::FORBIDDEN, Some("out of scope")), "{who}");
        }
        let vault_id = s.create("h1", project).await;
        assert_eq!(s.listed("manager").await, ["plan"]);
        assert_eq!(s.listed("h1").await, ["plan"]);
        assert!(s.listed("h2").await.is_empty());
        assert_eq!(s.call("h2", "GET", &format!("/api/vault/{vault_id}"), json!(null)).await.0, StatusCode::NOT_FOUND);

        // A vault moves into a project by a caller that is sent the project's vaults.
        let own = s.create("h2", json!({"summary": "notes", "scope": "host", "host": "host-2"})).await;
        let scope = format!("/api/vault/{own}/scope");
        let moved = json!({"scope": "project", "project": "p-1"});
        let (status, body) = s.call("h2", "POST", &scope, moved.clone()).await;
        assert_eq!((status, body["error"].as_str()), (StatusCode::FORBIDDEN, Some("out of scope")));
        assert_eq!(s.call("manager", "POST", &scope, moved).await.0, StatusCode::OK);
        assert_eq!(s.listed("h1").await, ["notes", "plan"]);
        assert!(s.listed("h2").await.is_empty());

        // A host that leaves the project is sent none of its vaults.
        set_project(&s.state, "ws-1", "p-1", &["host-2"]).await;
        assert!(s.listed("h1").await.is_empty());
        assert_eq!(s.listed("h2").await, ["notes", "plan"]);
    }

    #[tokio::test]
    async fn a_scope_move_keeps_the_vault_and_changes_who_is_sent_it() {
        let s = scoped().await;
        let vault_id = s.create("h1", json!({"summary": "notes", "scope": "host", "host": "host-1"})).await;
        let path = format!("/api/vault/{vault_id}");
        s.call("h1", "POST", &path, json!({"text": "v1"})).await;
        s.call("h1", "POST", &path, json!({"text": "v2", "entry_id": 1})).await;
        let scope = format!("{path}/scope");

        // The caller must be sent the new scope too, and the fields must fit it.
        let (status, body) = s.call("h1", "POST", &scope, json!({"scope": "host", "host": "host-2"})).await;
        assert_eq!((status, body["error"].as_str()), (StatusCode::FORBIDDEN, Some("out of scope")));
        let (status, _) = s.call("h1", "POST", &scope, json!({"scope": "repo"})).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(s.call("h2", "GET", &path, json!(null)).await.0, StatusCode::NOT_FOUND);

        // To global: same id, entries and history, now sent to host-2.
        assert_eq!(s.call("h1", "POST", &scope, json!({"scope": "global"})).await, (StatusCode::OK, json!({})));
        let (status, history) = s.call("h2", "GET", &path, json!(null)).await;
        assert_eq!((status, history.as_array().unwrap().len()), (StatusCode::OK, 1));
        assert_eq!((&history[0]["content"], &history[0]["version"]), (&json!("v2"), &json!(2)));
        assert_eq!(s.state.vault.read(&vault_id, None, true).await.unwrap().len(), 2);
        assert_eq!(s.listed("h2").await, ["notes"]);

        // A manager moves it to host-2's scope: host-1 is no longer sent it.
        let to_two = json!({"scope": "host", "host": "host-2"});
        assert_eq!(s.call("manager", "POST", &scope, to_two).await, (StatusCode::OK, json!({})));
        assert_eq!(s.call("h1", "GET", &path, json!(null)).await.0, StatusCode::NOT_FOUND);
        assert!(s.listed("h1").await.is_empty());
        assert_eq!(s.listed("h2").await, ["notes"]);
    }

    #[tokio::test]
    async fn only_a_managers_app_deletes_a_vault() {
        let s = scoped().await;
        let vault_id = s.create("h1", json!({"summary": "notes", "scope": "host", "host": "host-1"})).await;
        let path = format!("/api/vault/{vault_id}");
        s.call("h1", "POST", &path, json!({"text": "v1"})).await;

        let (status, body) = s.call("h1", "DELETE", &path, json!(null)).await;
        assert_eq!((status, body["error"].as_str()), (StatusCode::FORBIDDEN, Some("only a manager's app deletes a vault")));
        assert_eq!(s.listed("h1").await, ["notes"]);

        assert_eq!(s.call("manager", "DELETE", &path, json!(null)).await, (StatusCode::OK, json!({})));
        for call in [s.call("h1", "GET", &path, json!(null)).await, s.call("manager", "DELETE", &path, json!(null)).await] {
            assert_eq!(call, (StatusCode::NOT_FOUND, json!({"error": "vault not found"})));
        }
        assert!(s.listed("h1").await.is_empty());
    }
}
