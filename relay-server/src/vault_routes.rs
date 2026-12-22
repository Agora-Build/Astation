use axum::{
    body::Body,
    extract::{Path, Query, State},
    http::{HeaderMap, StatusCode},
    Json,
};
use serde::Deserialize;
use serde_json::json;

use crate::encryption::{valid_envelope, EncryptionState};
use crate::vault_store::{VaultError, VaultMeta, VaultRewriteEntry};
use crate::AppState;

pub(crate) type ErrResp = (StatusCode, Json<serde_json::Value>);

pub(crate) fn err(status: StatusCode, msg: &str) -> ErrResp {
    (status, Json(json!({ "error": msg })))
}

fn vault_write_error(error: VaultError) -> ErrResp {
    match error {
        VaultError::NotFound => err(StatusCode::NOT_FOUND, "vault not found"),
        VaultError::EncryptionConflict => err(
            StatusCode::CONFLICT,
            "vault content does not match the account encryption mode",
        ),
        VaultError::Db(message) => {
            tracing::error!("vault store error: {}", message);
            err(StatusCode::INTERNAL_SERVER_ERROR, "temporarily unavailable")
        }
    }
}

/// The authenticated caller of a vault (or knowledge) request.
pub(crate) struct Caller {
    pub(crate) work_session_id: String,
    pub(crate) client_id: String,
}

#[derive(Debug, Deserialize)]
pub struct VaultQuery {
    /// atem instance_id — the authorization principal.
    pub id: Option<String>,
    /// Incremental read cursor (read endpoint only).
    pub since: Option<i64>,
    /// Whether to return full history (read endpoint only).
    pub history: Option<bool>,
}

/// Validate the session + extract the client_id. The session resolves to the
/// astation_id (work_session_id) it is bound to; the only source is the
/// durable binding a verified Astation pushed (`relayBind`/`relaySessions`,
/// see `relay.rs`). 401 on a missing or unbound session, 400 on a missing
/// client id, 503 if the identity store is unavailable.
///
/// `id` is the caller's `?id=<client_id>` query value; shared by vault and
/// knowledge routes without coupling to either module's query struct shape.
pub(crate) async fn resolve_caller(
    state: &AppState,
    headers: &HeaderMap,
    id: Option<&str>,
) -> Result<Caller, ErrResp> {
    // Authorization: session <session_id>
    let auth = headers
        .get("authorization")
        .and_then(|h| h.to_str().ok())
        .unwrap_or("");
    let session_id = auth
        .strip_prefix("session ")
        .or_else(|| auth.strip_prefix("Session "))
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| err(StatusCode::UNAUTHORIZED, "missing session authorization"))?;

    let client_id = id
        .filter(|s| !s.is_empty())
        .ok_or_else(|| err(StatusCode::BAD_REQUEST, "missing ?id=<client_id>"))?
        .to_string();

    let astation_id = state
        .identity
        .resolve(session_id, chrono::Utc::now().timestamp())
        .await
        .map_err(|e| {
            tracing::error!("Identity store error resolving a session: {}", e);
            err(StatusCode::SERVICE_UNAVAILABLE, "temporarily unavailable")
        })?
        .ok_or_else(|| err(StatusCode::UNAUTHORIZED, "invalid or unbound session"))?;

    let work_session_id = state
        .accounts
        .resolve_data_account(&astation_id)
        .await
        .map_err(|e| {
            tracing::error!("Account store error resolving data account: {}", e);
            err(StatusCode::SERVICE_UNAVAILABLE, "temporarily unavailable")
        })?;

    Ok(Caller {
        work_session_id,
        client_id,
    })
}

/// Same account only. `client_id` is the caller's own `?id=` claim, which the
/// relay can't verify, so it labels who wrote an entry but never grants
/// access: honoring it here let any session read another account's vaults by
/// claiming a past writer's id.
fn can_read(meta: &VaultMeta, caller: &Caller) -> bool {
    caller.work_session_id == meta.work_session_id
}

fn can_write(meta: &VaultMeta, caller: &Caller) -> bool {
    caller.work_session_id == meta.work_session_id
}

async fn load_meta(state: &AppState, vault_id: &str) -> Result<VaultMeta, ErrResp> {
    state
        .vault
        .get_meta(vault_id)
        .await
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()))?
        .ok_or_else(|| err(StatusCode::NOT_FOUND, "vault not found"))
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

fn migration_content(value: &str, encryption: &EncryptionState) -> bool {
    match encryption.mode.as_str() {
        "enabling" => encryption
            .kid
            .as_deref()
            .is_some_and(|kid| value.is_empty() || valid_envelope(value, kid)),
        _ => false,
    }
}

