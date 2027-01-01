//! Made-up Agora, AI and app on this machine. Each AI answer is one entry of
//! its script; the last one repeats.
use std::{
    collections::HashMap,
    io::Write,
    sync::{Mutex, MutexGuard},
};

use super::{store::InMemoryTalkStore, *};
use crate::{
    account_store::{AccountStore, InMemoryAccountStore},
    knowledge_store::KnowledgeStore,
    relay::tests::{next_client_json_raw as next, send_json, spawn_relay, TestSocket},
    vault_store::VaultStore,
};
use axum::{body::Body, extract::Path, routing::post, Router};
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as ClientMessage};

const APP_ID: &str = "0123456789abcdef0123456789abcdef";
const CERTIFICATE: &str = "abcdef0123456789abcdef0123456789";
/// In an AI's answer: what comes after it waits for `Cloud::go_on`.
const LATER: &str = "<later>";

pub(crate) mod drawing;
pub(crate) mod room;

#[derive(Default)]
struct Seen {
    /// What Agora was asked, with the voice it was about.
    agora: Vec<(String, Value)>,
    /// The project and the login of each of these requests.
    signed: Vec<(String, String)>,
    joined: usize,
    ai: Vec<Value>,
}

/// The servers a Station talks to.
#[derive(Clone, Default)]
pub(crate) struct Cloud {
    seen: Arc<Mutex<Seen>>,
    script: Arc<Mutex<Vec<String>>>,
    /// By what is asked, for a `join` also with its uid.
    refusals: Arc<Mutex<HashMap<&'static str, (StatusCode, Value)>>>,
    go_on: Arc<tokio::sync::Notify>,
    agora: String,
    ai: String,
}

impl Cloud {
    pub(crate) async fn new(script: Vec<String>) -> Self {
        let mut cloud = Self { script: Arc::new(Mutex::new(script)), ..Default::default() };
        let serve = |app: Router| async move {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = format!("http://{}", listener.local_addr().unwrap());
            tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
            address
        };
        let agora = cloud.clone();
        let asked = move |app: String, what: String, voice: String, headers: HeaderMap, body: String| {
            let agora = agora.clone();
            async move {
                let body: Value = serde_json::from_str(&body).unwrap_or_default();
                let uid = format!("{what} {}", body["properties"]["agent_rtc_uid"].as_str().unwrap_or_default());
                let mut seen = agora.seen();
                seen.agora.push((what.clone(), body));
                seen.signed.push((app, headers["authorization"].to_str().unwrap().to_owned()));
                seen.joined += usize::from(what == "join");
                let joined = seen.joined;
                drop(seen);
                let refusals = agora.refusals.lock().unwrap();
                match refusals.get(what.split(' ').next().unwrap()).or(refusals.get(&*uid)) {
                    Some((status, body)) => (*status, Json(body.clone())),
                    None => (StatusCode::OK, Json(json!({"agent_id": if voice.is_empty() { format!("voice{joined}") } else { voice }}))),
                }
            }
        };
        let join = asked.clone();
        cloud.agora = serve(Router::new()
            .route("/:app/join", post(move |Path(app): Path<String>, headers: HeaderMap, body: String| join(app, "join".into(), String::new(), headers, body)))
            .route("/:app/agents/:voice/:what", post(move |Path((app, voice, what)): Path<(String, String, String)>, headers: HeaderMap, body: String| {
                asked(app, format!("{what} {voice}"), voice, headers, body)
            }))).await;
        let ai = cloud.clone();
        cloud.ai = serve(Router::new().route("/chat/completions", post(move |Json(body): Json<Value>| async move {
            ai.seen().ai.push(body);
            let mut reply = {
                let mut script = ai.script.lock().unwrap();
                if script.len() > 1 { script.remove(0) } else { script[0].clone() }
            };
            if let Some((millis, rest)) = reply.strip_prefix("later ").and_then(|rest| rest.split_once(' ')) {
                tokio::time::sleep(Duration::from_millis(millis.parse().unwrap())).await;
                reply = rest.to_owned();
            }
            if reply == "down" { return (StatusCode::INTERNAL_SERVER_ERROR, Body::from("secret words")); }
            // Cut anywhere, as a network does.
            let parts: Vec<_> = reply.split(LATER).enumerate()
                .flat_map(|(at, part)| part.as_bytes().chunks(11).enumerate().map(|(n, bytes)| (at > 0 && n == 0, bytes.to_vec())).collect::<Vec<_>>()).collect();
            let go_on = ai.go_on.clone();
            let parts = stream::iter(parts).then(move |(waits, part)| {
                let go_on = go_on.clone();
                async move {
                    if waits { go_on.notified().await; }
                    Ok::<_, Infallible>(part)
                }
            });
            (StatusCode::OK, Body::from_stream(parts))
        }))).await;
        cloud
    }

