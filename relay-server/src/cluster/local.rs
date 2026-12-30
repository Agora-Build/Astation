//! This replica's live WebSockets: connection id → sender. The only
//! per-process relay state. The map holds each socket's only sender, so
//! removing an entry ends that socket: its writer flushes what is queued,
//! then closes (exactly how a replaced socket closes today).
//!
//! Each socket's queue is bounded (spec: "Bounded send queues"): at most
//! 1,000 frames or 4 MB. A frame that doesn't fit is dropped (frames are
//! best effort), and a client whose writer has taken no frame for 10 s since
//! its queue stopped taking frames is closed with 1013 (reconnect). `send`
//! never waits, so a slow client can't hold up the bus dispatcher or anyone
//! else.
//!
//! What can be dropped: only frames for a socket whose queue is already
//! full, and that includes control frames (a `relayAck`, or a
//! `relayAuthResult` queued just before a close). A fresh connection's auth
//! frames go to an empty queue and are never dropped. A close code is never
//! lost: it travels on the watch channel, not the queue.
//!
//! Worst case per socket: 4 MB plus one frame, because an empty queue takes
//! any single frame. That frame is at most axum's default WebSocket
//! `max_message_size` (64 MiB), plus the relay's envelope around it.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use tokio::sync::{mpsc, oneshot, watch, Notify};
// Tokio's clock, so paused-time tests drive the stall timer.
use tokio::time::Instant;

pub const MAX_QUEUED_FRAMES: usize = 1000;
pub const MAX_QUEUED_BYTES: usize = 4 * 1024 * 1024;
pub const SLOW_CLIENT_TIMEOUT: Duration = Duration::from_secs(10);
/// Close code for a client too slow to keep up (RFC 6455 "try again later").
pub const CLOSE_SLOW_CLIENT: u16 = 1013;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct QueueLimits {
    pub frames: usize,
    pub bytes: usize,
    /// A queue full this long closes the socket.
    pub stall: Duration,
}

impl Default for QueueLimits {
    fn default() -> Self {
        Self {
            frames: MAX_QUEUED_FRAMES,
            bytes: MAX_QUEUED_BYTES,
            stall: SLOW_CLIENT_TIMEOUT,
        }
    }
}

/// What a socket is, for room-wide operations (expiry, delete, drain).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SocketRole {
    Atem { atem_id: String },
    HostCandidate,
    Astation,
    /// An app's real-time discussion, or one of its tool calls waiting for the app.
    Talk,
}

/// A request to close with this code and reason, sent to the writer.
pub type CloseRequest = Option<(u16, String)>;

/// The payload of a ping asked of a socket outside its keepalive.
pub const PROBE_PING: &[u8] = b"probe";

/// One socket's ping on request: `ask` wakes its writer to send the ping, and
/// its reader calls `answered` on the pong.
#[derive(Default)]
pub struct Probe {
    pub ask: Notify,
    waiting: Mutex<Option<oneshot::Sender<()>>>,
}

impl Probe {
    pub fn answered(&self) {
        let mut waiting = self.waiting.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(waiting) = waiting.take() {
            let _ = waiting.send(());
        }
    }
}

struct LocalConn {
    tx: mpsc::Sender<SocketFrame>,
    queued_bytes: Arc<AtomicUsize>,
    /// Frames the writer has taken off the queue (its progress).
    sent_frames: Arc<AtomicU64>,
    /// Set while frames don't fit (None: the last frame fit, or the writer
    /// has made progress since).
    stall: Option<Stall>,
    close: watch::Sender<CloseRequest>,
    probe: Arc<Probe>,
    code: String,
    role: SocketRole,
}

/// A queue that has stopped taking frames: since when, and how many frames
/// the writer had taken by then. It is stalled only while that count stays
/// the same (a queue held just under the byte cap is as stuck as one at it).
#[derive(Clone, Copy)]
struct Stall {
    since: Instant,
    sent_frames: u64,
}

