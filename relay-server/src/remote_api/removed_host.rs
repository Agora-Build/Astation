//! What a removed host may still read (Atem's projects.md, section 10): the
//! Station refuses its route proof, then answers `membership_fetch` on that link
//! for 60 seconds, up to and including the entry that removed it.
use super::*;
use crate::cluster::local::{CloseRequest, LocalSockets};
use atem_client::{control::MembershipFetch, host_route::verify_removed_host_route};
use axum::extract::ws::Message;
use futures_util::{Stream, StreamExt};
use tokio::sync::watch;

pub(crate) const REMOVED_HOST_READ: std::time::Duration = std::time::Duration::from_secs(60);

/// The device list as it stood when the entry that removed the host was stored.
/// A copy: nothing newer can be read from it, and reading it asks no store.
#[derive(Debug)]
pub(crate) struct Removal(Vec<Entry>);

impl Removal {
    /// `None` unless the core says `message`'s proof is a removed host's.
    pub(super) fn of(
        log: &Membership,
        message: &str,
        nonce: &[u8; 32],
        room: &str,
        atem_id: &str,
    ) -> Option<Self> {
        let message: Value = serde_json::from_str(message).ok()?;
        let proof = message["proof"].to_string();
        let route = verify_removed_host_route(log, proof.as_bytes(), nonce, room, atem_id).ok()?;
        let until = log.entries().iter().take_while(|entry| entry.seq <= route.removed_at_seq);
        Some(Removal(until.cloned().collect()))
    }

    pub(super) fn to_json(&self) -> Value {
        self.0.iter().map(|entry| entry.object().to_json()).collect()
    }

    pub(super) fn from_json(entries: &Value) -> Option<Self> {
        let entry = |value: &Value| Entry::parse_bytes(value.to_string().as_bytes()).ok();
        entries.as_array()?.iter().map(entry).collect::<Option<_>>().map(Removal)
    }

    /// The answer to a `membership_fetch`; `None` for every other frame.
    fn answer(&self, frame: &str) -> Option<String> {
        let call = MembershipFetch::decode(frame.as_bytes()).ok()?;
        let page = delegated::membership_page(&self.0, call.after).ok()?;
        Some(page.to_string())
    }

    /// Runs the refused link until its time is up, it closes, or the relay closes
    /// it. The socket stays a candidate: no room, route or feed knows of it.
    pub(crate) async fn serve<E>(
        self,
        sockets: &LocalSockets,
        connection: &str,
        mut frames: impl Stream<Item = Result<Message, E>> + Unpin,
        close: &mut watch::Receiver<CloseRequest>,
    ) {
        let end = tokio::time::sleep(REMOVED_HOST_READ);
        tokio::pin!(end);
        loop {
            // The end comes first: a host that keeps asking doesn't put it off.
            let frame = tokio::select! {
                biased;
                _ = &mut end => return,
                _ = close.changed() => return,
                frame = frames.next() => frame,
            };
            match frame {
                Some(Ok(Message::Text(text))) => {
                    if let Some(page) = self.answer(&text) {
                        if !sockets.send_required(connection, page) {
                            return;
                        }
                    }
                }
                None | Some(Err(_)) | Some(Ok(Message::Close(_))) => return,
                Some(Ok(_)) => {}
            }
        }
    }
}

#[cfg(test)]
#[path = "removed_host_tests.rs"]
mod tests;