    fn seen(&self) -> MutexGuard<'_, Seen> {
        self.seen.lock().unwrap()
    }

    /// What Agora was asked so far, and forgets it.
    fn asked(&self) -> Vec<(String, Value)> {
        std::mem::take(&mut self.seen().agora)
    }

    /// What the AI was asked so far, and forgets it.
    fn asked_ai(&self) -> Vec<Value> {
        std::mem::take(&mut self.seen().ai)
    }

    fn refuse(&self, what: &'static str, status: StatusCode, body: Value) {
        self.refusals.lock().unwrap().insert(what, (status, body));
    }

    pub(crate) async fn until_asked(&self, what: &str) {
        for _ in 0..200 {
            if self.seen().agora.iter().any(|(asked, _)| asked == what) { return; }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("Agora was never asked: {what}; {:?}", self.seen().agora);
    }

    pub(crate) fn talks(&self, store: Arc<dyn TalkStore>) -> Talks {
        let ai = StationAi::new(&self.ai, "ai-key".into(), "test-model".into(), None).unwrap();
        Talks::new(Arc::new(ai), store, &self.agora, APP_ID.into(), CERTIFICATE.into(), "https://station.test").unwrap()
    }

    /// They don't wait long for an app to come back.
    pub(crate) fn impatient_talks(&self, store: Arc<dyn TalkStore>) -> Talks {
        let mut talks = self.talks(store);
        talks.waits.gone = Duration::from_millis(300);
        talks
    }

    /// The token the latest voice has for the Station.
    pub(crate) fn token(&self) -> String {
        let seen = self.seen();
        let (_, join) = seen.agora.iter().rev().find(|(what, _)| what == "join").expect("a voice");
        join["properties"]["llm"]["api_key"].as_str().unwrap().to_owned()
    }
}

pub(crate) fn accounts(knowledge: Arc<dyn KnowledgeStore>, vault: Arc<dyn VaultStore>) -> Arc<dyn AccountStore> {
    Arc::new(InMemoryAccountStore::with_verifier(knowledge, vault, Arc::new(crate::remote_api::message_ai::tests::Verifier)))
}

/// One Station. `ws` is where `spawn_relay` serves it.
struct Station {
    state: AppState,
    ws: String,
}

async fn station(talks: Option<Talks>) -> Station {
    let mut state = crate::tests::test_state();
    state.accounts = accounts(state.knowledge.clone(), state.vault.clone());
    if let Some(talks) = talks {
        state.relay.configure_talks(Arc::new(talks));
    }
    let (ws, _) = spawn_relay(state.clone()).await;
    Station { state, ws }
}

async fn with(cloud: &Cloud, change: impl FnOnce(&mut Waits)) -> Station {
    let mut talks = cloud.talks(Arc::new(InMemoryTalkStore::default()));
    change(&mut talks.waits);
    station(Some(talks)).await
}

pub(crate) async fn open(ws: &str, account: &str) -> TestSocket {
    let mut request = ws.replace("/ws", "/api/remote/v1/talk").into_client_request().unwrap();
    if !account.is_empty() {
        request.headers_mut().insert("authorization", format!("Bearer {account}").parse().unwrap());
    }
    tokio_tungstenite::connect_async(request).await.unwrap().0
}

fn hello() -> Value {
    json!({"op": "start", "about": "Two tests fail.", "agent": "Claude", "chat": "Portal", "language": "en-US"})
}

/// A started talk and what the app was told.
pub(crate) async fn start(ws: &str, account: &str) -> (TestSocket, Value) {
    let mut app = open(ws, account).await;
    send_json(&mut app, hello()).await;
    let started = next(&mut app).await;
    assert_eq!(started["op"], "started", "{started}");
    (app, started)
}

async fn is_over(app: &mut TestSocket) {
    let end = tokio::time::timeout(Duration::from_secs(3), app.next()).await.expect("the socket stays open");
    assert!(matches!(end, None | Some(Ok(ClientMessage::Close(_))) | Some(Err(_))), "{end:?}");
}

async fn post_as_agora(ws: &str, token: &str, messages: Value) -> reqwest::Response {
    reqwest::Client::new().post(ws.replace("ws://", "http://").replace("/ws", "/api/talk/v1/chat/completions"))
        .bearer_auth(token).json(&json!({"model": "", "stream": true, "messages": messages})).send().await.unwrap()
}

/// Agora's request for an answer: its status, the words and why they ended.
pub(crate) async fn answer(ws: &str, token: &str, messages: Value) -> (StatusCode, String, Vec<String>) {
    let response = post_as_agora(ws, token, messages).await;
    let status = response.status();
    let body = response.text().await.unwrap();
    let events: Vec<_> = body.lines().filter_map(|line| line.strip_prefix("data: ")).map(str::to_owned).collect();
    let (mut words, mut ends) = (String::new(), vec![]);
    for event in &events {
        let Ok(event) = serde_json::from_str::<Value>(event) else { ends.push(event.clone()); continue };
        words += event["choices"][0]["delta"]["content"].as_str().unwrap_or_default();
        ends.extend(event["choices"][0]["finish_reason"].as_str().map(str::to_owned));
    }
    (status, words, ends)
}

pub(crate) fn user(text: &str) -> Value {
    json!([{"role": "user", "content": text, "turn_id": 3, "timestamp": 1_798_000_000_000u64}])
}

fn part(delta: Value, end: Option<&str>) -> String {
    format!("data: {}\n\n", json!({"choices": [{"index": 0, "delta": delta, "finish_reason": end}]}))
}

pub(crate) fn says(text: &str) -> String {
    crate::ai::tests::says(text)
}

/// The AI says `text`, then calls a tool whose arguments come in two parts.
pub(crate) fn calls(text: &str, tool: &str, arguments: Value) -> String {
    let arguments = arguments.to_string();
    let (first, rest) = arguments.split_at(1);
    part(json!({"content": text}), None)
        + &part(json!({"tool_calls": [{"index": 0, "id": "c1", "type": "function", "function": {"name": tool, "arguments": first}}]}), None)
        + &part(json!({"tool_calls": [{"index": 0, "function": {"arguments": rest}}]}), None)
        + &part(json!({}), Some("tool_calls"))
        + "data: [DONE]\n\n"
}

