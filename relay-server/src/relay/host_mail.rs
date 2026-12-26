use super::*;
use crate::cluster::local::FrameScope;
use crate::remote_api::recovery::host_mailbox::{self, MailboxResponse};
use crate::remote_api::recovery::{host_presence, HostBinding, RecoveryStore};
use atem_client::canonical::StrictValue;
use atem_client::host_mail::mailbox::{is_mailbox_op, MailboxToStation};
use std::borrow::Cow;
use std::collections::HashSet;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Announcement {
    Pending,
    Advertised,
    Retired,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_mail_feature_claim_is_strict_and_unknown_names_are_ignored() {
        let claim = |senders, native_mail| {
            Some(Features {
                senders,
                native_mail,
            })
        };
        assert_eq!(
            features(
                r#"{"op":"host_features","type":"relay","v":1,"features":["future","host.senders"]}"#
            ),
            claim(true, false)
        );
        assert_eq!(
            features(r#"{"op":"host_features","type":"relay","v":1,"features":["future"]}"#),
            claim(false, false)
        );
        assert_eq!(
            features(
                r#"{"op":"host_features","type":"relay","v":1,"features":["host.native_mail"]}"#
            ),
            claim(false, true)
        );
        assert_eq!(
            features(
                r#"{"op":"host_features","type":"relay","v":1,"features":["host.native_mail","host.senders"]}"#
            ),
            claim(true, true)
        );
        for text in [
            r#"{"op":"host_features","type":"relay","v":1,"features":["host.senders","host.senders"]}"#,
            r#"{"op":"host_features","type":"relay","v":1,"features":[],"features":["host.senders"]}"#,
            r#"{"op":"host_features","type":"relay","v":1,"features":[null]}"#,
            r#"{"op":"host_features","type":"relay","v":2,"features":[]}"#,
            r#"{"op":"host_features","type":"relay","v":1,"features":[],"other":false}"#,
            r#"{"op":"host_features","type":"relay","v":1,"features":["1","2","3","4","5","6","7","8","9"]}"#,
        ] {
            assert_eq!(features(text), None);
        }
    }

    #[test]
    fn host_mail_feature_names_and_frame_match_the_shared_wire_limits() {
        let frame = |name: &str| {
            serde_json::json!({
                "type": "relay", "op": "host_features", "v": 1, "features": ["host.senders", name]
            })
            .to_string()
        };
        let max_name = "a".repeat(64);
        let senders = |text: &str| features(text).map(|f| f.senders);
        assert_eq!(senders(&frame("future.v2_0-rc1")), Some(true));
        assert_eq!(senders(&frame(&max_name)), Some(true));
        for invalid in [
            "",
            "Host.Senders",
            "host senders",
            "host/next",
            "h\u{00e9}",
            &"a".repeat(65),
        ] {
            assert_eq!(
                features(&frame(invalid)),
                None,
                "invalid feature {invalid:?}"
            );
        }
        let mut padded = frame(&max_name);
        padded.push_str(&" ".repeat(1024 - padded.len()));
        assert_eq!(senders(&padded), Some(true));
        padded.push(' ');
        assert_eq!(features(&padded), None);
    }

    #[tokio::test]
    async fn host_mail_features_without_host_senders_get_heads_right_after() {
        use crate::remote_api::{
            host_route_tests::proof, push_ingress::tests::Fixture, recovery::RecoveryStore,
        };
        use atem_client::host_route::HostChallenge;
        let store = RecoveryStore::memory();
        store
            .configure_delegated("https://station-dev.agora.build", 1)
            .await
            .unwrap();
        let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
        f.publish(&store).await;
        let hub = RelayHub::new();
        hub.configure_recovery(store.clone());
        let mut outbox = hub.local().register(
            "host",
            "phone",
            SocketRole::Atem {
                atem_id: "host-a".into(),
            },
        );
        let challenge = HostChallenge::new("phone");
        let (binding, _) = store
            .admit_host(
                &proof(&f.keys, &f.host_key, &f.log, &challenge, "host-a").to_string(),
                challenge.nonce,
                "phone",
                "host-a",
                hub.me("host"),
            )
            .await
            .unwrap();
        hub.track_host_route(binding.clone());
        assert!(hub
            .publish_host_route(&binding, None)
            .await
            .unwrap()
            .is_ok());
        let features =
            r#"{"type":"relay","op":"host_features","v":1,"features":["host.native_mail"]}"#;
        assert!(!hub.mailbox_echo(&binding));
        assert_eq!(hub.host_mail_frame("host", features).await, Ok(true));
        assert!(hub.mailbox_echo(&binding));
        let heads = outbox
            .frames
            .try_recv()
            .expect("heads right after the announcement");
        assert!(matches!(&heads.route,
            Some((FrameScope::DelegatedFeed, route)) if *route == binding));
        let heads: serde_json::Value = serde_json::from_str(&heads.text).unwrap();
        assert_eq!(heads["op"], "heads");
        assert!(heads.get("mailbox").is_none());
        // A repeated announcement is still ignored.
        assert_eq!(hub.host_mail_frame("host", features).await, Ok(true));
        assert!(outbox.frames.try_recv().is_err());
        // A suspension retires the announcement, and the echo with it.
        hub.retire_mailbox_announcement(&binding);
        assert!(!hub.mailbox_echo(&binding));
        // A new route proof on the link waits for its own announcement.
        hub.track_host_route(binding.clone());
        assert!(!hub.mailbox_echo(&binding));
    }
}

// Serde skips the nested object without building a tree. The shared mailbox
// reader applies the 512 KiB bound before interpreting its contents.
#[derive(Deserialize)]
struct Header<'a> {
    #[serde(borrow, rename = "type")]
    kind: Cow<'a, str>,
    #[serde(borrow)]
    op: Cow<'a, str>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Features {
    senders: bool,
    native_mail: bool,
}

