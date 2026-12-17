//! Atem Credentials on the Station (Atem designs/e2e-encryption.md, "The Station's
//! credentials read API", agreed on Atem #236 7727695169). Managers commit signed
//! statements under `/api/remote/v1/logs/:genesis/cred`; hosts read them through
//! `/api/cred/v1`. The shared core checks every statement at upload, and the Station
//! passes the exact bytes it checked. It never holds a key or a plain value.
//! PostgreSQL only: both replicas read one database, each request in one snapshot.

pub(crate) mod host;
pub(crate) mod manager;
mod store;
#[cfg(test)]
mod tests;

use atem_client::encoding::Hash32;
use axum::{
    http::{header::CACHE_CONTROL, HeaderMap, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub(crate) const VERSION: u64 = 1;
/// A host's request body, and every manager request but a commit or a grant upload.
pub(crate) const MAX_REQUEST: usize = 256 << 10;
const MAX_DETAIL: usize = 256;

/// Every refusal of the credentials routes: `{"error": code, "detail"?: words}`.
#[derive(Debug)]
pub(crate) struct Refusal {
    status: StatusCode,
    code: &'static str,
    detail: Option<String>,
    retry_after: Option<u64>,
}

impl Refusal {
    fn new(status: StatusCode, code: &'static str) -> Self {
        Self { status, code, detail: None, retry_after: None }
    }

    /// Plain words only: printable, no control or format characters, at most 256 bytes.
    fn detail(mut self, words: impl AsRef<str>) -> Self {
        let mut text = String::new();
        for c in words.as_ref().chars().filter(|c| !c.is_control() && !is_format(*c)) {
            if text.len() + c.len_utf8() > MAX_DETAIL {
                break;
            }
            text.push(c);
        }
        self.detail = Some(text);
        self
    }

    pub(crate) fn invalid(words: impl AsRef<str>) -> Self {
        Self::new(StatusCode::BAD_REQUEST, "invalid_request").detail(words)
    }

    pub(crate) fn unauthorized() -> Self {
        Self::new(StatusCode::UNAUTHORIZED, "unauthorized")
    }

    pub(crate) fn forbidden(words: impl AsRef<str>) -> Self {
        Self::new(StatusCode::FORBIDDEN, "forbidden").detail(words)
    }

    pub(crate) fn not_found() -> Self {
        Self::new(StatusCode::NOT_FOUND, "not_found")
    }

    pub(crate) fn conflict(words: impl AsRef<str>) -> Self {
        Self::new(StatusCode::CONFLICT, "conflict").detail(words)
    }

    pub(crate) fn too_large() -> Self {
        Self::new(StatusCode::PAYLOAD_TOO_LARGE, "too_large")
    }

    pub(crate) fn rate_limited(retry_after: u64) -> Self {
        Self { retry_after: Some(retry_after.max(1)), ..Self::new(StatusCode::TOO_MANY_REQUESTS, "rate_limited") }
    }

    pub(crate) fn unavailable() -> Self {
        Self::new(StatusCode::SERVICE_UNAVAILABLE, "unavailable")
    }

    /// A statement the shared core refused: its class and reason.
    pub(crate) fn rejected(what: &str, refusal: &atem_client::credentials::Refusal) -> Self {
        Self::new(StatusCode::UNPROCESSABLE_ENTITY, "rejected")
            .detail(format!("{what}: {}: {}", refusal.code(), refusal.reason))
    }

    #[cfg(test)]
    pub(crate) fn parts(&self) -> (StatusCode, &'static str, Option<&str>) {
        (self.status, self.code, self.detail.as_deref())
    }
}

/// Unicode's format characters that can reorder or hide text in a terminal.
fn is_format(c: char) -> bool {
    matches!(c, '\u{00ad}' | '\u{061c}' | '\u{180e}' | '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}'
        | '\u{2060}'..='\u{2064}' | '\u{2066}'..='\u{206f}' | '\u{feff}' | '\u{fff9}'..='\u{fffb}')
}

impl IntoResponse for Refusal {
    fn into_response(self) -> Response {
        let mut body = json!({"error": self.code});
        if let Some(detail) = self.detail {
            body["detail"] = json!(detail);
        }
        let mut response = (self.status, Json(body)).into_response();
        response.headers_mut().insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
        if let Some(wait) = self.retry_after {
            response.headers_mut().insert("retry-after", HeaderValue::from(wait));
        }
        response
    }
}

pub(crate) fn answer(body: Value) -> Response {
    let mut response = Json(body).into_response();
    response.headers_mut().insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

/// A statement as the wire carries it: the exact bytes and `r ‖ s`, standard base64.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SignedWire {
    pub statement: String,
    pub signature: String,
}

impl SignedWire {
    pub(crate) fn of(statement: &[u8], signature: &[u8]) -> Self {
        Self { statement: STANDARD.encode(statement), signature: STANDARD.encode(signature) }
    }

    pub(crate) fn decode(&self) -> Result<(Vec<u8>, Vec<u8>), &'static str> {
        Ok((base64(&self.statement)?, base64(&self.signature)?))
    }
}

/// A grant statement with its sealed key.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct GrantWire {
    pub signed: SignedWire,
    pub encapped_key: String,
    pub ciphertext: String,
}