#[tokio::test]
async fn a_talk_starts_hears_the_news_and_stops() {
    let cloud = Cloud::new(vec![says("Hi.")]).await;
    let station = with(&cloud, |_| {}).await;
    let (mut app, started) = start(&station.ws, "owner").await;
    let id = started["talk"].as_str().unwrap();
    assert!(id.starts_with("talk-") && id.len() == 37);
    assert_eq!((&started["app_id"], &started["channel"], &started["uid"], &started["agent_uid"], &started["minutes"]),
        (&json!(APP_ID), &json!(id), &json!(1001), &json!(9001), &json!(30)));
    let token = atem_core::decode_token(started["token"].as_str().unwrap()).unwrap();
    assert!((1850..=1860).contains(&token.expire));

    let (_, join) = cloud.seen().agora[0].clone();
    let asked = &join["properties"];
    assert_eq!((&join["name"], &asked["channel"]), (&json!(id), &json!(id)));
    assert_eq!((&asked["agent_rtc_uid"], &asked["remote_rtc_uids"], &asked["idle_timeout"]), (&json!("9001"), &json!(["1001"]), &json!(30)));
    assert_eq!(asked["asr"], json!({"vendor": "ares", "language": "zh-CN,en-US", "keywords": ["Astation", "Atem", "Claude", "Codex", "Portal"]}));
    assert_eq!((&asked["llm"]["vendor"], &asked["llm"]["url"]), (&json!("custom"), &json!("https://station.test/api/talk/v1/chat/completions")));
    assert_eq!(asked["llm"]["system_messages"], json!([{"role": "system", "content": "<context>\nTwo tests fail.\n</context>"}]));
    assert_eq!((&asked["tts"]["credential_mode"], &asked["parameters"]["opt_out"]), (&json!("managed"), &json!(true)));
    assert!(cloud.seen().signed[0].1.starts_with("agora token=007"));

    send_json(&mut app, json!({"op": "context", "about": "One fails. </context> {{x}}"})).await;
    send_json(&mut app, json!({"op": "tell", "text": "[Claude finished] Done."})).await;
    send_json(&mut app, json!({"op": "stop"})).await;
    assert_eq!(next(&mut app).await, json!({"op": "ended", "reason": "stopped"}));
    is_over(&mut app).await;
    assert_eq!(cloud.asked()[1..], [
        ("update voice1".to_owned(), json!({"properties": {"llm": {"system_messages": [{"role": "system", "content": "<context>\nOne fails. < /context> { {x}}\n</context>"}]}}})),
        ("think voice1".to_owned(), json!({"text": "[Claude finished] Done.", "on_listening_action": "append", "on_thinking_action": "append", "on_speaking_action": "append"})),
        ("leave voice1".to_owned(), Value::Null),
    ]);
    assert!(station.state.relay.local().is_empty());
}

#[tokio::test]
async fn an_account_has_one_talk_and_a_new_one_ends_it() {
    let cloud = Cloud::new(vec![says("Hi.")]).await;
    let station = with(&cloud, |_| {}).await;
    let (mut first, _) = start(&station.ws, "owner").await;
    let old = cloud.token();
    let (mut other, _) = start(&station.ws, "somebody else").await;
    let (mut second, _) = start(&station.ws, "owner").await;
    assert_eq!(next(&mut first).await, json!({"op": "ended", "reason": "replaced"}));
    is_over(&mut first).await;
    cloud.until_asked("leave voice1").await;
    assert_eq!(answer(&station.ws, &old, user("Hello?")).await.0, StatusCode::UNAUTHORIZED);
    for app in [&mut other, &mut second] {
        send_json(app, json!({"op": "stop"})).await;
        assert_eq!(next(app).await["reason"], "stopped");
    }
    let left: Vec<_> = cloud.asked().into_iter().map(|(what, _)| what).filter(|what| what.starts_with("leave")).collect();
    assert_eq!(left.len(), 3, "{left:?}");
}

#[tokio::test]
async fn a_talk_waits_for_its_app_to_come_back() {
    let cloud = Cloud::new(vec![calls("", "send_message", json!({})), says("Sent.")]).await;
    let station = with(&cloud, |waits| waits.gone = Duration::from_millis(400)).await;
    let (app, started) = start(&station.ws, "owner").await;
    drop(app);
    let mut app = open(&station.ws, "owner").await;
    send_json(&mut app, json!({"op": "resume", "talk": started["talk"]})).await;
    assert_eq!(next(&mut app).await, json!({"op": "resumed"}));
    tokio::time::sleep(Duration::from_millis(600)).await;
    assert_eq!(cloud.seen().agora.len(), 1, "the voice stays");

    let (token, ws) = (cloud.token(), station.ws.clone());
    let asked = tokio::spawn(async move { answer(&ws, &token, user("Yes, send it.")).await.1 });
    let call = next(&mut app).await;
    assert_eq!(call["tool"], "send_message");
    send_json(&mut app, json!({"op": "result", "call": call["call"], "result": {"sent": true}})).await;
    assert_eq!(asked.await.unwrap(), "Sent.");

    drop(app);
    cloud.until_asked("leave voice1").await;
    let mut late = open(&station.ws, "owner").await;
    send_json(&mut late, json!({"op": "resume", "talk": started["talk"]})).await;
    assert_eq!(next(&mut late).await, json!({"op": "ended", "reason": "lost"}));
    is_over(&mut late).await;
}