/// The receiving half, owned by the socket's writer task.
pub struct SocketOutbox {
    pub frames: mpsc::Receiver<SocketFrame>,
    pub close: watch::Receiver<CloseRequest>,
    pub probe: Arc<Probe>,
    pub queued_bytes: Arc<AtomicUsize>,
    sent_frames: Arc<AtomicU64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FrameScope {
    HostRoute,
    DelegatedFeed,
    MailboxHeads,
    MailboxReply,
}

/// Keep the exact authorization checked at enqueue through the socket write.
#[derive(Debug, PartialEq, Eq)]
pub struct SocketFrame {
    pub text: String,
    pub(crate) route: Option<(FrameScope, crate::remote_api::recovery::HostBinding)>,
}

impl std::ops::Deref for SocketFrame {
    type Target = str;
    fn deref(&self) -> &str { &self.text }
}

impl PartialEq<String> for SocketFrame {
    fn eq(&self, other: &String) -> bool { self.text == *other }
}

impl SocketOutbox {
    /// The writer took `frame` off the queue.
    pub fn sent(&self, frame: &str) {
        self.queued_bytes.fetch_sub(frame.len(), Ordering::Relaxed);
        self.sent_frames.fetch_add(1, Ordering::Relaxed);
    }
}

#[derive(Clone, Default)]
pub struct LocalSockets {
    conns: Arc<Mutex<HashMap<String, LocalConn>>>,
    limits: QueueLimits,
    /// Clients closed for being too slow, since start (Task 33's metrics).
    slow_closed: Arc<AtomicU64>,
}

impl LocalSockets {
    pub(crate) fn role(&self, connection_id: &str) -> Option<SocketRole> {
        self.lock().get(connection_id).map(|connection| connection.role.clone())
    }
    pub(crate) fn set_role(&self, connection_id: &str, role: SocketRole) {
        if let Some(connection) = self.lock().get_mut(connection_id) { connection.role = role; }
    }
    pub fn new() -> Self {
        Self::default()
    }

    // Production uses the defaults; tests shrink the limits.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn with_limits(limits: QueueLimits) -> Self {
        Self {
            limits,
            ..Self::default()
        }
    }

    fn lock(&self) -> MutexGuard<'_, HashMap<String, LocalConn>> {
        self.conns.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn register(&self, connection_id: &str, code: &str, role: SocketRole) -> SocketOutbox {
        let (tx, frames) = mpsc::channel(self.limits.frames);
        let (close, close_rx) = watch::channel(None);
        let queued_bytes = Arc::new(AtomicUsize::new(0));
        let sent_frames = Arc::new(AtomicU64::new(0));
        let probe = Arc::new(Probe::default());
        self.lock().insert(
            connection_id.to_string(),
            LocalConn {
                tx,
                queued_bytes: queued_bytes.clone(),
                sent_frames: sent_frames.clone(),
                stall: None,
                close,
                probe: probe.clone(),
                code: code.to_string(),
                role,
            },
        );
        SocketOutbox {
            frames,
            close: close_rx,
            probe,
            queued_bytes,
            sent_frames,
        }
    }

    /// Whether the connection answers a ping within `wait`: it is still here,
    /// and its client still reads and writes. A pong that came before the ask
    /// doesn't count.
    pub async fn answers(&self, connection_id: &str, wait: Duration) -> bool {
        let probe = self.lock().get(connection_id).map(|c| c.probe.clone());
        let Some(probe) = probe else {
            return false;
        };
        let (waiting, answered) = oneshot::channel();
        *probe.waiting.lock().unwrap_or_else(|e| e.into_inner()) = Some(waiting);
        probe.ask.notify_one();
        matches!(tokio::time::timeout(wait, answered).await, Ok(Ok(())))
    }

    /// Queue a frame without waiting. False when the connection is not (or
    /// no longer) here, or its queue is full: the frame is dropped, and a
    /// queue full for `stall` closes the socket with 1013.
    pub fn send(&self, connection_id: &str, frame: String) -> bool {
        self.enqueue(connection_id, SocketFrame { text: frame, route: None })
    }

