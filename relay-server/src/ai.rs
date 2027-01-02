//! The Station's own AI: one address, key and model for whatever the Station
//! asks an AI, in the OpenAI chat completions format. Unset, those features
//! answer that they aren't set up.
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

use reqwest::Url;
use serde_json::{json, Value};

/// Of a whole answer to a message. The apps wait 30 seconds.
const TIMEOUT: Duration = Duration::from_secs(25);
/// Per account and UTC day on each replica: any signed-in account can ask, and
/// the Station's operator pays.
const DAILY_LIMIT: u32 = 200;
/// Of the check before a task is sent. Its sender waits for it, 10 seconds at most.
const CHECK_TIMEOUT: Duration = Duration::from_secs(9);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AiError {
    /// The account used up its day.
    Limited,
    /// It refused, or its answer was cut off or empty.
    NoAnswer,
    Unavailable,
}

/// The UTC day being counted and what each account used in it.
#[derive(Default)]
pub struct Daily(Mutex<(i64, HashMap<String, u32>)>);

impl Daily {
    pub fn admit(&self, account: &str, limit: u32) -> bool {
        self.admit_on(chrono::Utc::now().timestamp().div_euclid(86_400), account, limit)
    }

    fn admit_on(&self, day: i64, account: &str, limit: u32) -> bool {
        let mut used = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if used.0 != day {
            *used = (day, HashMap::new());
        }
        let count = used.1.entry(account.to_owned()).or_default();
        *count += 1;
        *count <= limit
    }
}

pub struct StationAi {
    http: reqwest::Client,
    completions: Url,
    key: String,
    model: String,
    effort: Option<String>,
    used: Daily,
    /// The checks have a count of their own.
    checked: Daily,
}

/// An answer as it comes.
pub struct Answering {
    response: reqwest::Response,
    read: Vec<u8>,
}

impl Answering {
    /// The next event's `choices[0]`, or `None` after the last one.
    pub async fn next(&mut self) -> Result<Option<Value>, AiError> {
        loop {
            if let Some(end) = self.read.iter().position(|b| *b == b'\n') {
                let line: Vec<u8> = self.read.drain(..=end).collect();
                let event = line.strip_prefix(b"data:").and_then(|event| serde_json::from_slice::<Value>(event).ok());
                if let Some(choice) = event.and_then(|mut event| event.pointer_mut("/choices/0").map(Value::take)) {
                    return Ok(Some(choice));
                }
                continue;
            }
            match self.response.chunk().await.map_err(failed)? {
                Some(part) => self.read.extend_from_slice(&part),
                None if self.read.is_empty() => return Ok(None),
                None => self.read.push(b'\n'),
            }
        }
    }
}

fn failed(e: reqwest::Error) -> AiError {
    tracing::warn!("Station AI didn't answer: {}", if e.is_timeout() { "timed out" } else { "no connection" });
    AiError::Unavailable
}

pub fn setting(name: &str) -> Option<String> {
    std::env::var(name).ok().map(|v| v.trim().to_owned()).filter(|v| !v.is_empty())
}

impl StationAi {
    pub fn from_env() -> Option<Arc<Self>> {
        let (base, key, model) = (setting("STATION_AI_BASE_URL"), setting("STATION_AI_KEY"), setting("STATION_AI_MODEL"));
        if base.is_none() && key.is_none() && model.is_none() {
            return None;
        }
        let ai = match (base, key, model) {
            (Some(base), Some(key), Some(model)) => Self::new(&base, key, model, setting("STATION_AI_MODEL_REASONING_EFFORT")),
            _ => Err("STATION_AI_BASE_URL, STATION_AI_KEY and STATION_AI_MODEL go together"),
        };
        match ai {
            Ok(ai) => {
                tracing::info!("Station AI is on, model {}", ai.model);
                Some(Arc::new(ai))
            }
            Err(reason) => {
                tracing::error!("Station AI is off: {reason}");
                None
            }
        }
    }

