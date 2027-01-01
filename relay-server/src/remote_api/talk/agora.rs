//! Agora's live voices for a talk (Conversational AI Engine v2): each hears one
//! person in a channel, asks the Station for each answer and speaks it. Its errors
//! can quote what it was sent, so only their status and reason are logged.
use std::time::Duration;

use atem_core::{build_rtc_token, Issue, RtcIdentity, RtcPrivileges, RtcTokenRequest, RtmLogin, TokenError};
use futures_util::future::join_all;
use reqwest::StatusCode;
use serde_json::{json, Value};
use uuid::Uuid;

use super::{room::Topic, store::{Place, Talk, Voice}};

pub(super) const API: &str = "https://api.agora.io/api/conversational-ai-agent/v2/projects";
/// The channel is random and only for one talk, so the two in it can be fixed.
pub(super) const APP_UID: u32 = 1001;
pub(super) const VOICE_UID: u32 = 9001;
/// Seconds after the app has left the channel.
const IDLE: u32 = 30;
/// In a room, people move to a new channel at their next beat, up to 20 seconds
/// later, and somebody whose line dropped has 60 to come back.
const ROOM_IDLE: u32 = 90;

/// The languages ARES hears besides Chinese and English.
const HEARD: [&str; 15] = [
    "ar-SA", "de-DE", "es-ES", "fr-FR", "hi-IN", "id-ID", "it-IT", "ja-JP", "ko-KR", "nl-NL", "pt-PT", "ru-RU", "th-TH", "tr-TR", "vi-VN",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum VoiceError {
    /// The voice has left the talk.
    Gone,
    Unavailable,
}

pub(super) struct Agora {
    http: reqwest::Client,
    projects: String,
    app_id: String,
    certificate: String,
}

/// What Agora takes as the text before the talk.
pub(super) fn system(context: &str) -> Value {
    json!([{"role": "system", "content": context}])
}

impl Agora {
    pub(super) fn new(api: &str, app_id: String, certificate: String) -> Result<Self, &'static str> {
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(15))
            .build()
            .map_err(|_| "its HTTP client can't start")?;
        let agora = Self { http, projects: api.to_owned(), app_id, certificate };
        agora.sign("check", APP_UID, 60, false, Issue::now()).map_err(|_| "AGORA_APP_ID and AGORA_APP_CERTIFICATE have 32 hex digits each")?;
        Ok(agora)
    }

    pub(super) fn app_id(&self) -> &str {
        &self.app_id
    }

    fn sign(&self, channel: &str, uid: u32, expire: u32, rtm: bool, issue: Issue) -> Result<String, TokenError> {
        build_rtc_token(&RtcTokenRequest {
            app_id: &self.app_id,
            app_certificate: &self.certificate,
            channel,
            identity: RtcIdentity::Uid(uid),
            privileges: RtcPrivileges::Publisher { expire },
            token_expire: expire,
            rtm: rtm.then_some(RtmLogin { user_id: None, expire }),
        }, issue)
    }

    /// Ends a minute after the talk. The voice's also signs the requests about it.
    pub(super) fn token(&self, talk: &Talk, uid: u32) -> String {
        let left = (talk.until - chrono::Utc::now().timestamp()).max(0) as u32 + 60;
        self.sign(&talk.id, uid, left, uid == VOICE_UID, Issue::now()).unwrap_or_default()
    }

    async fn post(&self, project: &str, token: &str, path: &str, body: &Value) -> Result<Value, VoiceError> {
        let what = path.rsplit('/').next().unwrap_or_default();
        let failed = |e: reqwest::Error| {
            tracing::warn!("Agora didn't answer {what}: {}", if e.is_timeout() { "timed out" } else { "no connection" });
            VoiceError::Unavailable
        };
        let mut request = self.http.post(format!("{}/{project}/{path}", self.projects)).header("authorization", format!("agora token={token}"));
        if !body.is_null() {
            request = request.json(body);
        }
        let response = request.send().await.map_err(failed)?;
        let status = response.status();
        let answer = response.bytes().await.map_err(failed)?;
        let answer = serde_json::from_slice::<Value>(&answer).unwrap_or_default();
        if status.is_success() {
            return Ok(answer);
        }
        let reason = answer["reason"].as_str().filter(|r| r.len() <= 40 && r.bytes().all(|b| b.is_ascii_alphanumeric())).unwrap_or("no reason");
        tracing::warn!("Agora refused {what}: {status}, {reason}");
        Err(if status == StatusCode::NOT_FOUND { VoiceError::Gone } else { VoiceError::Unavailable })
    }

    /// Both for the channel and for the requests about the voice.
    fn login(&self, talk: &Talk, voice: &Voice) -> String {
        voice.token.clone().unwrap_or_else(|| self.token(talk, voice.uid))
    }

    /// Returns the ID of `voice`, which has none yet. It asks `address` for its
    /// answers, with `key`.
    pub(super) async fn join(&self, talk: &Talk, place: &Place, voice: &Voice, topic: &Topic, names: &[String], address: &str, key: &str) -> Result<String, VoiceError> {
        let mut keywords = vec!["Astation", "Atem", "Claude", "Codex"];
        for name in names.iter().map(String::as_str) {
            if !name.is_empty() && !keywords.contains(&name) {
                keywords.push(name);
            }
        }
        let token = self.login(talk, voice);
        let (name, idle) = match voice.token {
            None => (talk.id.clone(), IDLE),
            // Agora takes a name only once, also from somebody who comes back.
            Some(_) => (format!("{}-{}", talk.id, &Uuid::new_v4().simple().to_string()[..8]), ROOM_IDLE),
        };
        let body = json!({"name": name, "properties": {
            "channel": place.channel,
            "token": token,
            "agent_rtc_uid": voice.uid.to_string(),
            "remote_rtc_uids": [voice.hears.to_string()],
            "idle_timeout": idle,
            "asr": {"vendor": "ares", "language": languages(&topic.language), "keywords": keywords},
            "llm": {"vendor": "custom", "style": "openai", "url": address, "api_key": key, "system_messages": system(&topic.context)},
            // This voice reads Chinese and English.
            "tts": {"credential_mode": "managed", "vendor": "minimax", "params": {"url": "wss://api.minimax.io/ws/v1/t2a_v2",
                "model": "speech-2.8-turbo", "voice_setting": {"voice_id": "English_captivating_female1"}}},
            "parameters": {"data_channel": "datastream", "enable_error_message": true, "opt_out": true},
        }});
        self.post(&place.app_id, &token, "join", &body).await?["agent_id"].as_str().map(str::to_owned).ok_or(VoiceError::Unavailable)
    }

    async fn ask(&self, talk: &Talk, voice: &Voice, what: &str, body: Value) -> Result<(), VoiceError> {
        let Some(place) = &talk.place else { return Err(VoiceError::Gone) };
        self.post(&place.app_id, &self.login(talk, voice), &format!("agents/{}/{what}", voice.id), &body).await.map(|_| ())
    }

    pub(super) async fn update(&self, talk: &Talk, voice: &Voice, context: &str) -> Result<(), VoiceError> {
        self.ask(talk, voice, "update", json!({"properties": {"llm": {"system_messages": system(context)}}})).await
    }

    /// Something to answer that nobody said, after whatever is being said now.
    pub(super) async fn think(&self, talk: &Talk, voice: &Voice, text: String) -> Result<(), VoiceError> {
        self.ask(talk, voice, "think", json!({"text": text, "on_listening_action": "append",
            "on_thinking_action": "append", "on_speaking_action": "append"})).await
    }

    /// It stops speaking.
    pub(super) async fn interrupt(&self, talk: &Talk, voice: &Voice) {
        let _ = self.ask(talk, voice, "interrupt", Value::Null).await;
    }

    pub(super) async fn leave(&self, talk: &Talk, voices: &[Voice]) {
        // Not answered, it leaves by itself once whom it hears has left the channel.
        join_all(voices.iter().map(|voice| self.ask(talk, voice, "leave", Value::Null))).await;
    }
}