    fn enqueue(&self, connection_id: &str, frame: SocketFrame) -> bool {
        let mut conns = self.lock();
        let Some(conn) = conns.get_mut(connection_id) else {
            return false;
        };
        let len = frame.len();
        let queued = conn.queued_bytes.load(Ordering::Relaxed);
        // An empty queue takes any one frame, so a frame larger than the
        // byte cap is still delivered (alone) rather than never.
        if queued == 0 || queued + len <= self.limits.bytes {
            conn.queued_bytes.fetch_add(len, Ordering::Relaxed);
            match conn.tx.try_send(frame) {
                Ok(()) => {
                    conn.stall = None;
                    return true;
                }
                Err(mpsc::error::TrySendError::Closed(_)) => {
                    conn.queued_bytes.fetch_sub(len, Ordering::Relaxed);
                    return false;
                }
                Err(mpsc::error::TrySendError::Full(_)) => {
                    conn.queued_bytes.fetch_sub(len, Ordering::Relaxed);
                }
            }
        }
        // The frame doesn't fit: start the stall, restart it if the writer
        // has made progress since, or close a client stalled for too long.
        let sent_frames = conn.sent_frames.load(Ordering::Relaxed);
        let stalled_too_long = match conn.stall {
            Some(stall) if stall.sent_frames == sent_frames => {
                stall.since.elapsed() >= self.limits.stall
            }
            _ => {
                conn.stall = Some(Stall {
                    since: Instant::now(),
                    sent_frames,
                });
                false
            }
        };
        if stalled_too_long {
            let conn = conns.remove(connection_id);
            drop(conns);
            if let Some(conn) = conn {
                self.close_slow(conn);
            }
        }
        false
    }

    /// A ciphertext gap is a connection failure, never a best-effort frame drop.
    pub fn send_required(&self, connection_id: &str, frame: String) -> bool {
        if self.send(connection_id, frame) { return true; }
        self.close_with(connection_id, CLOSE_SLOW_CLIENT, "r9 queue unavailable");
        false
    }

    pub(crate) fn send_scoped(&self, binding: &crate::remote_api::recovery::HostBinding, scope: FrameScope, text: String) -> bool {
        if self.enqueue(&binding.connection.conn, SocketFrame { text, route: Some((scope, binding.clone())) }) { return true; }
        self.close_with(&binding.connection.conn, CLOSE_SLOW_CLIENT, "r9 queue unavailable");
        false
    }

    fn close_slow(&self, conn: LocalConn) {
        self.slow_closed.fetch_add(1, Ordering::Relaxed);
        crate::cluster::metrics::metrics()
            .slow_client_closes
            .fetch_add(1, Ordering::Relaxed);
        tracing::warn!(
            "Closing a slow relay client (send queue full for {:?})",
            self.limits.stall
        );
        let _ = conn
            .close
            .send(Some((CLOSE_SLOW_CLIENT, "client too slow".to_string())));
    }

    /// Close clients whose writer has taken no frame for `stall` since
    /// their queue stopped taking frames, while no new frame arrived; forget
    /// the stall of clients that made progress. Returns how many were closed.
    pub fn sweep_slow(&self) -> usize {
        let mut conns = self.lock();
        let mut stalled = Vec::new();
        for (id, conn) in conns.iter_mut() {
            let Some(stall) = conn.stall else {
                continue;
            };
            let progressed = conn.sent_frames.load(Ordering::Relaxed) != stall.sent_frames
                || conn.queued_bytes.load(Ordering::Relaxed) == 0;
            if progressed {
                conn.stall = None;
            } else if stall.since.elapsed() >= self.limits.stall {
                stalled.push(id.clone());
            }
        }
        let closed: Vec<LocalConn> = stalled.iter().filter_map(|id| conns.remove(id)).collect();
        drop(conns);
        let count = closed.len();
        for conn in closed {
            self.close_slow(conn);
        }
        count
    }

