//! Durable R9.9 dispositions. Only the shared verifier interprets signed hints.
use atem_client::{
    canonical::{jcs, StrictValue},
    membership::{Action, Membership},
    push::{
        Identity, Refusal, RelayLedger, Seen, Verdict, ASTATION_MESSAGE_KIND, CLIENT_SKEW_MS,
        KEY_KIND, PENDING_SEEN_MS, TASK_KIND, UNLOCK_KIND,
    },
    SignedObject,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::{push_ack, recovery::RecoveryStore};
use crate::push_delivery::PushNotice;

const MAX_EVENTS: usize = 2048;
const MAX_BYTES: usize = 4 * 1024 * 1024;

/// Captured after the socket's generation check, before awaiting storage.
/// These routing constraints never replace the signature or membership check.
#[derive(Clone)]
pub(crate) struct HostContext {
    pub room: String,
    pub host: String,
    pub connection: String,
}

pub(super) struct Ingress {
    pub context: HostContext,
    pub object: SignedObject,
    pub seen: bool,
}

fn host_room<'a>(log: &'a Membership, host_id: &str) -> Option<&'a str> {
    let host = log.host(host_id)?;
    log.entries().iter().rev().find_map(|entry| match &entry.action {
        Action::AddHost { host: record } if record == host => Some(entry.signer.as_str()),
        _ => None,
    })
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct PushState {
    events: Vec<Event>,
}

impl std::fmt::Debug for PushState {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        out.debug_struct("PushState")
            .field("event_count", &self.events.len())
            .finish()
    }
}

#[derive(Clone, Serialize, Deserialize)]
struct Event {
    object: Value,
    ack: Value,
    code: String,
    accepted: bool,
    received_at: u64,
    retain_until: u64,
}

impl PushState {
    pub(super) fn collect(&mut self, now: u64) {
        self.events.retain(|e| e.retain_until > now);
    }
    fn ledger(&self, log: &Membership) -> RelayLedger {
        let mut ledger = RelayLedger::new();
        for event in self.events.iter().filter(|e| e.accepted) {
            let Ok(object) = SignedObject::parse(event.object.to_string().as_bytes()) else {
                continue;
            };
            if object.body_type() == "atem-seen" {
                ledger.receive_seen(&object, log, event.received_at);
            } else {
                ledger.receive_hint(&object, log, event.received_at);
            }
        }
        ledger
    }

    pub(super) fn receive(
        &mut self,
        ingress: &Ingress,
        log: &Membership,
        now: u64,
    ) -> Result<Value, ()> {
        let context = &ingress.context;
        let object = &ingress.object;
        if context.connection.is_empty()
            || object.body()["host_id"] != context.host
            || log.frozen().is_some()
        {
            return Err(());
        }
        if host_room(log, &context.host) != Some(&context.room) {
            return Err(());
        }

        self.collect(now);
        let bytes = jcs(&object.to_json()).map_err(|_| ())?;
        if let Some(event) = self
            .events
            .iter()
            .find(|e| jcs(&e.object).ok().as_deref() == Some(&bytes))
        {
            let code = if !event.accepted {
                event.code.as_str()
            } else if self.task_superseded(&event.ack) || self.key_need_resolved(&event.ack) {
                // A task's later hint dominates a resend of an earlier one (reading 2);
                // a need's resolved hint dominates a resend of its open.
                "ignored_after_resolved"
            } else {
                "idempotent"
            };
            return Ok(json!({"ack":event.ack, "code":code}));
        }

        let (identity, refusal) = if ingress.seen {
            (Seen::verify(object, log).map_err(|_| ())?.identity(), None)
        } else {
            match PushNotice::verify_reporting(object, log, now) {
                Ok(notice) => (notice.identity(), None),
                Err((reason, Some(id))) => (*id, Some(reason)),
                Err(_) => return Err(()),
            }
        };
        let ack = identity.to_ack();
        if self.events.iter().any(|e| e.ack == ack) {
            return Ok(json!({"ack":ack,"code":"duplicate"}));
        }
        let mut ledger = self.ledger(log);
        let verdict = match refusal {
            Some(reason) => Verdict::Refused(reason),
            None if !self.times_match(&identity, object) => Verdict::Refused(Refusal::InvalidTimes),
            None if ingress.seen => ledger.receive_seen(object, log, now).0,
            None => ledger.receive_hint(object, log, now).0,
        };
        let accepted = !matches!(verdict, Verdict::Refused(_));
        if self.events.len() >= MAX_EVENTS {
            return Err(());
        }
        let end = if ingress.seen {
            object.body()["created_at"]
                .as_u64()
                .ok_or(())?
                .saturating_add(PENDING_SEEN_MS)
        } else {
            object.body()["expires_at"]
                .as_u64()
                .ok_or(())?
                .saturating_add(CLIENT_SKEW_MS)
        };
        self.events.push(Event {
            object: object.to_json(),
            ack: ack.clone(),
            code: verdict.code().into(),
            accepted,
            received_at: now,
            // Refusals with malicious times cannot retain records indefinitely.
            retain_until: end
                .max(now.saturating_add(10_000))
                .min(now.saturating_add(1_500_000)),
        });
        if serde_json::to_vec(self).map_err(|_| ())?.len() > MAX_BYTES {
            return Err(());
        }
        Ok(json!({"ack":ack, "code":verdict.code()}))
    }