// ─────────────────────────── Handlers ───────────────────────────

#[derive(Debug, Deserialize)]
pub struct CreateVaultRequest {
    #[serde(default)]
    pub summary: String,
}

/// POST /api/vault  {summary} -> {vault_id}
pub async fn create_vault_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<VaultQuery>,
    Json(body): Json<CreateVaultRequest>,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let caller = resolve_caller(&state, &headers, query.id.as_deref()).await?;
    let encryption = encryption_state(&state, &caller.work_session_id).await?;
    if !allowed_content(&body.summary, &encryption) {
        return Err(err(
            StatusCode::CONFLICT,
            "vault summary does not match the account encryption mode",
        ));
    }
    let vault_id = state
        .vault
        .create_vault(&caller.work_session_id, &caller.client_id, &body.summary)
        .await
        .map_err(vault_write_error)?;
    Ok(Json(json!({ "vault_id": vault_id })))
}

/// GET /api/vault -> [{vault_id, summary}]
pub async fn list_vaults_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<VaultQuery>,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let caller = resolve_caller(&state, &headers, query.id.as_deref()).await?;
    let items = state
        .vault
        .list_readable(&caller.work_session_id)
        .await
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()))?;
    Ok(Json(serde_json::to_value(items).unwrap()))
}

/// GET /api/vault/:id [?since&history] -> [VaultEntry]
pub async fn read_vault_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(vault_id): Path<String>,
    Query(query): Query<VaultQuery>,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let caller = resolve_caller(&state, &headers, query.id.as_deref()).await?;
    let meta = load_meta(&state, &vault_id).await?;
    if !can_read(&meta, &caller) {
        return Err(err(StatusCode::FORBIDDEN, "not authorized to read this vault"));
    }
    let entries = state
        .vault
        .read(&vault_id, query.since, query.history.unwrap_or(false))
        .await
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()))?;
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
    headers: HeaderMap,
    Path(vault_id): Path<String>,
    Query(query): Query<VaultQuery>,
    Json(body): Json<WriteVaultRequest>,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let caller = resolve_caller(&state, &headers, query.id.as_deref()).await?;
    let meta = load_meta(&state, &vault_id).await?;
    if !can_write(&meta, &caller) {
        return Err(err(StatusCode::FORBIDDEN, "not authorized to write this vault"));
    }
    let encryption = encryption_state(&state, &caller.work_session_id).await?;
    if !allowed_content(&body.text, &encryption) {
        return Err(err(
            StatusCode::CONFLICT,
            "vault entry does not match the account encryption mode",
        ));
    }

    let result = if let Some(entry_no) = body.entry_id {
        state
            .vault
            .override_entry(
                &caller.work_session_id,
                &vault_id,
                entry_no,
                &caller.client_id,
                &body.text,
            )
            .await
    } else {
        state
            .vault
            .append(
                &caller.work_session_id,
                &vault_id,
                &caller.client_id,
                &body.text,
            )
            .await
    }
    .map_err(vault_write_error)?;

    // Record the content writer (dedup).
    state
        .vault
        .add_writer(&vault_id, &caller.client_id)
        .await
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()))?;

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
    headers: HeaderMap,
    Path(vault_id): Path<String>,
    Query(query): Query<VaultQuery>,
    Json(body): Json<SetSummaryRequest>,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let caller = resolve_caller(&state, &headers, query.id.as_deref()).await?;
    let meta = load_meta(&state, &vault_id).await?;
    // set-summary uses the read predicate (mutable, low-stakes).
    if !can_read(&meta, &caller) {
        return Err(err(StatusCode::FORBIDDEN, "not authorized for this vault"));
    }
    let encryption = encryption_state(&state, &caller.work_session_id).await?;
    if !allowed_content(&body.text, &encryption) {
        return Err(err(
            StatusCode::CONFLICT,
            "vault summary does not match the account encryption mode",
        ));
    }
    state
        .vault
        .set_summary(&caller.work_session_id, &vault_id, &body.text)
        .await
        .map_err(vault_write_error)?;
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
    #[serde(default)]
    pub entries: Vec<VaultRewriteEntry>,
}