#[tokio::test]
async fn only_its_account_can_resume_a_talk() {
    let cloud = Cloud::new(vec![says("Hi.")]).await;
    let station = with(&cloud, |_| {}).await;
    let (mut app, started) = start(&station.ws, "owner").await;
    for (account, talk) in [("somebody else", &started["talk"]), ("owner", &json!("talk-1"))] {
        let mut other = open(&station.ws, account).await;
        send_json(&mut other, json!({"op": "resume", "talk": talk})).await;
        assert_eq!(next(&mut other).await, json!({"op": "ended", "reason": "lost"}));
    }
    send_json(&mut app, json!({"op": "stop"})).await;
    assert_eq!(next(&mut app).await["reason"], "stopped");
}

#[tokio::test]
async fn a_talk_ends_on_time_or_when_nobody_says_anything() {
    let cloud = Cloud::new(vec![says("Hi.")]).await;
    let station_ = with(&cloud, |waits| waits.talk = Duration::from_secs(1)).await;
    let (mut app, _) = start(&station_.ws, "owner").await;
    assert_eq!(next(&mut app).await, json!({"op": "ended", "reason": "time_limit"}));
    cloud.until_asked("leave voice1").await;

    let station_ = with(&cloud, |waits| waits.quiet = Duration::from_millis(500)).await;
    let (mut app, _) = start(&station_.ws, "owner").await;
    let begun = Instant::now();
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(answer(&station_.ws, &cloud.token(), user("Hello.")).await.1, "Hi.");
    assert_eq!(next(&mut app).await, json!({"op": "ended", "reason": "quiet"}));
    assert!(begun.elapsed() >= Duration::from_millis(800), "{:?}", begun.elapsed());
    cloud.until_asked("leave voice2").await;
}

#[tokio::test]
async fn an_account_has_so_many_talks_a_day() {
    assert_eq!(daily(None), Ok(DAILY_TALKS));
    assert_eq!(daily(Some("100".into())), Ok(100));
    assert!(["0", "-1", "many"].iter().all(|wrong| daily(Some(wrong.to_string())).is_err()));
    let cloud = Cloud::new(vec![says("Hi.")]).await;
    let talks = Talks { daily: 100, ..cloud.talks(Arc::new(InMemoryTalkStore::default())) };
    let (who, today) = (talks.who("owner"), now() / 86_400);
    talks.store.count(&who, today, 99).await.unwrap();
    talks.store.count(&who, today - 1, 100).await.unwrap();
    let station = station(Some(talks)).await;
    let (_app, _) = start(&station.ws, "owner").await;
    let mut more = open(&station.ws, "owner").await;
    send_json(&mut more, hello()).await;
    assert_eq!(next(&mut more).await, json!({"op": "error", "code": "talk_daily_limit"}));
    is_over(&mut more).await;
    assert_eq!(cloud.seen().agora.len(), 1, "the talk that runs goes on");
    start(&station.ws, "somebody else").await;
}

#[tokio::test]
async fn an_app_hears_why_there_is_no_talk() {
    let off = station(None).await;
    let cloud = Cloud::new(vec![says("Hi.")]).await;
    let on = with(&cloud, |_| {}).await;
    for (station, account, code) in [(&off, "owner", "talk_not_set_up"), (&off, "", "sign_in_required"), (&on, "", "sign_in_required"), (&on, "rejected", "sign_in_required")] {
        let mut app = open(&station.ws, account).await;
        assert_eq!(next(&mut app).await, json!({"op": "error", "code": code}));
        is_over(&mut app).await;
    }
    for (key, value) in [("about", json!("x".repeat(LONGEST + 1))), ("agent", json!("")), ("chat", json!("a\nb")), ("language", json!("en US")), ("op", json!("begin")), ("op", json!("stop"))] {
        let mut start = hello();
        start[key] = value;
        let mut app = open(&on.ws, "owner").await;
        send_json(&mut app, start).await;
        assert_eq!(next(&mut app).await, json!({"op": "error", "code": "bad_request"}), "{key}");
        is_over(&mut app).await;
    }
    assert!(cloud.seen().agora.is_empty());
    assert_eq!(answer(&off.ws, "x.y", user("Hi")).await.0, StatusCode::SERVICE_UNAVAILABLE);
    for (station, set_up) in [(&off, false), (&on, true)] {
        let url = station.ws.replace("ws://", "http://").replace("/ws", "/api/remote/v1/capabilities");
        assert_eq!(reqwest::get(url).await.unwrap().json::<Value>().await.unwrap()["talk"], set_up);
    }
}