    /// Accepted unlock hints of `device`'s unlocks: its opens and every
    /// resolved hint, until `expires_at` + 300 s, oldest first, each as the
    /// exact text a provider payload's `r9_hint` carries.
    pub(super) fn unlock_hints(&self, device: &str, now: u64) -> Vec<String> {
        let mut hints: Vec<&Event> = self
            .events
            .iter()
            .filter(|e| e.accepted && e.code == "accepted" && e.ack["kind"] == UNLOCK_KIND)
            .filter(|e| e.ack["state"] == "resolved" || e.ack["device_id"] == device)
            .filter(|e| {
                e.object["body"]["expires_at"]
                    .as_u64()
                    .is_some_and(|end| end.saturating_add(CLIENT_SKEW_MS) > now)
            })
            .collect();
        hints.sort_by_key(|e| e.object["body"]["created_at"].as_u64());
        hints.into_iter().map(|e| e.object.to_string()).collect()
    }

    /// Accepted `key_needed` hints of `device`'s needs: its opens and every
    /// resolved hint, until `expires_at` + 300 s, oldest first, as `r9_hint`
    /// texts (an unlock's rule).
    pub(super) fn key_hints(&self, device: &str, now: u64) -> Vec<String> {
        let mut hints: Vec<&Event> = self
            .events
            .iter()
            .filter(|e| e.accepted && e.code == "accepted" && e.ack["kind"] == KEY_KIND)
            .filter(|e| e.ack["state"] == "resolved" || e.ack["device_id"] == device)
            .filter(|e| {
                e.object["body"]["expires_at"]
                    .as_u64()
                    .is_some_and(|end| end.saturating_add(CLIENT_SKEW_MS) > now)
            })
            .collect();
        hints.sort_by_key(|e| e.object["body"]["created_at"].as_u64());
        hints.into_iter().map(|e| e.object.to_string()).collect()
    }

    /// The latest accepted `task_status` hint of each of `device`'s tasks (a
    /// later hint dominates an earlier one, whatever order they arrived in),
    /// until `expires_at` + 300 s, oldest first, as `r9_hint` texts. Only the
    /// task's sender is ever named on its hints.
    pub(super) fn task_hints(&self, device: &str, now: u64) -> Vec<String> {
        let mut latest: std::collections::BTreeMap<_, &Event> = Default::default();
        for event in self.events.iter().filter(|e| {
            e.accepted && e.code == "accepted" && e.ack["kind"] == TASK_KIND && e.ack["device_id"] == device
        }) {
            let ack = &event.ack;
            let task = (ack["host_id"].as_str(), ack["host_trust_gen"].as_u64(), ack["hint_id"].as_str());
            let later = |e: &Event| e.ack["created_at"].as_u64();
            if latest.get(&task).is_none_or(|kept| later(kept) < later(event)) {
                latest.insert(task, event);
            }
        }
        let mut hints: Vec<&Event> = latest
            .into_values()
            .filter(|e| {
                e.object["body"]["expires_at"]
                    .as_u64()
                    .is_some_and(|end| end.saturating_add(CLIENT_SKEW_MS) > now)
            })
            .collect();
        hints.sort_by_key(|e| e.ack["created_at"].as_u64());
        hints.into_iter().map(|e| e.object.to_string()).collect()
    }

    /// The accepted `astation_message` hints addressed to `device`, one per
    /// message (nothing follows or replaces a message's hint), until
    /// `expires_at` + 300 s, oldest first, as `r9_hint` texts.
    pub(super) fn astation_message_hints(&self, device: &str, now: u64) -> Vec<String> {
        let mut hints: Vec<&Event> = self
            .events
            .iter()
            .filter(|e| {
                e.accepted
                    && e.code == "accepted"
                    && e.ack["kind"] == ASTATION_MESSAGE_KIND
                    && e.ack["device_id"] == device
            })
            .filter(|e| {
                e.object["body"]["expires_at"]
                    .as_u64()
                    .is_some_and(|end| end.saturating_add(CLIENT_SKEW_MS) > now)
            })
            .collect();
        hints.sort_by_key(|e| e.ack["created_at"].as_u64());
        hints.into_iter().map(|e| e.object.to_string()).collect()
    }

    /// Whether an accepted task hint (by its ack) has a later accepted hint
    /// of the same task and device.
    fn task_superseded(&self, ack: &Value) -> bool {
        ack["kind"] == TASK_KIND
            && self.events.iter().any(|e| {
                e.accepted
                    && e.code == "accepted"
                    && e.ack["kind"] == TASK_KIND
                    && e.ack["hint_id"] == ack["hint_id"]
                    && e.ack["host_id"] == ack["host_id"]
                    && e.ack["host_trust_gen"] == ack["host_trust_gen"]
                    && e.ack["device_id"] == ack["device_id"]
                    && e.ack["created_at"].as_u64() > ack["created_at"].as_u64()
            })
    }

