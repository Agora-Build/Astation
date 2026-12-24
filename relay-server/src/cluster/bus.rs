//! Replica-to-replica delivery (spec: "Redis keys" → channels).
//! `relay:inbox:<replica_id>` carries `InboxMessage`s for one replica's
//! sockets; `relay:broadcast` carries `BroadcastMessage`s for all replicas.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};

use super::local::LocalSockets;
use super::StoreError;

/// Largest inbox message (serialized, so including JSON escaping of the
/// frame) published to another replica. Bigger client frames are dropped
/// with a warning and counted (`relay_bus_oversize_dropped_total`): Valkey
/// disconnects a subscriber whose pub/sub output buffer passes its
/// `client-output-buffer-limit pubsub` (hard 32 MB by default), which would
/// cost that replica every message until it resubscribes. Frames between
/// sockets on one replica are not affected.
pub const BUS_MAX_FRAME_BYTES: usize = 8 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum InboxMessage {
    /// Carrier A replacement cannot evict an independently proved connection.
    CloseUnproved { connection_id: String },
    /// A new link of its host replaced this proved one: its replica pings it
    /// once, marks the host if it still answers, then evicts it.
    RetireHostLink { connection_id: String },
    /// Owner-bound verification completion, checked again on the host replica.
    VerificationDeliver { room: String, connection_id: String, owner: super::ConnRef, frame: String },
    /// r9 ciphertext cannot be silently dropped. Acknowledge queue admission or fail the route.
    ChannelDeliver { connection_id: String, frame: String, reply_to: String, delivery: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        owner_route: Option<crate::remote_api::recovery::OwnerRoute> },
    ChannelDelivered { delivery: String, accepted: bool },
    /// A host socket closed these exact channel handles while suspended.
    RetireChannels { source: super::ConnRef, handles: Vec<String> },
    ChannelReply { handle: String, source: super::ConnRef, frame: String, reply_to: String, delivery: String },
    /// A host closed a handle the owner opened, or its socket ended (`handle: None`).
    OwnerChannelClosed { owner: String, host: super::ConnRef, handle: Option<String> },
    /// Queue `frame` on each listed local connection (one publish per
    /// target replica, fanned out there).
    Deliver {
        connection_ids: Vec<String>,
        frame: String,
    },
    /// End a connection. `code: None` evicts it (queued frames flushed,
    /// plain close: a replaced socket today); `Some(c)` sends close code `c`.
    Close {
        connection_id: String,
        code: Option<u16>,
        reason: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "kebab-case")]
pub enum BroadcastMessage {
    /// A durable append completed. Each replica re-reads its own authorized links.
    DelegatedChanged { source_replica: String },
    #[cfg(feature = "host-senders")]
    HostMailStored { source_replica: String, genesis: String, host: String, generation: u64 },
    /// An Astation key was registered, replaced or deleted: re-read it.
    KeyChanged { astation_id: String },
    /// A room's directory entry changed: drop any cached copy.
    RoomChanged { code: String },
    /// One public signed head answering a recovery-only challenge.
    RecoveryProbe { handle: String, connection: String, frame: serde_json::Value },
}

/// An inbox message whose serialized size (`payload_len`) is over
/// BUS_MAX_FRAME_BYTES must not be published: warn (masked ids), count it,
/// and say so.
pub fn drop_if_oversize(replica_id: &str, message: &InboxMessage, payload_len: usize) -> bool {
    if payload_len <= BUS_MAX_FRAME_BYTES {
        return false;
    }
    let targets: Vec<String> = match message {
        InboxMessage::ChannelDeliver { connection_id, .. }
        | InboxMessage::VerificationDeliver { connection_id, .. } => vec![crate::relay::mask_code(connection_id)],
        InboxMessage::ChannelDelivered { .. } | InboxMessage::ChannelReply { .. } | InboxMessage::RetireChannels { .. }
        | InboxMessage::OwnerChannelClosed { .. } => vec![],
        InboxMessage::Deliver { connection_ids, .. } => {
            connection_ids.iter().map(|id| crate::relay::mask_code(id)).collect()
        }
        InboxMessage::Close { connection_id, .. } | InboxMessage::CloseUnproved { connection_id }
        | InboxMessage::RetireHostLink { connection_id } => vec![crate::relay::mask_code(connection_id)],
    };
    tracing::warn!(
        "Dropped a {}-byte frame for connection(s) {} on replica {}: over the {}-byte bus limit",
        payload_len,
        targets.join(", "),
        replica_id,
        BUS_MAX_FRAME_BYTES
    );
    super::metrics::metrics()
        .bus_oversize_dropped
        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    true
}

/// Apply an inbox message to this replica's sockets.
pub fn apply_inbox(local: &LocalSockets, message: InboxMessage) {
    match message {
        InboxMessage::ChannelDeliver { .. } | InboxMessage::ChannelDelivered { .. } | InboxMessage::ChannelReply { .. } | InboxMessage::RetireChannels { .. } | InboxMessage::CloseUnproved { .. }
        | InboxMessage::VerificationDeliver { .. } | InboxMessage::OwnerChannelClosed { .. } => {
            // Requires the hub's r9 broker; dispatched before this legacy socket handler.
        }
        InboxMessage::Deliver { connection_ids, frame } => {
            for connection_id in connection_ids {
                local.send(&connection_id, frame.clone());
            }
        }
        // Without the hub there is no ping: the link goes as a replaced socket does.
        InboxMessage::Close { connection_id, code: None, .. } | InboxMessage::RetireHostLink { connection_id } => {
            local.evict(&connection_id);
        }
        InboxMessage::Close { connection_id, code: Some(code), reason } => {
            local.close_with(&connection_id, code, &reason);
        }
    }
}

