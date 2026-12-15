//! Pass-through r9 handles a room owner opens over its socket. Atem never sees
//! room presence, so when that socket ends the relay closes each handle the
//! owner left open (session-v1 "Scope of a handle").
use super::*;
use crate::remote_api::channels::Envelope;
use std::collections::HashSet;

/// Per owner socket; the same bound a routed host socket keeps.
const MAX_OWNER_CHANNELS: usize = 1024;

type Open = HashSet<(ConnRef, String)>;

#[derive(Default)]
pub(super) struct OwnerChannels(std::sync::Mutex<HashMap<String, Open>>);

impl OwnerChannels {
    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<String, Open>> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// False when the owner already holds the bound.
    fn open(&self, owner: &str, host: &ConnRef, handle: &str) -> bool {
        let mut owners = self.lock();
        let open = owners.entry(owner.to_owned()).or_default();
        let key = (host.clone(), handle.to_owned());
        if open.len() >= MAX_OWNER_CHANNELS && !open.contains(&key) {
            return false;
        }
        open.insert(key);
        true
    }

    /// `handle: None` forgets every handle on `host` (its socket ended).
    pub(super) fn closed(&self, owner: &str, host: &ConnRef, handle: Option<&str>) {
        let mut owners = self.lock();
        let Some(open) = owners.get_mut(owner) else { return };
        match handle {
            Some(handle) => {
                open.remove(&(host.clone(), handle.to_owned()));
            }
            None => open.retain(|(on, _)| on != host),
        }
        if open.is_empty() {
            owners.remove(owner);
        }
    }

    fn take(&self, owner: &str) -> Open {
        self.lock().remove(owner).unwrap_or_default()
    }

    #[cfg(test)]
    pub(super) fn count(&self) -> usize {
        self.lock().values().map(HashSet::len).sum()
    }
}

/// The Station's own broker and recovery-probe handles are never the owner's.
fn reserved(handle: &str) -> bool {
    handle.starts_with("rc_") || handle.starts_with("rp_")
}

impl RelayHub {
    /// Forward one owner channel frame to `target`, remembering the handles it opens.
    pub(super) async fn forward_owner_channel(
        &self,
        owner: &str,
        target: &ConnRef,
        payload: &serde_json::Value,
        frame: &str,
    ) {
        let tracked = matches!(payload["event"].as_str(), Some("open" | "close"))
            .then(|| Envelope::parse(frame))
            .flatten()
            .filter(|envelope| !reserved(&envelope.channel));
        let owners = &self.inner.owner_channels;
        match tracked {
            // Tracked before delivery: the host may answer with a close at once.
            Some(open) if open.event() == "open" => {
                if !owners.open(owner, target, &open.channel) {
                    tracing::debug!("Dropped an owner channel open over the per-socket bound");
                    return;
                }
                if !self.deliver_channel(target, frame.to_owned()).await {
                    owners.closed(owner, target, Some(&open.channel));
                }
            }
            Some(close) => {
                owners.closed(owner, target, Some(&close.channel));
                let _ = self.deliver_channel(target, frame.to_owned()).await;
            }
            None => {
                let _ = self.deliver_channel(target, frame.to_owned()).await;
            }
        }
    }

    /// `host` closed `handle`, or its socket ended (`None`): the owner no longer holds it.
    pub(super) async fn owner_channel_closed(&self, owner: &ConnRef, host: &ConnRef, handle: Option<&str>) {
        if owner.replica == self.inner.replica_id {
            self.inner.owner_channels.closed(&owner.conn, host, handle);
            return;
        }
        let message = InboxMessage::OwnerChannelClosed {
            owner: owner.conn.clone(),
            host: host.clone(),
            handle: handle.map(str::to_owned),
        };
        if let Err(error) = self.inner.bus.send_inbox(&owner.replica, message).await {
            tracing::debug!("Could not tell replica {} an owner channel closed: {}", owner.replica, error);
        }
    }

    /// The owner's socket ended or was replaced: close each handle it left open.
    pub(super) async fn close_owner_channels(&self, owner: &str) {
        let open = self.inner.owner_channels.take(owner);
        let closes = open.into_iter().map(|(host, handle)| async move {
            let close = serde_json::json!({"type":"channel","event":"close","channel":handle,"reason":"closed"});
            let _ = self.deliver_channel(&host, close.to_string()).await;
        });
        futures_util::future::join_all(closes).await;
    }

    #[cfg(test)]
    pub(crate) fn owner_channel_count(&self) -> usize {
        self.inner.owner_channels.count()
    }
}

#[cfg(test)]
mod tests;