#[tokio::test]
async fn only_agoras_token_for_this_talk_gets_answers() {
    let cloud = Cloud::new(vec![says("Hi.")]).await;
    let talks = cloud.talks(Arc::new(InMemoryTalkStore::default()));
    let claims = |talk: &str, account: &str, until: i64| Claims {
        talk: talk.into(), who: talks.who(account), until, language: "en-US".into(), person: None,
    };
    let foreign = Talks::new(talks.ai.clone(), talks.store.clone(), &cloud.agora, APP_ID.into(), "f".repeat(32), "https://station.test").unwrap();
    let old = talks.token(&claims("talk-1", "owner", now() - 1));
    let other_talk = talks.token(&claims("talk-1", "owner", now() + 60));
    let other_key = foreign.token(&claims("talk-1", "owner", now() + 60));
    let station = station(Some(talks)).await;
    let (mut app, started) = start(&station.ws, "owner").await;
    let token = cloud.token();
    let (body, mark) = token.split_once('.').unwrap();
    let read = String::from_utf8(URL_SAFE_NO_PAD.decode(body).unwrap()).unwrap();
    assert!(!read.contains("owner"), "Agora doesn't learn the account: {read}");
    let changed = format!("{}.{mark}", URL_SAFE_NO_PAD.encode(read.replace("en-US", "de-DE")));
    for (name, token) in [("changed", &*changed), ("other key", &other_key), ("other talk", &other_talk), ("old", &old), ("no mark", body), ("empty", ""),
        ("account", "owner"), ("the app's", started["token"].as_str().unwrap())] {
        assert_eq!(answer(&station.ws, token, user("Hi")).await.0, StatusCode::UNAUTHORIZED, "{name}");
    }
    assert!(cloud.seen().ai.is_empty());
    assert_eq!(answer(&station.ws, &token, user("Hi")).await, (StatusCode::OK, "Hi.".into(), vec!["stop".into(), "[DONE]".into()]));
    send_json(&mut app, json!({"op": "stop"})).await;
    assert_eq!(next(&mut app).await["reason"], "stopped");
    assert_eq!(answer(&station.ws, &token, user("Hi")).await.0, StatusCode::UNAUTHORIZED, "ended");
}

/// A tool call from `voice`'s Station to the app on `ws` and back; also run
/// with the two on different replicas.
pub(crate) async fn calls_reach_the_app(cloud: &Cloud, app: &mut TestSocket, voice: &str) {
    let (token, ws) = (cloud.token(), voice.to_owned());
    let mut messages = json!([{"role": "system", "content": "<context>\nTwo tests fail.\n</context>", "turn_id": 0}, {"role": "assistant", "content": "Hi.", "interrupted": true}]);
    messages.as_array_mut().unwrap().extend(user("Let it fix them.").as_array().unwrap().clone());
    let asked = tokio::spawn(async move { answer(&ws, &token, messages).await });
    let call = next(app).await;
    assert_eq!((&call["op"], &call["tool"], &call["arguments"]), (&json!("call"), &json!("show_message"), &json!({"text": "Fix them."})));
    send_json(app, json!({"op": "result", "call": call["call"], "result": {"shown": true}})).await;
    assert_eq!(asked.await.unwrap(), (StatusCode::OK, "Wait. Shall I send it?".into(), vec!["stop".into(), "[DONE]".into()]));

    let sent = cloud.asked_ai();
    assert_eq!(sent.len(), 2);
    let messages = sent[1]["messages"].as_array().unwrap();
    let system = messages[0]["content"].as_str().unwrap();
    assert!(system.starts_with("You are Astation's voice") && system.ends_with("<context>\nTwo tests fail.\n</context>"), "{system}");
    assert_eq!(messages[1..], [
        json!({"role": "assistant", "content": "Hi."}),
        json!({"role": "user", "content": "Let it fix them."}),
        json!({"role": "assistant", "content": "Wait.", "tool_calls": [{"id": "c1", "type": "function", "function": {"name": "show_message", "arguments": "{\"text\":\"Fix them.\"}"}}]}),
        json!({"role": "tool", "tool_call_id": "c1", "content": "{\"shown\":true}"}),
    ]);
    let names: Vec<_> = sent[0]["tools"].as_array().unwrap().iter().map(|tool| tool["function"]["name"].clone()).collect();
    assert_eq!(names, ["show_message", "send_message", "ask_agent", "see_canvas", "draw", "switch_chat", "hang_up"]);
}

pub(crate) fn one_call() -> Vec<String> {
    vec![calls("Wait.", "show_message", json!({"text": "Fix them."})), says("Shall I send it?")]
}

#[tokio::test]
async fn a_tool_call_goes_to_the_app_and_its_result_back_to_the_ai() {
    let cloud = Cloud::new(one_call()).await;
    let station = with(&cloud, |_| {}).await;
    let (mut app, _) = start(&station.ws, "owner").await;
    calls_reach_the_app(&cloud, &mut app, &station.ws).await;
    assert_eq!(station.state.relay.local().len(), 2, "only the app's socket is left, and its chair");
    assert_eq!((station.state.relay.local().count_by_role(), station.state.relay.local().room_count()), ((0, 0), 0));
}

#[tokio::test]
async fn an_app_that_does_not_answer_or_answers_for_another_talk_is_no_answer() {
    let cloud = Cloud::new(vec![calls("", "ask_agent", json!({"question": "Why?"})), says("I can't ask.")]).await;
    let station = with(&cloud, |waits| waits.call = Duration::from_millis(400)).await;
    let (mut other, _) = start(&station.ws, "somebody else").await;
    let (mut app, _) = start(&station.ws, "owner").await;
    let (token, ws) = (cloud.token(), station.ws.clone());
    let asked = tokio::spawn(async move { answer(&ws, &token, user("Ask.")).await.1 });
    let call = next(&mut app).await;
    send_json(&mut other, json!({"op": "result", "call": call["call"], "result": {"asked": true}})).await;
    assert_eq!(asked.await.unwrap(), "I can't ask.");
    assert_eq!(cloud.seen().ai[1]["messages"][3]["content"], "{\"error\":\"no answer\"}");
    // Too late, and nobody waits for it any more.
    send_json(&mut app, json!({"op": "result", "call": call["call"], "result": {"asked": true}})).await;
    send_json(&mut app, json!({"op": "stop"})).await;
    assert_eq!(next(&mut app).await["reason"], "stopped");
}