    pub(crate) fn new(base: &str, key: String, model: String, effort: Option<String>) -> Result<Self, &'static str> {
        let completions = Url::parse(&format!("{}/chat/completions", base.trim_end_matches('/')))
            .map_err(|_| "STATION_AI_BASE_URL is not an address")?;
        let local = matches!(completions.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
        if completions.scheme() != "https" && !(local && completions.scheme() == "http") {
            return Err("STATION_AI_BASE_URL must start with https://");
        }
        if !key.bytes().all(|b| b.is_ascii_graphic()) {
            return Err("STATION_AI_KEY has characters a key can't have");
        }
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(5))
            .build()
            .map_err(|_| "its HTTP client can't start")?;
        Ok(Self { http, completions, key, model, effort, used: Daily::default(), checked: Daily::default() })
    }

    /// `messages` and whatever else the request says are never logged or kept. `limit` is for the whole answer.
    pub async fn stream(&self, mut body: Value, limit: Duration) -> Result<Answering, AiError> {
        body["model"] = json!(self.model);
        // Some addresses answer only this way.
        body["stream"] = json!(true);
        if let (Some(effort), None) = (&self.effort, body.get("reasoning_effort")) {
            body["reasoning_effort"] = json!(effort);
        }
        let response = self.http.post(self.completions.clone()).bearer_auth(&self.key).timeout(limit).json(&body).send().await.map_err(failed)?;
        if !response.status().is_success() {
            tracing::warn!("Station AI answered {}", response.status());
            return Err(AiError::Unavailable);
        }
        Ok(Answering { response, read: Vec::new() })
    }

    /// `system` says what to do with `text`. Neither is logged or kept.
    pub async fn answer(&self, account: &str, system: &str, text: &str) -> Result<String, AiError> {
        if !self.used.admit(account, DAILY_LIMIT) {
            return Err(AiError::Limited);
        }
        self.whole(json!({}), system, text, TIMEOUT).await
    }

    /// As `answer`, for someone who waits to go on: quick rather than thorough.
    pub async fn check(&self, account: &str, system: &str, text: &str) -> Result<String, AiError> {
        if !self.checked.admit(account, DAILY_LIMIT) {
            return Err(AiError::Limited);
        }
        let body = if self.effort.is_some() { json!({"reasoning_effort": "low"}) } else { json!({}) };
        self.whole(body, system, text, CHECK_TIMEOUT).await
    }

    async fn whole(&self, mut body: Value, system: &str, text: &str, limit: Duration) -> Result<String, AiError> {
        body["messages"] = json!([{"role": "system", "content": system}, {"role": "user", "content": text}]);
        let mut answering = self.stream(body, limit).await?;
        let (mut answer, mut end) = (String::new(), None);
        while let Some(choice) = answering.next().await? {
            answer += choice["delta"]["content"].as_str().unwrap_or_default();
            end = choice["finish_reason"].as_str().map(str::to_owned).or(end);
        }
        let answer = answer.trim();
        if end.as_deref() != Some("stop") || answer.is_empty() {
            tracing::warn!("Station AI stopped without an answer: {}", end.unwrap_or_default());
            return Err(AiError::NoAnswer);
        }
        Ok(answer.to_owned())
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use axum::{http::{HeaderMap, StatusCode}, routing::post, Json, Router};

    pub(crate) type Asked = Arc<Mutex<Vec<(HeaderMap, Value)>>>;

    /// A made-up AI on this machine that always answers `reply`.
    pub(crate) async fn fake(status: StatusCode, reply: String) -> (Arc<StationAi>, Asked) {
        let asked = Asked::default();
        let seen = asked.clone();
        let app = Router::new().route("/gateway/v1/chat/completions", post(move |headers: HeaderMap, Json(body): Json<Value>| async move {
            seen.lock().unwrap().push((headers, body));
            (status, reply)
        }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}/gateway/v1/", listener.local_addr().unwrap());
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        (Arc::new(StationAi::new(&base, "test-key".into(), "test-model".into(), Some("medium".into())).unwrap()), asked)
    }

    /// `text` in two parts, then why it ended.
    pub(crate) fn streams(text: &str, end: &str) -> String {
        let (first, rest) = text.split_at(text.len() / 2);
        let part = |delta: Value, end: Value| format!("data: {}\n\n", json!({"choices": [{"index": 0, "delta": delta, "finish_reason": end}]}));
        part(json!({"role": "assistant", "content": first}), Value::Null)
            + &part(json!({"content": rest}), Value::Null)
            + &part(json!({}), json!(end))
            + "data: {\"choices\":[],\"usage\":{\"total_tokens\":9}}\n\ndata: [DONE]\n\n"
    }

    pub(crate) fn says(text: &str) -> String {
        streams(text, "stop")
    }

    #[tokio::test]
    async fn it_sends_the_text_apart_from_the_instructions_and_returns_the_whole_answer() {
        let (ai, asked) = fake(StatusCode::OK, says("  Yes, please.\n")).await;
        assert_eq!(ai.answer("one", "Answer it.", "Shall I?").await, Ok("Yes, please.".into()));
        let (headers, body) = asked.lock().unwrap().remove(0);
        assert_eq!(headers["authorization"], "Bearer test-key");
        assert_eq!(body, json!({"model": "test-model", "stream": true, "reasoning_effort": "medium",
            "messages": [{"role": "system", "content": "Answer it."}, {"role": "user", "content": "Shall I?"}]}));
    }

    #[tokio::test]
    async fn a_refusal_a_cut_off_answer_and_an_empty_one_are_no_answer() {
        let broken = says("Yes, and").split("\n\n").next().unwrap().to_owned();
        for reply in [streams("Yes, and", "content_filter"), streams("Yes, and", "length"), says("  "), broken, String::new()] {
            let (ai, _) = fake(StatusCode::OK, reply).await;
            assert_eq!(ai.answer("one", "", "Shall I?").await, Err(AiError::NoAnswer));
        }
    }

    #[tokio::test]
    async fn an_error_from_the_ai_is_not_an_answer() {
        let (ai, _) = fake(StatusCode::UNAUTHORIZED, "{}".into()).await;
        assert_eq!(ai.answer("one", "", "Shall I?").await, Err(AiError::Unavailable));
    }

    #[tokio::test]
    async fn each_account_has_its_own_day() {
        let (ai, asked) = fake(StatusCode::OK, says("Yes.")).await;
        for _ in 0..DAILY_LIMIT {
            assert!(ai.used.admit_on(5, "one", DAILY_LIMIT));
        }
        assert!(!ai.used.admit_on(5, "one", DAILY_LIMIT));
        assert!(ai.used.admit_on(5, "two", DAILY_LIMIT));
        assert!(ai.used.admit_on(6, "one", DAILY_LIMIT));
        let today = chrono::Utc::now().timestamp().div_euclid(86_400);
        *ai.used.0.lock().unwrap() = (today, HashMap::from([("one".to_owned(), DAILY_LIMIT)]));
        assert_eq!(ai.answer("one", "", "Shall I?").await, Err(AiError::Limited));
        assert!(asked.lock().unwrap().is_empty());
        assert_eq!(ai.check("one", "", "Fix it.").await, Ok("Yes.".into()), "checks are counted apart");
        *ai.checked.0.lock().unwrap() = (today, HashMap::from([("one".to_owned(), DAILY_LIMIT)]));
        assert_eq!(ai.check("one", "", "Fix it.").await, Err(AiError::Limited));
    }

    #[tokio::test]
    async fn a_check_thinks_less_where_the_ai_has_a_setting_for_it() {
        let (ai, asked) = fake(StatusCode::OK, says("Yes.")).await;
        ai.check("one", "", "Fix it.").await.unwrap();
        assert_eq!(asked.lock().unwrap().remove(0).1["reasoning_effort"], "low");
        let plain = StationAi::new(ai.completions.as_str().trim_end_matches("/chat/completions"), "test-key".into(), "test-model".into(), None).unwrap();
        plain.check("one", "", "Fix it.").await.unwrap();
        assert_eq!(asked.lock().unwrap().remove(0).1.get("reasoning_effort"), None);
    }

    #[test]
    fn the_address_must_be_encrypted_unless_it_is_this_machine() {
        let ai = |base: &str, key: &str| StationAi::new(base, key.into(), "m".into(), None).map(|ai| ai.completions.to_string());
        assert_eq!(ai("https://ai.example/v1/", "k").unwrap(), "https://ai.example/v1/chat/completions");
        assert_eq!(ai("https://ai.example/openai/v1", "k").unwrap(), "https://ai.example/openai/v1/chat/completions");
        assert!(ai("http://localhost:4000", "k").is_ok());
        for (base, key) in [("http://ai.example", "k"), ("ai.example", "k"), ("ftp://ai.example", "k"), ("https://ai.example", "a b")] {
            assert!(ai(base, key).is_err(), "{base}");
        }
    }
}