fn features(text: &str) -> Option<Features> {
    const MAX_HOST_FEATURES_BYTES: usize = 1024;
    let parsed = StrictValue::parse(text.as_bytes(), MAX_HOST_FEATURES_BYTES).ok()?;
    let o = parsed.value().as_object()?;
    if o.len() != 4
        || o.get("type")? != "relay"
        || o.get("op")? != "host_features"
        || o.get("v")? != 1
    {
        return None;
    }
    let list = o.get("features")?.as_array()?;
    if list.len() > 8 {
        return None;
    }
    let mut names = HashSet::new();
    for entry in list {
        let name = entry.as_str()?;
        if !(1..=64).contains(&name.len())
            || !name
                .bytes()
                .all(|b| matches!(b, b'a'..=b'z' | b'0'..=b'9' | b'.' | b'_' | b'-'))
            || !names.insert(name)
        {
            return None;
        }
    }
    Some(Features {
        senders: names.contains("host.senders"),
        native_mail: names.contains("host.native_mail"),
    })
}

impl RelayHub {
    // Coalesce bursts per live recipient. The periodic heads announcement
    // covers a lost replica notification or a connection arriving after it.
    pub(super) fn wake_mailbox(&self, genesis: &str, host: &str, generation: u64) {
        let mut routes = self
            .inner
            .host_routes
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        for route in routes.values_mut() {
            if route.host_senders == Announcement::Advertised
                && route.binding.genesis == genesis
                && route.binding.host == host
                && route.binding.host_trust_gen == generation
            {
                route.mailbox_dirty = true;
                self.inner.mailbox_updates.notify_one();
            }
        }
    }

    pub(super) async fn changed_mailbox_routes(&self) -> Vec<HostBinding> {
        self.inner.mailbox_updates.notified().await;
        self.inner
            .host_routes
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values_mut()
            .filter_map(|route| {
                (std::mem::take(&mut route.mailbox_dirty)
                    && route.host_senders == Announcement::Advertised)
                    .then(|| route.binding.clone())
            })
            .collect()
    }