    /// Clients closed for being too slow since start.
    // Task 33 (metrics).
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn slow_client_closes(&self) -> u64 {
        self.slow_closed.load(Ordering::Relaxed)
    }

    pub fn contains(&self, connection_id: &str) -> bool {
        self.lock().contains_key(connection_id)
    }

    /// Drop the connection's sender: its writer flushes queued frames and
    /// closes without a close code (a replaced or evicted socket, as today).
    pub fn evict(&self, connection_id: &str) -> bool {
        self.lock().remove(connection_id).is_some()
    }

    /// Close with an explicit close code (1012 drain, 1013 try again later).
    pub fn close_with(&self, connection_id: &str, code: u16, reason: &str) -> bool {
        match self.lock().remove(connection_id) {
            Some(conn) => {
                let _ = conn.close.send(Some((code, reason.to_string())));
                true
            }
            None => false,
        }
    }

    pub fn connections_in_room(&self, code: &str) -> Vec<(String, SocketRole)> {
        self.lock()
            .iter()
            .filter(|(_, conn)| conn.code == code)
            .map(|(id, conn)| (id.clone(), conn.role.clone()))
            .collect()
    }

    fn codes_where(&self, astation: bool) -> Vec<String> {
        let codes: BTreeSet<String> = self
            .lock()
            .values()
            .filter(|conn| if astation { conn.role == SocketRole::Astation }
                else { matches!(conn.role, SocketRole::Atem { .. }) })
            .map(|conn| conn.code.clone())
            .collect();
        codes.into_iter().collect()
    }

    /// Room codes where this replica holds an Astation socket (owner or pending).
    pub fn codes_with_astations(&self) -> Vec<String> {
        self.codes_where(true)
    }

    /// Room codes where this replica holds an Atem socket.
    pub fn codes_with_atems(&self) -> Vec<String> {
        self.codes_where(false)
    }

    /// Rooms with at least one socket on this replica.
    pub fn room_count(&self) -> usize {
        self.lock()
            .values()
            .filter(|conn| conn.role != SocketRole::Talk)
            .map(|conn| conn.code.as_str())
            .collect::<HashSet<_>>()
            .len()
    }

    /// Every socket on this replica (drain closes them all).
    pub fn connection_ids(&self) -> Vec<String> {
        self.lock().keys().cloned().collect()
    }

    /// (Atem sockets, Astation sockets) on this replica.
    pub fn count_by_role(&self) -> (usize, usize) {
        let conns = self.lock();
        let astations = conns
            .values()
            .filter(|conn| conn.role == SocketRole::Astation)
            .count();
        let talks = conns.values().filter(|conn| conn.role == SocketRole::Talk).count();
        (conns.len() - astations - talks, astations)
    }

    // Only tests use it; kept as the clippy len_without_is_empty pair of is_empty.
    #[allow(dead_code)]
    pub fn len(&self) -> usize {
        self.lock().len()
    }