fn languages(app: &str) -> String {
    let name = |tag: &str| tag.split('-').next().unwrap_or_default().to_ascii_lowercase();
    let more = HEARD.iter().find(|tag| name(tag) == name(app)).map(|tag| format!(",{tag}")).unwrap_or_default();
    format!("zh-CN,en-US{more}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use atem_core::{decode_token, verify_token_signature, RtcIdentity::Uid, ServiceDetails};

    const APP: &str = "0123456789abcdef0123456789abcdef";
    const CERTIFICATE: &str = "abcdef0123456789abcdef0123456789";

    fn agora() -> Agora {
        Agora::new(API, APP.into(), CERTIFICATE.into()).unwrap()
    }

    /// The vectors the Mac app's tokens are tested with. The same content
    /// may be packed another way.
    #[test]
    fn tokens_are_the_ones_agora_makes() {
        let vectors: Vec<Value> = serde_json::from_str(include_str!("../../../../Tests/AstationTests/Fixtures/token-compatibility.json")).unwrap();
        let mut made = 0;
        for vector in &vectors {
            let token = vector["token"].as_str().unwrap();
            let decoded = decode_token(token).unwrap();
            let service = &decoded.services[0];
            let ServiceDetails::Rtc { channel, account } = &service.details else { continue };
            if service.privileges.len() != 4 { continue }
            let issue = Issue { issued_at: decoded.issued_at, salt: decoded.salt };
            let uid = account.parse().unwrap_or(0);
            let ours = agora().sign(channel, uid, decoded.expire, false, issue).unwrap();
            assert_eq!(decode_token(&ours).unwrap(), decoded, "{}", vector["name"]);
            assert!(verify_token_signature(&ours, CERTIFICATE).unwrap());
            made += 1;
        }
        assert!(made >= 3, "{made}");
    }

    #[test]
    fn the_app_and_the_voice_each_get_a_token_for_the_talk_and_a_minute_more() {
        let talk = Talk { id: "talk-1".into(), socket: crate::cluster::ConnRef::new("c", "r"), place: None, until: chrono::Utc::now().timestamp() + 600 };
        for (uid, services) in [(APP_UID, 1), (VOICE_UID, 2)] {
            let token = agora().token(&talk, uid);
            assert!(verify_token_signature(&token, CERTIFICATE).unwrap());
            let decoded = decode_token(&token).unwrap();
            assert!((658..=660).contains(&decoded.expire), "{}", decoded.expire);
            assert_eq!(decoded.services.len(), services);
            let ServiceDetails::Rtc { channel, account } = &decoded.services[0].details else { panic!() };
            assert_eq!((channel.as_str(), account.as_str()), ("talk-1", Uid(uid).token_account().as_str()));
        }
    }

    #[test]
    fn settings_that_cannot_sign_are_refused_without_naming_them() {
        for (app, certificate) in [("", CERTIFICATE), (APP, "secret"), ("app", CERTIFICATE)] {
            let error = Agora::new(API, app.into(), certificate.into()).err().unwrap();
            assert!(!error.contains("secret"), "{error}");
        }
    }

    #[test]
    fn it_hears_chinese_english_and_the_apps_language() {
        for (app, heard) in [("en-US", "zh-CN,en-US"), ("zh-Hans-CN", "zh-CN,en-US"), ("de-AT", "zh-CN,en-US,de-DE"),
            ("ja", "zh-CN,en-US,ja-JP"), ("tlh", "zh-CN,en-US"), ("", "zh-CN,en-US")] {
            assert_eq!(languages(app), heard, "{app}");
        }
    }
}