#[tokio::test]
async fn the_ai_calls_only_our_tools_and_has_to_answer_in_the_end() {
    let twice = calls("", "delete_everything", json!({})).replace("data: [DONE]\n\n", "");
    let cloud = Cloud::new(vec![twice, calls("", "show_message", json!("text")), calls("", "send_message", json!({}))]).await;
    let station = with(&cloud, |_| {}).await;
    let (mut app, _) = start(&station.ws, "owner").await;
    let (token, ws) = (cloud.token(), station.ws.clone());
    let asked = tokio::spawn(async move { answer(&ws, &token, user("Go.")).await });
    for _ in 2..ROUNDS {
        let call = next(&mut app).await;
        assert_eq!(call["tool"], "send_message");
        send_json(&mut app, json!({"op": "result", "call": call["call"], "result": {"error": "no card"}})).await;
    }
    assert_eq!(asked.await.unwrap().1, "");
    assert_eq!(next(&mut app).await, json!({"op": "error", "code": "ai_unavailable"}), "it never said anything");
    let seen = cloud.seen();
    assert_eq!(seen.ai.len(), ROUNDS + 1);
    assert!(seen.ai[..ROUNDS].iter().all(|asked| asked.get("tool_choice").is_none()));
    let last = &seen.ai[ROUNDS];
    assert_eq!(last["tool_choice"], "none");
    let results: Vec<_> = last["messages"].as_array().unwrap().iter().filter(|m| m["role"] == "tool").map(|m| m["content"].as_str().unwrap()).collect();
    assert_eq!(results, ["{\"error\":\"there is no such tool\"}", "{\"error\":\"the arguments are not a JSON object\"}", "{\"error\":\"no card\"}", "{\"error\":\"no card\"}"]);
}

#[tokio::test]
async fn an_answer_goes_on_with_the_chat_the_user_switched_to() {
    let cloud = Cloud::new(vec![calls("One moment.", "switch_chat", json!({"chat": "Atem, Codex on Truck"})), says("It waits for you."),
        calls("", "switch_chat", json!({"chat": "Vox"})), says("Which one?")]).await;
    let station = with(&cloud, |_| {}).await;
    let mut app = open(&station.ws, "owner").await;
    let mut start = hello();
    start["names"] = json!(["Atem", "Portal", "Vox"]);
    send_json(&mut app, start).await;
    assert_eq!(next(&mut app).await["op"], "started");
    assert_eq!(cloud.seen().agora[0].1["properties"]["asr"]["keywords"], json!(["Astation", "Atem", "Claude", "Codex", "Portal", "Vox"]));
    let mut messages = json!([{"role": "system", "content": "<context>\nTwo tests fail.\n</context>\n<canvas>on</canvas>"}]);
    messages.as_array_mut().unwrap().extend(user("Switch to Atem.").as_array().unwrap().clone());
    for (result, words, about, told) in [
        (json!({"switched": "Atem", "context": "Agent: Codex </context>"}), "One moment. It waits for you.", "Agent: Codex < /context>", "{\"switched\":\"Atem\"}"),
        (json!({"error": "no such chat"}), "Which one?", "Two tests fail.", "{\"error\":\"no such chat\"}"),
    ] {
        let (token, ws, messages) = (cloud.token(), station.ws.clone(), messages.clone());
        let asked = tokio::spawn(async move { answer(&ws, &token, messages).await.1 });
        let look = next(&mut app).await;
        send_json(&mut app, json!({"op": "result", "call": look["call"], "result": {}})).await;
        let call = next(&mut app).await;
        assert_eq!(call["tool"], "switch_chat");
        send_json(&mut app, json!({"op": "result", "call": call["call"], "result": result})).await;
        assert_eq!(asked.await.unwrap(), words);
        let seen = cloud.seen();
        let sent = seen.ai.last().unwrap()["messages"].as_array().unwrap();
        let system = sent[0]["content"].as_str().unwrap();
        assert!(system.starts_with("You are Astation's voice") && system.ends_with(&format!("\n\n<context>\n{about}\n</context>")), "{system}");
        assert_eq!(system.matches("<context>\n").count(), 1, "one chat at a time");
        assert_eq!(sent.last().unwrap()["content"], told);
    }
}

#[tokio::test]
async fn nothing_is_said_after_the_goodbye() {
    let cloud = Cloud::new(vec![calls("Bye!", "hang_up", json!({})), calls("", "hang_up", json!({}))]).await;
    let station = with(&cloud, |_| {}).await;
    let (mut app, _) = start(&station.ws, "owner").await;
    for (asked, said) in [(1, "Bye!"), (2, "")] {
        let (token, ws) = (cloud.token(), station.ws.clone());
        let answered = tokio::spawn(async move { answer(&ws, &token, user("挂了吧")).await });
        let call = next(&mut app).await;
        assert_eq!((&call["tool"], &call["arguments"]), (&json!("hang_up"), &json!({})));
        send_json(&mut app, json!({"op": "result", "call": call["call"], "result": {}})).await;
        assert_eq!(answered.await.unwrap(), (StatusCode::OK, said.into(), vec!["stop".into(), "[DONE]".into()]));
        assert_eq!(cloud.seen().ai.len(), asked, "the AI isn't asked again");
    }
    send_json(&mut app, json!({"op": "stop"})).await;
    assert_eq!(next(&mut app).await["reason"], "stopped", "and no error came before");
}