/// A row with its display name's `c1.` text and, where served, its value's.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct RowWire {
    pub row: SignedWire,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    pub name: String,
}

/// RFC 4648 standard base64 with canonical padding.
pub(crate) fn base64(text: &str) -> Result<Vec<u8>, &'static str> {
    STANDARD.decode(text).map_err(|_| "a field that isn't standard base64")
}

/// 64 lowercase hex characters (an hmac on the wire).
pub(crate) fn hmac_ok(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub(crate) fn hmac(text: &str) -> Option<[u8; 32]> {
    hmac_ok(text).then(|| Hash32::from_hex(text).ok().map(|h| h.0)).flatten()
}

pub(crate) fn hex(bytes: &[u8]) -> String {
    atem_client::encoding::hex(bytes)
}

/// A strict JSON body (the core's reader: a duplicate key at any depth refused).
pub(crate) fn strict(bytes: &[u8], max: usize) -> Result<Value, Refusal> {
    atem_client::canonical::StrictValue::parse(bytes, max)
        .map(|v| v.into_value())
        .map_err(|_| Refusal::invalid("not strict JSON"))
}

/// `application/json`, any case, parameters allowed.
pub(crate) fn json_body(headers: &HeaderMap) -> Result<(), Refusal> {
    let media = headers
        .get(axum::http::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.split(';').next())
        .map(str::trim)
        .unwrap_or("");
    if media.eq_ignore_ascii_case("application/json") {
        Ok(())
    } else {
        Err(Refusal::invalid("a body that isn't application/json"))
    }
}

/// A body of at most `max` bytes: 413 past it, 400 when it doesn't arrive whole.
pub(crate) async fn body(body: axum::body::Body, max: usize) -> Result<Vec<u8>, Refusal> {
    use futures_util::StreamExt;
    let mut stream = body.into_data_stream();
    let mut bytes = Vec::new();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|_| Refusal::invalid("a body that didn't arrive whole"))?;
        if bytes.len() + chunk.len() > max {
            return Err(Refusal::too_large());
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

/// A fetch-log entry is kept a year after its last fetch.
pub(crate) const FETCH_LOG_DAYS: i64 = 365;

pub(crate) async fn collect_fetch_log(pool: &sqlx::PgPool, now_ms: i64) -> Result<(), sqlx::Error> {
    sqlx::query("DELETE FROM cred_fetch_log WHERE last_at <= $1")
        .bind(now_ms - FETCH_LOG_DAYS * 24 * 60 * 60 * 1000)
        .execute(pool)
        .await
        .map(|_| ())
}

pub(crate) fn db(error: sqlx::Error) -> Refusal {
    tracing::error!("credentials store: {}", error);
    Refusal::unavailable()
}
