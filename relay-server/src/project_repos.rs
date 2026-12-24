//! A project's repos document (Atem's projects.md, section 3): one sealed copy per
//! account and digest, served by the digest. The Station can't read or check it.
//! Any host or app of the account reads it; only a manager's app stores it.

use axum::{
    body::Body,
    extract::{Path, Query, State},
    http::{request::Parts, StatusCode},
    response::{IntoResponse, Response},
};

use crate::encryption::envelope_kid;
use crate::scopes::{authenticate, caller, CallerQuery, Role, NOT_CURRENT};
use crate::vault_routes::err;
use crate::AppState;

/// Byte limit on the sealed text (also the PUT route's `DefaultBodyLimit`).
pub(crate) const MAX_SEALED: usize = 128 * 1024;

/// A SHA-256 as 64 lowercase hex characters.
fn digest(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn unavailable(error: impl std::fmt::Display) -> Response {
    tracing::error!("repos document store error: {}", error);
    err(StatusCode::INTERNAL_SERVER_ERROR, "temporarily unavailable").into_response()
}

/// PUT /api/project-repos/:repos_hash  `e1.` text -> 204
pub async fn put_handler(
    State(state): State<AppState>,
    parts: Parts,
    Path(repos_hash): Path<String>,
    Query(query): Query<CallerQuery>,
    body: Body,
) -> Response {
    let who = match authenticate(&state, &parts).await {
        Ok(who) => who,
        Err(refusal) => return refusal.into_response(),
    };
    // Read only once the login passes; the manager's device signs the body as received.
    let bytes = match axum::body::to_bytes(body, MAX_SEALED).await {
        Ok(bytes) => bytes,
        Err(e) if crate::knowledge_routes::is_length_limit(&e) => {
            return err(StatusCode::PAYLOAD_TOO_LARGE, "request body too large").into_response()
        }
        Err(_) => return err(StatusCode::BAD_REQUEST, "could not read request body").into_response(),
    };
    let caller = match caller(&state, who, &parts, Some(&bytes), query.id.as_deref(), query.genesis.as_deref()).await {
        Ok(caller) => caller,
        Err(refusal) => return refusal.into_response(),
    };
    if caller.role != Role::Manager {
        return err(StatusCode::FORBIDDEN, "only a manager's app stores a repos document").into_response();
    }
    if !digest(&repos_hash) {
        return err(StatusCode::BAD_REQUEST, "invalid repos hash").into_response();
    }
    let Some(sealed) = std::str::from_utf8(&bytes).ok().filter(|text| envelope_kid(text).is_some()) else {
        return err(StatusCode::BAD_REQUEST, "invalid repos document").into_response();
    };
    match caller.vault(&state).put_project_repos(&caller.account, &repos_hash, sealed).await {
        Ok(()) => StatusCode::NO_CONTENT.into_response(),
        Err(crate::vault_store::VaultError::NotCurrent) => err(StatusCode::FORBIDDEN, NOT_CURRENT).into_response(),
        Err(e) => unavailable(e),
    }
}

/// GET /api/project-repos/:repos_hash -> 200 with the `e1.` text, or 404
pub async fn get_handler(
    State(state): State<AppState>,
    parts: Parts,
    Path(repos_hash): Path<String>,
    Query(query): Query<CallerQuery>,
) -> Response {
    let who = match authenticate(&state, &parts).await {
        Ok(who) => who,
        Err(refusal) => return refusal.into_response(),
    };
    // Any app of the account reads: no device signature is asked.
    let caller = match caller(&state, who, &parts, None, query.id.as_deref(), query.genesis.as_deref()).await {
        Ok(caller) => caller,
        Err(refusal) => return refusal.into_response(),
    };
    let missing = || err(StatusCode::NOT_FOUND, "repos document not found").into_response();
    if !digest(&repos_hash) {
        return missing();
    }
    match state.vault.get_project_repos(&caller.account, &repos_hash).await {
        Ok(Some(sealed)) => ([(axum::http::header::CONTENT_TYPE, "text/plain; charset=utf-8")], sealed).into_response(),
        Ok(None) => missing(),
        Err(e) => unavailable(e),
    }
}

#[cfg(test)]
mod tests;