    /// Whether an accepted `key_needed` open (by its ack) has its need's
    /// resolved hint accepted.
    fn key_need_resolved(&self, ack: &Value) -> bool {
        let Ok(Identity::KeyOpen { key, .. }) = Identity::from_ack(ack) else {
            return false;
        };
        self.events.iter().any(|e| {
            e.accepted
                && e.code == "accepted"
                && matches!(Identity::from_ack(&e.ack), Ok(Identity::KeyResolved { key: resolved }) if resolved == key)
        })
    }

    fn times_match(&self, identity: &Identity, object: &SignedObject) -> bool {
        if identity.task_key().is_some() {
            // Its identity carries created_at: a task's admission and settling
            // hints are two identities, and the ledger orders them (readings 1, 2).
            return true;
        }
        if matches!(identity, Identity::AstationMessage { .. }) {
            // Its identity carries created_at too; the ledger keeps one hint per
            // message and device and refuses any other as a duplicate.
            return true;
        }
        if let Some(key) = identity.unlock_key() {
            // A later custodian's open carries its own created_at, never another window.
            return self.events.iter().filter(|e| e.accepted).all(|event| {
                !Identity::from_ack(&event.ack).is_ok_and(|old| old.unlock_key() == Some(key))
                    || event.object["body"]["expires_at"] == object.body()["expires_at"]
            });
        }
        if let Some(key) = identity.key_need() {
            // An unlock's rule: a custodian promoted during an episode gets its window.
            return self.events.iter().filter(|e| e.accepted).all(|event| {
                !Identity::from_ack(&event.ack).is_ok_and(|old| old.key_need() == Some(key))
                    || event.object["body"]["expires_at"] == object.body()["expires_at"]
            });
        }
        self.events.iter().filter(|e| e.accepted).all(|event| {
            let same = Identity::from_ack(&event.ack).is_ok_and(|old| match identity {
                Identity::Alert { key, .. } => {
                    matches!(old, Identity::Alert { key: prior, .. } if &prior == key)
                }
                _ => old.key() == identity.key(),
            });
            !same
                || (event.object["body"]["created_at"] == object.body()["created_at"]
                    && (event.object["body"].get("expires_at").is_none()
                        || object.body().get("expires_at").is_none()
                        || event.object["body"]["expires_at"] == object.body()["expires_at"]))
        })
    }
}

#[cfg(test)]
pub(crate) mod tests;

pub(crate) mod outcome_stages;

/// Consume relay-control frames from a current host socket. Every ACK follows
/// a committed root transaction; malformed/unidentified or failed writes get none.
pub(crate) async fn handle(
    store: &RecoveryStore,
    context: HostContext,
    text: &str,
) -> Option<Vec<String>> {
    let value: Value = serde_json::from_str(text).ok()?;
    if value["type"] == "relay"
        && !matches!(value["op"].as_str(), Some("push_hint" | "push_seen"))
    {
        return None;
    }
    if value["type"] != "relay"
        && value["type"] != "push_approval"
        && value["type"] != "push_resolved"
    {
        return None;
    }
    let Ok(strict) = StrictValue::parse(text.as_bytes(), push_ack::MAX_RELAY_MESSAGE_BYTES) else {
        return Some(vec![]);
    };
    let value = strict.value();
    let Some(fields) = value.as_object() else {
        return Some(vec![]);
    };
    if fields.len() != 3 || value["type"] != "relay" {
        return Some(vec![]);
    }
    let (objects, seen) = match value["op"].as_str() {
        Some("push_hint") => match value["hints"].as_array().filter(|a| a.len() <= 256) {
            Some(a) => (a.clone(), false),
            None => return Some(vec![]),
        },
        Some("push_seen") => match value.get("seen") {
            Some(v) => (vec![v.clone()], true),
            None => return Some(vec![]),
        },
        _ => return Some(vec![]),
    };
    let mut acks = Vec::new();
    for value in objects {
        let Ok(object) = SignedObject::parse(value.to_string().as_bytes()) else {
            continue;
        };
        if seen != (object.body_type() == "atem-seen") {
            continue;
        }
        if let Some(disposition) = store
            .push(Ingress {
                context: context.clone(),
                object,
                seen,
            })
            .await
        {
            if disposition["code"] != "accepted" && disposition["code"] != "idempotent" {
                // Codes only: never log ciphertext, approval metadata, tokens or content.
                tracing::debug!(
                    code = disposition["code"].as_str().unwrap_or("refused"),
                    "r9 push disposition"
                );
            }
            acks.push(disposition["ack"].clone());
        }
    }
    Some(push_ack::encode(&acks).unwrap_or_default())
}