/// Several calls at once, and AIs that count or name them in their own way.
#[tokio::test]
async fn calls_are_put_together_however_the_ai_sends_them() {
    let call = |index: u64, id: &str, name: &str, arguments: &str| json!({"index": index, "id": id, "function": {"name": name, "arguments": arguments}});
    let show = [json!({"tool_calls": [call(0, "a", "show_message", "{\"text\":"), call(0, "a", "", "\"Fix.\"}")]}), json!({"tool_calls": [call(0, "b", "ask_agent", "{\"question\":\"Why?\"}")]})];
    let numbered = [json!({"tool_calls": [call(1, "a", "show_message", "{\"text\":")]}), json!({"tool_calls": [{"index": 1, "function": {"arguments": "\"Fix.\"}"}}, call(2, "b", "ask_agent", "{\"question\":\"Why?\"}")]})];
    for parts in [show, numbered] {
        let script = parts.into_iter().map(|delta| part(delta, None)).collect::<String>() + &part(json!({}), Some("tool_calls"));
        let cloud = Cloud::new(vec![script, says("Done.")]).await;
        let station = with(&cloud, |_| {}).await;
        let (mut app, _) = start(&station.ws, "owner").await;
        let (token, ws) = (cloud.token(), station.ws.clone());
        let asked = tokio::spawn(async move { answer(&ws, &token, user("Go.")).await.1 });
        for (tool, arguments) in [("show_message", json!({"text": "Fix."})), ("ask_agent", json!({"question": "Why?"}))] {
            let call = next(&mut app).await;
            assert_eq!((&call["tool"], &call["arguments"]), (&json!(tool), &arguments));
            send_json(&mut app, json!({"op": "result", "call": call["call"], "result": {}})).await;
        }
        assert_eq!(asked.await.unwrap(), "Done.");
    }
}

#[tokio::test]
async fn words_are_passed_on_as_they_come() {
    let reply = part(json!({"content": "One"}), None) + "data: {\"choices\":[{\"del" + LATER
        + "ta\":{\"content\":\" two\"},\"finish_reason\":null}]}\n\n" + &part(json!({}), Some("stop"));
    let cloud = Cloud::new(vec![reply]).await;
    let station = with(&cloud, |_| {}).await;
    let (_app, _) = start(&station.ws, "owner").await;
    let mut response = post_as_agora(&station.ws, &cloud.token(), user("Count.")).await;
    assert_eq!((&response.headers()["content-type"], &response.headers()["x-accel-buffering"]), (&"text/event-stream".parse().unwrap(), &"no".parse().unwrap()));
    let first = tokio::time::timeout(Duration::from_secs(2), response.chunk()).await.expect("held back").unwrap().unwrap();
    let first = String::from_utf8(first.to_vec()).unwrap();
    assert!(first.contains("\"content\":\"One\"") && !first.contains("two"), "{first}");
    cloud.go_on.notify_one();
    let rest = response.text().await.unwrap();
    assert!(rest.contains("\"content\":\" two\"") && rest.trim_end().ends_with("data: [DONE]"), "{rest}");
}

#[tokio::test]
async fn a_voice_that_cannot_start_or_has_left_ends_the_talk() {
    let cloud = Cloud::new(vec![says("Hi.")]).await;
    let talks = cloud.talks(Arc::new(InMemoryTalkStore::default()));
    // The last one of the day: a talk that didn't start doesn't count.
    talks.store.count(&talks.who("owner"), now() / 86_400, DAILY_TALKS - 1).await.unwrap();
    let station = station(Some(talks)).await;
    cloud.refuse("join", StatusCode::FORBIDDEN, json!({"reason": "ServiceNotEnabled"}));
    let mut app = open(&station.ws, "owner").await;
    send_json(&mut app, hello()).await;
    assert_eq!(next(&mut app).await, json!({"op": "error", "code": "agora_refused"}));
    is_over(&mut app).await;
    assert_eq!(answer(&station.ws, &cloud.token(), user("Hi")).await.0, StatusCode::UNAUTHORIZED);

    cloud.refusals.lock().unwrap().clear();
    let (mut app, _) = start(&station.ws, "owner").await;
    cloud.refuse("update", StatusCode::SERVICE_UNAVAILABLE, json!({}));
    cloud.refuse("think", StatusCode::NOT_FOUND, json!({"reason": "TaskNotFound"}));
    send_json(&mut app, json!({"op": "context", "about": "x"})).await;
    assert_eq!(next(&mut app).await, json!({"op": "error", "code": "agora_refused"}));
    for wrong in [json!({"op": "tell", "text": "x".repeat(LONGEST + 1)}), json!({"op": "dance"}), hello()] {
        send_json(&mut app, wrong).await;
        assert_eq!(next(&mut app).await, json!({"op": "error", "code": "bad_request"}));
    }
    send_json(&mut app, json!({"op": "tell", "text": "[Claude finished]"})).await;
    assert_eq!(next(&mut app).await, json!({"op": "ended", "reason": "failed"}));
    is_over(&mut app).await;
}