/// POST /api/vault/:id/encryption re-seals exactly the listed history rows, and the summary when given, in one
/// transaction; unlisted rows keep their content. An unknown row is 404 and nothing changes.
pub async fn rewrite_encryption_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(vault_id): Path<String>,
    Query(query): Query<VaultQuery>,
    body: Body,
) -> Result<Json<serde_json::Value>, ErrResp> {
    let caller = resolve_caller(&state, &headers, query.id.as_deref()).await?;
    // Read only after the caller is authenticated, as the knowledge batches do.
    let bytes = axum::body::to_bytes(body, VAULT_REWRITE_BODY_LIMIT).await.map_err(|e| {
        if crate::knowledge_routes::is_length_limit(&e) {
            err(StatusCode::PAYLOAD_TOO_LARGE, "request body too large")
        } else {
            err(StatusCode::BAD_REQUEST, "could not read request body")
        }
    })?;
    let body: RewriteVaultRequest = serde_json::from_slice(&bytes)
        .map_err(|_| err(StatusCode::BAD_REQUEST, "invalid vault rewrite"))?;
    let meta = load_meta(&state, &vault_id).await?;
    if !can_write(&meta, &caller) {
        return Err(err(StatusCode::FORBIDDEN, "not authorized to rewrite this vault"));
    }
    let encryption = encryption_state(&state, &caller.work_session_id).await?;
    if body.summary.as_deref().is_some_and(|summary| !migration_content(summary, &encryption))
        || body
            .entries
            .iter()
            .any(|entry| !migration_content(&entry.content, &encryption))
    {
        return Err(err(StatusCode::CONFLICT, "invalid encryption migration"));
    }
    state
        .vault
        .rewrite_encrypted_fields(
            &caller.work_session_id,
            &vault_id,
            body.summary.as_deref(),
            &body.entries,
        )
        .await
        .map_err(vault_write_error)?;
    Ok(Json(json!({})))
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::auth::{create_session, SessionStatus};
    use crate::identity_store::IdentityError;
    use crate::relay::RelayHub;
    use crate::rtc_session::RtcSessionStore;
    use crate::session_store::SessionStore;
    use crate::vault_store::InMemoryVaultStore;
    use crate::voice_session::VoiceSessionStore;
    use axum::body::Body;
    use axum::http::Request;
    use axum::routing::{get, post};
    use axum::Router;
    use std::sync::Arc;
    use tower::ServiceExt;

    /// A new session id bound to `astation_id` in the identity store (what a
    /// verified Astation's relayBind does).
    pub(crate) async fn bind_session(state: &AppState, astation_id: &str) -> String {
        let session_id = uuid::Uuid::new_v4().to_string();
        state
            .identity
            .bind(&session_id, astation_id, &crate::identity_store::tests::host("host-1"), chrono::Utc::now().timestamp())
            .await
            .unwrap();
        session_id
    }

    /// Build an AppState with an in-memory vault and a session bound to
    /// `astation_id`. Returns (state, session_id).
    async fn test_state(astation_id: &str) -> (AppState, String) {
        let state = AppState {
            recovery: crate::remote_api::recovery::RecoveryStore::disabled(),
            sessions: SessionStore::new(),
            relay: RelayHub::new(),
            rtc_sessions: RtcSessionStore::new(),
            voice_sessions: VoiceSessionStore::new(),
            vault: Arc::new(InMemoryVaultStore::new()),
            knowledge: Arc::new(crate::knowledge_store::InMemoryKnowledgeStore::new()),
            identity: Arc::new(crate::identity_store::InMemoryIdentityStore::new()),
            accounts: Arc::new(crate::account_store::InMemoryAccountStore::default()),
        };
        let session_id = bind_session(&state, astation_id).await;
        (state, session_id)
    }

    fn app(state: AppState) -> Router {
        Router::new()
            .route("/api/vault", post(create_vault_handler).get(list_vaults_handler))
            .route("/api/vault/:id", get(read_vault_handler).post(write_vault_handler))
            .route("/api/vault/:id/summary", post(set_summary_handler))
            .with_state(state)
    }

    async fn body_json(resp: axum::response::Response) -> serde_json::Value {
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX).await.unwrap();
        serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null)
    }

    fn req(method: &str, uri: &str, session: &str, body: &str) -> Request<Body> {
        Request::builder()
            .method(method)
            .uri(uri)
            .header("authorization", format!("session {}", session))
            .header("content-type", "application/json")
            .body(Body::from(body.to_string()))
            .unwrap()
    }

    #[tokio::test]
    async fn create_then_read_roundtrip() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);

        let resp = app.clone()
            .oneshot(req("POST", "/api/vault?id=client-a", &sess, r#"{"summary":"auth refactor"}"#))
            .await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let vault_id = body_json(resp).await["vault_id"].as_str().unwrap().to_string();

        // Write an entry.
        let resp = app.clone()
            .oneshot(req("POST", &format!("/api/vault/{}?id=client-a", vault_id), &sess, r#"{"text":"decided: JWT in cookie"}"#))
            .await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let w = body_json(resp).await;
        assert_eq!(w["entry_no"], 1);
        assert_eq!(w["version"], 1);

        // Read current view.
        let resp = app.clone()
            .oneshot(req("GET", &format!("/api/vault/{}?id=client-a", vault_id), &sess, ""))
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
                .oneshot(req("POST", "/api/vault?id=a", &sess, r#"{}"#)).await.unwrap();
            body_json(resp).await["vault_id"].as_str().unwrap().to_string()
        };

        app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=a", vault_id), &sess, r#"{"text":"v1"}"#)).await.unwrap();
        app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=a", vault_id), &sess, r#"{"text":"v2","entry_id":1}"#)).await.unwrap();

        // Current view: only v2.
        let current = body_json(app.clone().oneshot(req("GET", &format!("/api/vault/{}?id=a", vault_id), &sess, "")).await.unwrap()).await;
        assert_eq!(current.as_array().unwrap().len(), 1);
        assert_eq!(current[0]["version"], 2);

        // History: v1 + v2.
        let history = body_json(app.clone().oneshot(req("GET", &format!("/api/vault/{}?id=a&history=true", vault_id), &sess, "")).await.unwrap()).await;
        assert_eq!(history.as_array().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn since_filters() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);
        let vault_id = body_json(app.clone().oneshot(req("POST", "/api/vault?id=a", &sess, r#"{}"#)).await.unwrap()).await["vault_id"].as_str().unwrap().to_string();
        let w1 = body_json(app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=a", vault_id), &sess, r#"{"text":"first"}"#)).await.unwrap()).await;
        app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=a", vault_id), &sess, r#"{"text":"second"}"#)).await.unwrap();
        let seq1 = w1["seq"].as_i64().unwrap();

        let after = body_json(app.clone().oneshot(req("GET", &format!("/api/vault/{}?id=a&history=true&since={}", vault_id, seq1), &sess, "")).await.unwrap()).await;
        assert_eq!(after.as_array().unwrap().len(), 1);
        assert_eq!(after[0]["content"], "second");
    }

    #[tokio::test]
    async fn authz_other_account_cannot_read_by_claiming_a_writer_id() {
        // Vault created in ws-1 by client-a, who becomes a writer.
        let (state, sess1) = test_state("ws-1").await;
        // Add a second session bound to a different work session ws-2.
        let sess2 = bind_session(&state, "ws-2").await;

        let app = app(state);
        let vault_id = body_json(app.clone().oneshot(req("POST", "/api/vault?id=client-a", &sess1, r#"{}"#)).await.unwrap()).await["vault_id"].as_str().unwrap().to_string();
        // client-a writes → becomes a past writer.
        app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=client-a", vault_id), &sess1, r#"{"text":"x"}"#)).await.unwrap();

        // Another account (ws-2) claiming writer client-a's id: read FORBIDDEN.
        let read = app.clone().oneshot(req("GET", &format!("/api/vault/{}?id=client-a", vault_id), &sess2, "")).await.unwrap();
        assert_eq!(read.status(), StatusCode::FORBIDDEN);

        // ...and it isn't listed for them either.
        let list = body_json(app.clone().oneshot(req("GET", "/api/vault?id=client-a", &sess2, "")).await.unwrap()).await;
        assert_eq!(list, serde_json::json!([]));

        // Same claim: write FORBIDDEN.
        let write = app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=client-a", vault_id), &sess2, r#"{"text":"y"}"#)).await.unwrap();
        assert_eq!(write.status(), StatusCode::FORBIDDEN);

        // Stranger (ws-2, not a writer): read FORBIDDEN.
        let stranger = app.clone().oneshot(req("GET", &format!("/api/vault/{}?id=stranger", vault_id), &sess2, "")).await.unwrap();
        assert_eq!(stranger.status(), StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn missing_session_is_401() {
        let (state, _sess) = test_state("ws-1").await;
        let app = app(state);
        let resp = app.oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/vault?id=a")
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
        let vault_id = body_json(app.clone().oneshot(req("POST", "/api/vault?id=a", &sess, r#"{"summary":"old"}"#)).await.unwrap()).await["vault_id"].as_str().unwrap().to_string();
        let resp = app.clone().oneshot(req("POST", &format!("/api/vault/{}/summary?id=a", vault_id), &sess, r#"{"text":"new summary"}"#)).await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);

        let list = body_json(app.clone().oneshot(req("GET", "/api/vault?id=a", &sess, "")).await.unwrap()).await;
        assert_eq!(list[0]["summary"], "new summary");
    }

    #[tokio::test]
    async fn read_missing_vault_is_404() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);
        let resp = app.oneshot(req("GET", "/api/vault/v-doesnotexist?id=a", &sess, "")).await.unwrap();
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn missing_client_id_is_400() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);
        // No ?id= query param.
        let resp = app.oneshot(req("POST", "/api/vault", &sess, r#"{"summary":"x"}"#)).await.unwrap();
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
    }

    fn unbound_state() -> AppState {
        AppState {
            recovery: crate::remote_api::recovery::RecoveryStore::disabled(),
            sessions: SessionStore::new(),
            relay: RelayHub::new(),
            rtc_sessions: RtcSessionStore::new(),
            voice_sessions: VoiceSessionStore::new(),
            vault: Arc::new(InMemoryVaultStore::new()),
            knowledge: Arc::new(crate::knowledge_store::InMemoryKnowledgeStore::new()),
            identity: Arc::new(crate::identity_store::InMemoryIdentityStore::new()),
            accounts: Arc::new(crate::account_store::InMemoryAccountStore::default()),
        }
    }

    /// A granted SessionStore session (even one carrying an astation_id)
    /// authorizes nothing without an identity binding.
    #[tokio::test]
    async fn granted_but_unbound_session_is_401() {
        let state = unbound_state();
        let mut session = create_session("host");
        session.status = SessionStatus::Granted;
        session.astation_id = Some("ws-1".to_string());
        let sess = session.id.clone();
        state.sessions.create(session).await.unwrap();
        let resp = app(state).oneshot(req("POST", "/api/vault?id=a", &sess, r#"{}"#)).await.unwrap();
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn identity_binding_authorizes_vault_create() {
        let state = unbound_state();
        let session_id = bind_session(&state, "astation-work-session").await;
        let resp = app(state)
            .oneshot(req(
                "POST",
                "/api/vault?id=atem-a",
                &session_id,
                r#"{"summary":"verified"}"#,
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
        let resp = app(state).oneshot(req("GET", "/api/vault?id=a", &session_id, "")).await.unwrap();
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    /// An identity store that always fails (database down).
    struct FailingIdentity;

    #[async_trait::async_trait]
    impl crate::identity_store::IdentityStore for FailingIdentity {

        async fn resolve_session(&self, _: &str, _: i64) -> Result<Option<crate::identity_store::BoundSession>, crate::identity_store::IdentityError> {
        Ok(None)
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
        let resp = app(state).oneshot(req("GET", "/api/vault?id=a", "some-session", "")).await.unwrap();
        assert_eq!(resp.status(), StatusCode::SERVICE_UNAVAILABLE);
    }

    #[tokio::test]
    async fn list_is_isolated_by_work_session() {
        let (state, sess1) = test_state("ws-1").await;
        // Second session, bound to ws-2.
        let sess2 = bind_session(&state, "ws-2").await;
        let app = app(state);

        // Create one vault in each work session.
        app.clone().oneshot(req("POST", "/api/vault?id=a", &sess1, r#"{"summary":"in-ws1"}"#)).await.unwrap();
        app.clone().oneshot(req("POST", "/api/vault?id=b", &sess2, r#"{"summary":"in-ws2"}"#)).await.unwrap();

        let list1 = body_json(app.clone().oneshot(req("GET", "/api/vault?id=a", &sess1, "")).await.unwrap()).await;
        assert_eq!(list1.as_array().unwrap().len(), 1);
        assert_eq!(list1[0]["summary"], "in-ws1");

        let list2 = body_json(app.clone().oneshot(req("GET", "/api/vault?id=b", &sess2, "")).await.unwrap()).await;
        assert_eq!(list2.as_array().unwrap().len(), 1);
        assert_eq!(list2[0]["summary"], "in-ws2");
    }

    #[tokio::test]
    async fn append_returns_incrementing_entry_nos_over_http() {
        let (state, sess) = test_state("ws-1").await;
        let app = app(state);
        let vault_id = body_json(app.clone().oneshot(req("POST", "/api/vault?id=a", &sess, r#"{}"#)).await.unwrap()).await["vault_id"].as_str().unwrap().to_string();

        let w1 = body_json(app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=a", vault_id), &sess, r#"{"text":"one"}"#)).await.unwrap()).await;
        let w2 = body_json(app.clone().oneshot(req("POST", &format!("/api/vault/{}?id=a", vault_id), &sess, r#"{"text":"two"}"#)).await.unwrap()).await;
        assert_eq!(w1["entry_no"], 1);
        assert_eq!(w2["entry_no"], 2);
    }
}