    pub(super) fn mailbox_announced(&self, binding: &HostBinding) -> bool {
        self.inner
            .host_routes
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&binding.connection.conn)
            .is_some_and(|route| {
                route.binding == *binding && route.host_senders == Announcement::Advertised
            })
    }

    /// Sync and done refusals echo the refused call's `mailbox_id` only toward
    /// a link that announced `host.native_mail` (agreed with Atem, #120
    /// 7808168877).
    pub(super) fn mailbox_echo(&self, binding: &HostBinding) -> bool {
        self.inner
            .host_routes
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&binding.connection.conn)
            .is_some_and(|route| route.binding == *binding && route.native_mail)
    }

    pub(super) fn retire_mailbox_announcement(&self, binding: &HostBinding) {
        if let Some(route) = self
            .inner
            .host_routes
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_mut(&binding.connection.conn)
            .filter(|route| route.binding == *binding)
        {
            route.host_senders = Announcement::Retired;
            // A retired announcement no longer asks for the echo either.
            route.native_mail = false;
        }
    }

    pub(super) async fn send_mailbox_frame(
        &self,
        store: &RecoveryStore,
        binding: &HostBinding,
        call: Option<&MailboxToStation>,
    ) -> bool {
        if !self.delegated_peer_current(binding).await {
            return false;
        }
        let echo = self.mailbox_echo(binding);
        let response = match store.mailbox_transaction(binding, call, echo).await {
            Ok(Some(response)) => response,
            Ok(None) => return false,
            Err(error) => {
                tracing::warn!(%error, "Station mailbox transaction failed");
                return false;
            }
        };
        let (reply, scope) = match response {
            MailboxResponse::RelayOnly(frame) => (frame, FrameScope::DelegatedFeed),
            MailboxResponse::Served(frame) if call.is_none() => (frame, FrameScope::MailboxHeads),
            MailboxResponse::Served(frame) => (frame, FrameScope::MailboxReply),
            MailboxResponse::Stored { mut receipt, to, wake } => {
                if let Some(recipient) = wake {
                    self.wake_mailbox(&binding.genesis, &recipient.host_id, recipient.host_trust_gen);
                    let notice = BroadcastMessage::HostMailStored {
                        source_replica: self.replica_id().into(),
                        genesis: binding.genesis.clone(),
                        host: recipient.host_id,
                        generation: recipient.host_trust_gen,
                    };
                    let _ = self.inner.bus.broadcast(notice).await;
                }
                // Without the directory there is no answer: the link ends, as in
                // `delegated_peer_current`, and the host puts the object again.
                receipt.online = match host_presence::connected(self, &[to]).await {
                    Ok(hosts) => !hosts.is_empty(),
                    Err(error) => {
                        tracing::warn!(%error, "relay state unavailable for a mailbox receipt");
                        return false;
                    }
                };
                match receipt.to_json() {
                    Ok(frame) => (frame, FrameScope::MailboxReply),
                    Err(_) => return false,
                }
            }
        };
        if call.is_none() {
            self.heads_sent(binding);
        }
        self.local().send_scoped(binding, scope, reply.to_string())
    }

    pub(super) async fn host_mail_frame(&self, conn: &str, text: &str) -> Result<bool, ()> {
        let Ok(header) = serde_json::from_str::<Header>(text) else {
            return Ok(false);
        };
        if header.kind != "relay" || (header.op != "host_features" && !is_mailbox_op(&header.op)) {
            return Ok(false);
        }
        let store = self.inner.recovery.get().filter(|s| s.delegated_enabled());
        let binding = self.host_binding(conn);
        if header.op == "host_features" {
            let Some(announced) = features(text) else {
                tracing::debug!("Ignoring malformed host_features");
                return Ok(true);
            };
            let (Some(store), Some(binding)) = (store, binding) else {
                return Ok(true);
            };
            if !self.delegated_peer_current(&binding).await {
                return Ok(true);
            }
            let accept = store
                .with_delegated_route(&binding, || async {
                    let mut routes = self
                        .inner
                        .host_routes
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    let Some(route) = routes.get_mut(conn).filter(|route| {
                        route.binding == binding && route.host_senders == Announcement::Pending
                    }) else {
                        return None;
                    };
                    route.host_senders = if announced.senders {
                        Announcement::Advertised
                    } else {
                        Announcement::Retired
                    };
                    route.native_mail = announced.native_mail;
                    Some(announced.senders)
                })
                .await
                .flatten();
            match accept {
                Some(true) => {
                    self.wake_mailbox(&binding.genesis, &binding.host, binding.host_trust_gen)
                }
                // A host trusts only heads sent after its announcement (Atem's
                // native mailbox gate), so don't wait for the periodic heads.
                Some(false) => {
                    let heads = self.delegated_heads(&binding);
                    if !matches!(
                        tokio::time::timeout(Duration::from_secs(30), heads).await,
                        Ok(true)
                    ) {
                        tracing::debug!("Could not send heads after host_features");
                    }
                }
                None => {}
            }
            return Ok(true);
        }
        let Ok(call) = MailboxToStation::decode(text.as_bytes()) else {
            crate::cluster::metrics::metrics()
                .mailbox_unread
                .fetch_add(1, Ordering::Relaxed);
            tracing::debug!("Dropping unreadable or wrong-direction mailbox frame");
            return Ok(true);
        };
        let echo = binding.as_ref().is_some_and(|b| self.mailbox_echo(b));
        let (Some(store), Some(binding)) = (store, binding) else {
            let reply = host_mailbox::forbidden(&call, echo).map_err(|_| ())?;
            return self
                .local()
                .send_required(conn, reply.to_string())
                .then_some(true)
                .ok_or(());
        };
        tokio::time::timeout(
            Duration::from_secs(30),
            self.send_mailbox_frame(store, &binding, Some(&call)),
        )
        .await
        .map_err(|_| ())?
        .then_some(true)
        .ok_or(())
    }
}