    // Only tests use it (the drain test asserts it).
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn is_empty(&self) -> bool {
        self.lock().is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn frames_reach_a_registered_socket_only() {
        let local = LocalSockets::new();
        let mut outbox = local.register("c1", "room", SocketRole::Astation);
        assert!(local.send("c1", "hello".into()));
        assert!(!local.send("c2", "nobody".into()));
        assert_eq!(outbox.frames.recv().await.as_deref(), Some("hello"));
    }

    #[tokio::test]
    async fn answers_only_a_ping_asked_of_it_while_it_is_here() {
        let local = LocalSockets::new();
        let outbox = local.register("a", "room", SocketRole::HostCandidate);
        let wait = Duration::from_millis(50);
        // A silent client, and a pong that came before the ask.
        outbox.probe.answered();
        assert!(!local.answers("a", wait).await);
        // The writer sends the ping it is asked for, and the reader reports the pong.
        let probe = outbox.probe.clone();
        let client = tokio::spawn(async move {
            loop {
                probe.ask.notified().await;
                probe.answered();
            }
        });
        assert!(local.answers("a", wait).await);
        local.evict("a");
        assert!(!local.answers("a", wait).await);
        client.abort();
    }

    #[tokio::test]
    async fn evict_flushes_queued_frames_then_ends() {
        let local = LocalSockets::new();
        let mut outbox = local.register("c1", "room", SocketRole::Astation);
        local.send("c1", "last".into());
        assert!(local.evict("c1"));
        assert!(!local.contains("c1"));
        assert_eq!(outbox.frames.recv().await.as_deref(), Some("last"));
        assert_eq!(outbox.frames.recv().await, None);
        assert!(outbox.close.changed().await.is_err(), "evict sends no close code");
    }

    #[tokio::test]
    async fn close_with_carries_the_code() {
        let local = LocalSockets::new();
        let mut outbox = local.register("c1", "room", SocketRole::Astation);
        assert!(local.close_with("c1", 1012, "restart"));
        assert!(outbox.close.changed().await.is_ok());
        assert_eq!(*outbox.close.borrow(), Some((1012, "restart".to_string())));
        assert!(!local.close_with("c1", 1012, "again"), "already gone");
    }

    #[test]
    fn room_and_role_queries() {
        let local = LocalSockets::new();
        let _a = local.register("a1", "room-a", SocketRole::Astation);
        let _b = local.register("t1", "room-a", SocketRole::Atem { atem_id: "atem-1".into() });
        let _c = local.register("t2", "room-b", SocketRole::Atem { atem_id: "atem-2".into() });
        assert_eq!(local.codes_with_astations(), vec!["room-a".to_string()]);
        assert_eq!(
            local.codes_with_atems(),
            vec!["room-a".to_string(), "room-b".to_string()]
        );
        let mut in_a: Vec<String> = local
            .connections_in_room("room-a")
            .into_iter()
            .map(|(id, _)| id)
            .collect();
        in_a.sort();
        assert_eq!(in_a, vec!["a1".to_string(), "t1".to_string()]);
        assert_eq!(local.count_by_role(), (2, 1));
        assert_eq!(local.len(), 3);
        assert_eq!(local.room_count(), 2);
        let mut ids = local.connection_ids();
        ids.sort();
        assert_eq!(ids, vec!["a1".to_string(), "t1".to_string(), "t2".to_string()]);
    }

    use std::time::Duration;

    #[tokio::test]
    async fn a_full_queue_drops_frames_and_a_stalled_client_is_closed() {
        let local = LocalSockets::with_limits(QueueLimits {
            frames: 2,
            bytes: 1024,
            stall: Duration::from_millis(100),
        });
        let mut outbox = local.register("slow", "room", SocketRole::Astation);
        assert!(local.send("slow", "1".into()));
        assert!(local.send("slow", "2".into()));
        assert!(!local.send("slow", "3".into()), "queue full: dropped");
        assert!(local.contains("slow"), "not yet stalled for long");
        tokio::time::sleep(Duration::from_millis(150)).await;
        assert!(!local.send("slow", "4".into()));
        assert!(!local.contains("slow"), "full for longer than the stall limit");
        assert!(outbox.close.changed().await.is_ok());
        assert_eq!(
            *outbox.close.borrow(),
            Some((CLOSE_SLOW_CLIENT, "client too slow".to_string()))
        );
        assert_eq!(local.slow_client_closes(), 1);
        // Process-wide counter: other tests may close slow clients too.
        assert!(
            crate::cluster::metrics::metrics()
                .slow_client_closes
                .load(Ordering::Relaxed)
                >= 1
        );
    }

    #[tokio::test]
    async fn the_byte_cap_counts_bytes_until_the_writer_takes_them() {
        let local = LocalSockets::with_limits(QueueLimits {
            frames: 100,
            bytes: 10,
            stall: Duration::from_secs(60),
        });
        let mut outbox = local.register("c", "room", SocketRole::Astation);
        assert!(local.send("c", "12345678".into()));
        assert!(!local.send("c", "abc".into()), "8 + 3 bytes > 10");
        let frame = outbox.frames.recv().await.unwrap();
        outbox.sent(&frame);
        assert!(local.send("c", "abc".into()));
    }

    #[tokio::test]
    async fn one_oversized_frame_still_goes_to_an_empty_queue() {
        let local = LocalSockets::with_limits(QueueLimits {
            frames: 100,
            bytes: 10,
            stall: Duration::from_secs(60),
        });
        let mut outbox = local.register("c", "room", SocketRole::Astation);
        assert!(local.send("c", "x".repeat(20)), "an empty queue takes any one frame");
        assert!(!local.send("c", "y".into()), "but nothing after it until it is sent");
        let frame = outbox.frames.recv().await.unwrap();
        outbox.sent(&frame);
        assert_eq!(outbox.queued_bytes.load(Ordering::Relaxed), 0);
        assert!(local.send("c", "y".into()));
    }

    #[tokio::test]
    async fn sweep_closes_only_clients_that_stay_full() {
        let limits = QueueLimits { frames: 1, bytes: 1024, stall: Duration::from_millis(50) };
        let local = LocalSockets::with_limits(limits);
        let _stuck = local.register("stuck", "room", SocketRole::Astation);
        let mut caught_up = local.register("caught-up", "room", SocketRole::Astation);
        for id in ["stuck", "caught-up"] {
            assert!(local.send(id, "a".into()));
            assert!(!local.send(id, "b".into()), "full");
        }
        // One client drains its queue; the other doesn't.
        let frame = caught_up.frames.recv().await.unwrap();
        caught_up.sent(&frame);
        tokio::time::sleep(Duration::from_millis(80)).await;
        assert_eq!(local.sweep_slow(), 1);
        assert!(!local.contains("stuck"));
        assert!(local.contains("caught-up"));
        assert_eq!(local.slow_client_closes(), 1);
    }

    #[tokio::test(start_paused = true)]
    async fn the_stall_timer_restarts_when_the_queue_drains() {
        let local = LocalSockets::with_limits(QueueLimits {
            frames: 1,
            bytes: 1024,
            stall: Duration::from_millis(100),
        });
        let mut outbox = local.register("c", "room", SocketRole::Astation);
        assert!(local.send("c", "a".into()));
        assert!(!local.send("c", "b".into()), "full: the stall timer starts");
        tokio::time::sleep(Duration::from_millis(80)).await;
        let frame = outbox.frames.recv().await.unwrap();
        outbox.sent(&frame);
        assert!(local.send("c", "c".into()), "drained below the cap: fits again");
        assert!(!local.send("c", "d".into()), "full again: a new stall timer");
        tokio::time::sleep(Duration::from_millis(40)).await;
        // 120 ms since the queue first filled, 40 ms since it last did.
        assert!(!local.send("c", "e".into()));
        assert_eq!(local.sweep_slow(), 0);
        assert!(local.contains("c"), "the stall restarted when the queue drained");
        tokio::time::sleep(Duration::from_millis(70)).await;
        assert!(!local.send("c", "f".into()));
        assert!(!local.contains("c"), "full for 110 ms on the new timer");
    }

    #[tokio::test(start_paused = true)]
    async fn a_slow_client_never_blocks_delivery_to_others() {
        // The bus dispatcher's path: one deliver fanned out to every socket.
        let local = LocalSockets::new();
        let _stuck = local.register("stuck", "room", SocketRole::Astation);
        let mut healthy = local.register("healthy", "room", SocketRole::Astation);
        let deliver = |local: &LocalSockets, n: usize| {
            crate::cluster::bus::apply_inbox(
                local,
                crate::cluster::bus::InboxMessage::Deliver {
                    connection_ids: vec!["stuck".into(), "healthy".into()],
                    frame: format!("frame-{n}"),
                },
            )
        };
        let mut received = 0;
        // Bounded in (paused) time: a blocking send would never finish and
        // the timeout would fire.
        tokio::time::timeout(Duration::from_secs(1), async {
            for n in 0..5 * MAX_QUEUED_FRAMES {
                deliver(&local, n);
                while let Ok(frame) = healthy.frames.try_recv() {
                    healthy.sent(&frame);
                    received += 1;
                }
            }
        })
        .await
        .expect("delivery never waits on a full queue");
        assert_eq!(received, 5 * MAX_QUEUED_FRAMES, "the healthy client got every frame");
        assert!(local.contains("stuck"), "full, but not yet for 10 s");

        tokio::time::sleep(SLOW_CLIENT_TIMEOUT).await;
        deliver(&local, 0);
        assert!(!local.contains("stuck"), "full for 10 s: closed");
        assert!(local.contains("healthy"));
        assert_eq!(healthy.frames.try_recv().as_deref(), Ok("frame-0"));
        assert_eq!(local.slow_client_closes(), 1);
    }

    #[tokio::test]
    async fn the_byte_cap_stalls_a_client_too() {
        let local = LocalSockets::with_limits(QueueLimits {
            frames: 100,
            bytes: 4,
            stall: Duration::from_millis(30),
        });
        let _outbox = local.register("c", "room", SocketRole::Astation);
        assert!(local.send("c", "1234".into()));
        assert!(!local.send("c", "5".into()));
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(local.sweep_slow(), 1, "full by bytes for longer than the stall");
        assert!(!local.contains("c"));
    }

    /// A queue held just under the byte cap (each new frame too big to fit)
    /// with no writer progress is stalled, and the sweep closes it.
    #[tokio::test(start_paused = true)]
    async fn a_client_stalled_just_under_the_byte_cap_is_closed() {
        let local = LocalSockets::with_limits(QueueLimits {
            frames: 100,
            bytes: 10,
            stall: Duration::from_secs(10),
        });
        let mut outbox = local.register("c", "room", SocketRole::Astation);
        assert!(local.send("c", "123456".into()), "6 bytes queued, never drained");
        let mut closed_after = None;
        for second in 1..=15 {
            assert!(!local.send("c", "abcde".into()), "6 + 5 > 10: rejected");
            tokio::time::sleep(Duration::from_secs(1)).await;
            if local.sweep_slow() == 1 {
                closed_after = Some(second);
                break;
            }
        }
        assert_eq!(closed_after, Some(10), "closed once stalled for 10 s");
        assert!(!local.contains("c"));
        assert!(outbox.close.changed().await.is_ok());
        assert_eq!(
            *outbox.close.borrow(),
            Some((CLOSE_SLOW_CLIENT, "client too slow".to_string()))
        );
        assert_eq!(local.slow_client_closes(), 1);
    }

    /// A slow client whose writer keeps taking frames is never closed,
    /// even though its queue is refilled to the cap as fast as it drains.
    #[tokio::test(start_paused = true)]
    async fn a_slow_but_progressing_client_is_not_closed() {
        let local = LocalSockets::with_limits(QueueLimits {
            frames: 2,
            bytes: 1024,
            stall: Duration::from_secs(10),
        });
        let mut outbox = local.register("c", "room", SocketRole::Astation);
        for second in 0..60 {
            // Fill to the cap; the rest is rejected.
            while local.send("c", format!("{second}")) {}
            assert!(!local.send("c", "extra".into()));
            tokio::time::sleep(Duration::from_secs(1)).await;
            local.sweep_slow();
            // The writer takes one frame a second.
            let frame = outbox.frames.try_recv().expect("queued");
            outbox.sent(&frame);
        }
        assert!(local.contains("c"), "progressing, so never closed");
        assert_eq!(local.slow_client_closes(), 0);
    }

    #[test]
    fn default_limits_match_the_spec() {
        assert_eq!(
            QueueLimits::default(),
            QueueLimits { frames: 1000, bytes: 4 * 1024 * 1024, stall: Duration::from_secs(10) }
        );
        assert_eq!(CLOSE_SLOW_CLIENT, 1013);
    }
}