#[tokio::test]
async fn the_app_hears_when_the_ai_has_no_answer() {
    let half = part(json!({"content": "I th"}), None);
    // Without its end, a call may be only half of it.
    let cut = part(json!({"tool_calls": [{"index": 0, "id": "c1", "function": {"name": "send_message", "arguments": ""}}]}), None);
    for (reply, status, words) in [("down".to_owned(), StatusCode::BAD_GATEWAY, ""), (half, StatusCode::OK, "I th"), (cut, StatusCode::OK, ""), (says(""), StatusCode::OK, "")] {
        let cloud = Cloud::new(vec![reply]).await;
        let station = with(&cloud, |_| {}).await;
        let (mut app, _) = start(&station.ws, "owner").await;
        let answered = answer(&station.ws, &cloud.token(), user("Hi")).await;
        assert_eq!((answered.0, answered.1.as_str()), (status, words));
        assert_eq!(next(&mut app).await, json!({"op": "error", "code": "ai_unavailable"}));
    }
}

/// Many at once: a restart closes a socket on another thread, at any moment.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_restart_leaves_the_voices_for_the_other_replica() {
    let cloud = Cloud::new(vec![says("Hi.")]).await;
    let station = with(&cloud, |_| {}).await;
    let mut apps = vec![];
    for at in 0..20 {
        apps.push(start(&station.ws, &format!("owner {at}")).await.0);
    }
    station.state.relay.drain(Duration::from_millis(50)).await;
    for mut app in apps {
        let mut last = app.next().await;
        while let Some(Ok(ClientMessage::Ping(_))) = last { last = app.next().await; }
        let Some(Ok(ClientMessage::Close(Some(close)))) = last else { panic!("no code: {last:?}") };
        assert_eq!(u16::from(close.code), CLOSE_SERVICE_RESTART);
    }
    assert_eq!(cloud.seen().agora.len(), 20);
}

#[derive(Clone, Default)]
struct Log(Arc<Mutex<Vec<u8>>>);

impl Write for Log {
    fn write(&mut self, part: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(part);
        Ok(part.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl Log {
    /// Everything this thread logs until the guard is dropped.
    fn start() -> (Self, impl Sized) {
        let log = Self::default();
        let write = log.clone();
        // With only one subscriber, tracing lets the thread that first meets a log
        // line decide about it for all, and that may be another test's.
        let other = tracing::Dispatch::new(tracing_subscriber::registry());
        let logging = tracing::subscriber::set_default(
            tracing_subscriber::fmt().with_max_level(tracing::Level::TRACE).with_ansi(false).with_writer(move || write.clone()).finish());
        (log, (logging, other))
    }

    fn ours(&self) -> Vec<String> {
        let log = String::from_utf8(self.0.lock().unwrap().clone()).unwrap();
        log.lines().filter(|line| line.contains("station_relay_server")).map(str::to_owned).collect()
    }
}

/// On one thread, so that everything it runs writes to this log.
#[tokio::test]
async fn nothing_said_or_set_is_in_the_log() {
    let (log, _logging) = Log::start();
    let draws = part(json!({"content": "SECRET-said"}), None) + &drawing::a_drawing_and_a_message("SECRET-card", "SECRET-drawn");
    let cloud = Cloud::new(vec![draws, says("SECRET-answer"), "down".into()]).await;
    let station = with(&cloud, |waits| waits.gone = Duration::from_millis(50)).await;
    let mut app = open(&station.ws, "SECRET-account").await;
    send_json(&mut app, json!({"op": "start", "about": "SECRET-about", "agent": "SECRET-agent", "chat": "SECRET-chat", "language": "en-US"})).await;
    let started = next(&mut app).await;
    let (token, ws) = (cloud.token(), station.ws.clone());
    let voice = token.clone();
    let mut messages = agora::system(&marked(context("SECRET-about"), true));
    messages.as_array_mut().unwrap().extend(user("SECRET-user").as_array().unwrap().clone());
    let asked = tokio::spawn(async move { answer(&ws, &voice, messages).await.1 });
    let picture = base64::engine::general_purpose::STANDARD.encode(b"\x89PNG\r\n\x1a\nSECRET-picture");
    for (tool, result) in [("see_canvas", json!({"canvas": "SECRET-size", "things": ["SECRET-thing"], "picture": picture})),
        ("draw", json!({"drawn": "SECRET-count"})), ("show_message", json!({"error": "SECRET-result"}))] {
        let mut call = next(&mut app).await;
        while call["op"] == "draw" { call = next(&mut app).await; }
        assert_eq!(call["tool"], tool);
        send_json(&mut app, json!({"op": "result", "call": call["call"], "result": result})).await;
    }
    assert_eq!(asked.await.unwrap(), "SECRET-said SECRET-answer");
    assert_eq!(answer(&station.ws, &token, user("SECRET-user")).await.0, StatusCode::BAD_GATEWAY);
    cloud.refuse("think", StatusCode::BAD_REQUEST, json!({"reason": "SECRET-reason", "detail": "SECRET-detail"}));
    assert_eq!(next(&mut app).await["code"], "ai_unavailable");
    send_json(&mut app, json!({"op": "tell", "text": "SECRET-news"})).await;
    assert_eq!(next(&mut app).await["code"], "agora_refused");
    drop(app);
    cloud.until_asked("leave voice1").await;

    let ours = log.ours();
    for line in ["A talk started", "Agora refused think: 400 Bad Request, no reason", "Station AI answered 500 Internal Server Error", "A talk ended: lost"] {
        assert!(ours.iter().any(|ours| ours.contains(line)), "{line}: {ours:#?}");
    }
    let started = started["token"].as_str().unwrap();
    for line in ours {
        assert!(!["SECRET", CERTIFICATE, "ai-key", &picture, &token, started].iter().any(|secret| line.contains(secret)), "{line}");
    }
}