#[async_trait]
pub trait ReplicaBus: Send + Sync {
    fn backend_name(&self) -> &'static str;
    /// Publish to one replica's inbox.
    async fn send_inbox(&self, replica_id: &str, message: InboxMessage) -> Result<(), StoreError>;
    /// Publish to every replica (including this one).
    async fn broadcast(&self, message: BroadcastMessage) -> Result<(), StoreError>;
}

/// Single-instance bus: this replica's inbox is applied directly and there
/// is no other replica to reach.
pub struct LoopbackBus {
    replica_id: String,
    local: LocalSockets,
}

impl LoopbackBus {
    pub fn new(replica_id: &str, local: LocalSockets) -> Self {
        Self {
            replica_id: replica_id.to_string(),
            local,
        }
    }
}

#[async_trait]
impl ReplicaBus for LoopbackBus {
    fn backend_name(&self) -> &'static str {
        "memory"
    }

    async fn send_inbox(&self, replica_id: &str, message: InboxMessage) -> Result<(), StoreError> {
        if replica_id == self.replica_id {
            apply_inbox(&self.local, message);
        } else {
            tracing::debug!("No replica {} in single-instance mode; message dropped", replica_id);
        }
        Ok(())
    }

    async fn broadcast(&self, _message: BroadcastMessage) -> Result<(), StoreError> {
        Ok(())
    }
}

/// What a replica's bus subscription delivers to it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BusEvent {
    Inbox(InboxMessage),
    Broadcast(BroadcastMessage),
    /// The subscription was lost and re-established: anything published
    /// in between was missed.
    Resubscribed,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cluster::local::SocketRole;
    use serde_json::json;

    #[test]
    fn messages_have_the_documented_shape() {
        let deliver = InboxMessage::Deliver {
            connection_ids: vec!["c1".into(), "c2".into()],
            frame: "{}".into(),
        };
        assert_eq!(
            serde_json::to_value(&deliver).unwrap(),
            json!({"type":"deliver","connection_ids":["c1","c2"],"frame":"{}"})
        );
        let close = InboxMessage::Close {
            connection_id: "c1".into(),
            code: Some(1012),
            reason: "restart".into(),
        };
        assert_eq!(
            serde_json::to_value(&close).unwrap(),
            json!({"type":"close","connection_id":"c1","code":1012,"reason":"restart"})
        );
        let evict = InboxMessage::Close {
            connection_id: "c1".into(),
            code: None,
            reason: String::new(),
        };
        assert_eq!(
            serde_json::to_value(&evict).unwrap(),
            json!({"type":"close","connection_id":"c1","code":null,"reason":""})
        );
        assert_eq!(
            serde_json::to_value(BroadcastMessage::KeyChanged { astation_id: "a".into() }).unwrap(),
            json!({"type":"key-changed","astation_id":"a"})
        );
        assert_eq!(
            serde_json::to_value(BroadcastMessage::RoomChanged { code: "X".into() }).unwrap(),
            json!({"type":"room-changed","code":"X"})
        );
        assert_eq!(
            serde_json::to_value(InboxMessage::RetireHostLink { connection_id: "c1".into() }).unwrap(),
            json!({"type":"retire-host-link","connection_id":"c1"})
        );
        let parsed: InboxMessage = serde_json::from_value(serde_json::to_value(&deliver).unwrap()).unwrap();
        assert_eq!(parsed, deliver);
    }

    #[tokio::test]
    async fn loopback_applies_its_own_inbox() {
        let local = LocalSockets::new();
        let bus = LoopbackBus::new("local", local.clone());
        let mut a = local.register("a", "room", SocketRole::Astation);
        let mut b = local.register("b", "room", SocketRole::Astation);

        bus.send_inbox(
            "local",
            InboxMessage::Deliver {
                connection_ids: vec!["a".into(), "b".into()],
                frame: "x".into(),
            },
        )
        .await
        .unwrap();
        assert_eq!(a.frames.recv().await.as_deref(), Some("x"));
        assert_eq!(b.frames.recv().await.as_deref(), Some("x"));

        bus.send_inbox(
            "local",
            InboxMessage::Close { connection_id: "a".into(), code: None, reason: String::new() },
        )
        .await
        .unwrap();
        assert!(!local.contains("a"));

        bus.send_inbox(
            "local",
            InboxMessage::Close { connection_id: "b".into(), code: Some(1012), reason: "restart".into() },
        )
        .await
        .unwrap();
        assert!(b.close.changed().await.is_ok());
        assert_eq!(*b.close.borrow(), Some((1012, "restart".to_string())));

        // Single-instance mode has no other replica and nobody to broadcast to.
        bus.send_inbox(
            "elsewhere",
            InboxMessage::Deliver { connection_ids: vec!["zzz".into()], frame: "x".into() },
        )
        .await
        .unwrap();
        bus.broadcast(BroadcastMessage::KeyChanged { astation_id: "a".into() })
            .await
            .unwrap();
        assert_eq!(bus.backend_name(), "memory");
    }
}
