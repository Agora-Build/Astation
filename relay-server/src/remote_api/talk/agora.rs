//! Agora's live voice for a talk (Conversational AI Engine v2): it hears the
//! app's channel, asks the Station for each answer and speaks it. Its errors
//! can quote what it was sent, so only their status and reason are logged.
use std::time::Duration;

use atem_core::{build_rtc_token, Issue, RtcIdentity, RtcPrivileges, RtcTokenRequest, RtmLogin, TokenError};
use reqwest::StatusCode;
use serde_json::{json, Value};

use super::store::Talk;

pub(super) const API: &str = "https://api.agora.io/api/conversational-ai-agent/v2/projects";
/// The channel is random and only for one talk, so the two in it can be fixed.
pub(super) const APP_UID: u32 = 1001;
pub(super) const VOICE_UID: u32 = 9001;
/// Seconds after the app has left the channel.
const IDLE: u32 = 30;

/// The languages ARES hears besides Chinese and English.
const HEARD: [&str; 15] = [
    "ar-SA", "de-DE", "es-ES", "fr-FR", "hi-IN", "id-ID", "it-IT", "ja-JP", "ko-KR", "nl-NL", "pt-PT", "ru-RU", "th-TH", "tr-TR", "vi-VN",
];

#[derive(Debug, PartialEq, Eq)]
pub(super) enum VoiceError {
    /// The voice has left the talk.
    Gone,
    Unavailable,
}

pub(super) struct Agora {
    http: reqwest::Client,
    project: String,
    app_id: String,
    certificate: String,
}

/// What a voice starts with.
pub(super) struct Voice<'a> {
    /// Where it asks for answers, and with which token.
    pub address: &'a str,
    pub token: &'a str,
    pub context: Value,
    /// The app's.
    pub language: &'a str,
    pub names: Vec<&'a str>,
}

impl Agora {
    pub(super) fn new(api: &str, app_id: String, certificate: String) -> Result<Self, &'static str> {
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(15))
            .build()
            .map_err(|_| "its HTTP client can't start")?;
        let agora = Self { http, project: format!("{api}/{app_id}"), app_id, certificate };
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

    async fn post(&self, talk: &Talk, path: &str, body: &Value) -> Result<Value, VoiceError> {
        let what = path.rsplit('/').next().unwrap_or_default();
        let failed = |e: reqwest::Error| {
            tracing::warn!("Agora didn't answer {what}: {}", if e.is_timeout() { "timed out" } else { "no connection" });
            VoiceError::Unavailable
        };
        let token = format!("agora token={}", self.token(talk, VOICE_UID));
        let mut request = self.http.post(format!("{}/{path}", self.project)).header("authorization", token);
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

    /// Returns the voice's ID.
    pub(super) async fn join(&self, talk: &Talk, voice: Voice<'_>) -> Result<String, VoiceError> {
        let mut keywords = vec!["Astation", "Atem", "Claude", "Codex"];
        for name in voice.names {
            if !name.is_empty() && !keywords.contains(&name) {
                keywords.push(name);
            }
        }
        let body = json!({"name": talk.id, "properties": {
            "channel": talk.id,
            "token": self.token(talk, VOICE_UID),
            "agent_rtc_uid": VOICE_UID.to_string(),
            "remote_rtc_uids": [APP_UID.to_string()],
            "idle_timeout": IDLE,
            "asr": {"vendor": "ares", "language": languages(voice.language), "keywords": keywords},
            "llm": {"vendor": "custom", "style": "openai", "url": voice.address, "api_key": voice.token, "system_messages": voice.context},
            // This voice reads Chinese and English.
            "tts": {"credential_mode": "managed", "vendor": "minimax", "params": {"url": "wss://api.minimax.io/ws/v1/t2a_v2",
                "model": "speech-2.8-turbo", "voice_setting": {"voice_id": "English_captivating_female1"}}},
            "parameters": {"data_channel": "datastream", "enable_error_message": true, "opt_out": true},
        }});
        self.post(talk, "join", &body).await?["agent_id"].as_str().map(str::to_owned).ok_or(VoiceError::Unavailable)
    }

    async fn ask(&self, talk: &Talk, what: &str, body: Value) -> Result<(), VoiceError> {
        let Some(voice) = &talk.voice else { return Err(VoiceError::Gone) };
        self.post(talk, &format!("agents/{voice}/{what}"), &body).await.map(|_| ())
    }

    pub(super) async fn update(&self, talk: &Talk, context: Value) -> Result<(), VoiceError> {
        self.ask(talk, "update", json!({"properties": {"llm": {"system_messages": context}}})).await
    }

    /// Something to answer that nobody said, after whatever is being said now.
    pub(super) async fn think(&self, talk: &Talk, text: String) -> Result<(), VoiceError> {
        self.ask(talk, "think", json!({"text": text, "on_listening_action": "append",
            "on_thinking_action": "append", "on_speaking_action": "append"})).await
    }

    pub(super) async fn leave(&self, talk: &Talk) {
        // Not answered, it leaves by itself once the app has left the channel.
        let _ = self.ask(talk, "leave", Value::Null).await;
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
        let talk = Talk { id: "talk-1".into(), socket: crate::cluster::ConnRef::new("c", "r"), voice: None, until: chrono::Utc::now().timestamp() + 600 };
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
