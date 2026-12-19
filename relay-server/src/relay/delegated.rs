use super::*;
use crate::cluster::local::FrameScope;
use crate::remote_api::recovery::{
    custody::{self, Unavailable, LIVE_PUTS},
    delegated::Fault,
    HostBinding, RecoveryStore,
};
use atem_client::control::{CallRefused, CustodyPut, CustodyPutResult, RefusalCode, RefusedCall, ToStation};
use atem_client::custody::PutAnswer;
use futures_util::StreamExt;

/// A link generation's custody state: whether the Station sent it `heads`
/// (O20: no put is answered before), and its puts in progress (M6, counted
/// apart from mailbox puts).
#[derive(Default)]
pub(super) struct CustodyLink {
    heads: bool,
    live: Arc<AtomicUsize>,
}

struct LivePut(Arc<AtomicUsize>);

impl Drop for LivePut {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

impl RelayHub {
    pub(crate) fn spawn_delegated_heads(&self) -> tokio::task::JoinHandle<()> {
        let hub = self.clone();
        tokio::spawn(async move {
            let Some(store) = hub.inner.recovery.get() else {
                return;
            };
            let mut changes = store.delegated_changes();
            let mut interval = tokio::time::interval(Duration::from_secs(30));
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                let selected = tokio::select! {
                    _ = interval.tick() => None,
                    _ = hub.inner.delegated_updates.notified() => None,
                    selected = hub.changed_mailbox_routes() => Some(selected),
                    changed = changes.changed() => {
                        if changed.is_err() { return; }
                        let _ = hub.inner.bus.broadcast(BroadcastMessage::DelegatedChanged {
                            source_replica: hub.inner.replica_id.clone(),
                        }).await;
                        None
                    }
                };
                let bindings = match selected {
                    Some(bindings) => bindings,
                    None => {
                        let bindings = hub.host_bindings();
                        hub.close_retired_binding_connections(store, &bindings).await;
                        bindings
                    }
                };
                let mut work = futures_util::stream::iter(bindings.into_iter().map(|binding| {
                    let hub = &hub;
                    async move {
                        if !matches!(
                            tokio::time::timeout(
                                Duration::from_secs(30),
                                hub.delegated_heads(&binding)
                            )
                            .await,
                            Ok(true)
                        ) {
                            // Preserve the separately bounded verification completion path.
                            if !hub.keep_verification(&binding.connection.conn).await {
                                hub.local().close_with(
                                    &binding.connection.conn,
                                    CLOSE_TRY_AGAIN,
                                    "Station synchronization unavailable",
                                );
                            }
                        }
                    }
                }))
                .buffer_unordered(8);
                while work.next().await.is_some() {}
            }
        })
    }

    #[cfg(not(feature = "host-senders"))]
    async fn changed_mailbox_routes(&self) -> Vec<HostBinding> {
        std::future::pending().await
    }

    pub(crate) async fn close_retired_binding_connections(
        &self,
        store: &crate::remote_api::recovery::RecoveryStore,
        bindings: &[HostBinding],
    ) {
        // A channel may be on a different replica than either the host or the
        // ownership commit. Each replica reconciles only its live targets.
        let mut targets = self.channels().host_connections();
        targets.extend(bindings.iter().map(|binding| binding.connection.clone()));
        targets.sort_unstable();
        targets.dedup();
        for batch in targets.chunks(128) {
            let Ok(retired) = store.retired_binding_connections(batch).await else {
                tracing::warn!("could not reconcile retired Station ownership connections");
                return;
            };
            for target in retired {
                self.channels().host_disconnected(&target);
                if target.replica == self.replica_id() {
                    self.local().close_with(&target.conn, CLOSE_TRY_AGAIN, "Station ownership changed");
                }
            }
        }
    }

    pub(super) async fn delegated_peer_current(&self, binding: &HostBinding) -> bool {
        if binding.proxy.is_some() {
            return self.local().contains(&binding.connection.conn)
                && self.proxy_current(&binding.connection.conn).await;
        }
        self.local().contains(&binding.connection.conn)
            && matches!(self.room(&binding.room).await, Ok(Some(room))
                if room.atems.get(&binding.atem_id) == Some(&binding.connection))
    }

    async fn queue_delegated(
        &self,
        binding: &HostBinding,
        response: Result<Option<serde_json::Value>, Fault>,
    ) -> bool {
        if !self.delegated_peer_current(binding).await {
            return false;
        }
        match response {
            Ok(Some(frame)) => self.local().send_scoped(binding, FrameScope::DelegatedFeed, frame.to_string()),
            Ok(None) => true,
            Err(fault) => match fault.refusal() {
                Some(frame) => self.local().send_scoped(binding, FrameScope::DelegatedFeed, frame.to_string()),
                None => false,
            },
        }
    }

    pub(super) async fn delegated_heads(&self, binding: &HostBinding) -> bool {
        let Some(store) = self.inner.recovery.get().filter(|s| s.delegated_enabled()) else {
            return true;
        };
        #[cfg(feature = "host-senders")]
        if self.mailbox_announced(binding) {
            let sent = self.send_mailbox_frame(store, binding, None).await;
            return sent || self.hold_suspended_proxy(binding, None).await;
        }
        let sent = store
            .with_delegated_response(binding, None, |response| {
                if matches!(response, Ok(Some(_))) {
                    self.heads_sent(binding);
                }
                self.queue_delegated(binding, response)
            })
            .await
            == Some(true);
        sent || self.hold_suspended_proxy(binding, None).await
    }

    /// Marked before the frame is queued, so a put answering it is never early.
    pub(super) fn heads_sent(&self, binding: &HostBinding) {
        let mut routes = self.inner.host_routes.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(route) = routes.get_mut(&binding.connection.conn).filter(|r| r.binding == *binding) {
            route.custody.heads = true;
        }
    }

    fn admit_custody_put(&self, connection: &str) -> Option<(HostBinding, LivePut)> {
        let routes = self.inner.host_routes.lock().unwrap_or_else(|e| e.into_inner());
        let route = routes.get(connection)?;
        if !route.custody.heads {
            tracing::debug!("custody put before heads on this link: no answer");
            return None;
        }
        let live = route.custody.live.clone();
        if live.fetch_add(1, Ordering::AcqRel) >= LIVE_PUTS {
            live.fetch_sub(1, Ordering::AcqRel);
            tracing::warn!("over {LIVE_PUTS} live custody puts on one link: no answer");
            return None;
        }
        Some((route.binding.clone(), LivePut(live)))
    }

    /// Judged off the reader, so a link's puts run together; each answer is
    /// written only while its link generation is current.
    fn custody_put(&self, connection: &str, put: CustodyPut) {
        let Some(store) = self.inner.recovery.get().filter(|s| s.delegated_enabled()).cloned() else {
            return;
        };
        let Some((binding, live)) = self.admit_custody_put(connection) else { return };
        let hub = self.clone();
        tokio::spawn(async move {
            let _live = live;
            let result = match custody::judged_alone(put.object_bytes(), &binding.host) {
                Some(outcome) => CustodyPutResult::new(put.request_id.clone(), outcome, None),
                None => {
                    let judged =
                        tokio::time::timeout(Duration::from_secs(30), hub.store_custody_put(&store, &binding, &put))
                            .await;
                    match judged {
                        Ok(Ok(Some(answer))) => match CustodyPutResult::of_answer(put.request_id.clone(), &answer) {
                            Ok(result) => result,
                            Err(error) => return tracing::warn!(?error, "custody answer not written"),
                        },
                        Ok(Ok(None)) => return,
                        _ => {
                            hub.local().close_with(
                                &binding.connection.conn,
                                CLOSE_TRY_AGAIN,
                                "Station synchronization unavailable",
                            );
                            return;
                        }
                    }
                }
            };
            match result.to_text() {
                Ok(text) if hub.delegated_peer_current(&binding).await => {
                    hub.local().send_scoped(&binding, FrameScope::DelegatedFeed, text);
                }
                Ok(_) => {}
                Err(error) => tracing::warn!(?error, "custody answer not written"),
            }
        });
    }

    /// Waits for one of this replica's few store puts; a put whose link
    /// generation was replaced meanwhile isn't judged.
    async fn store_custody_put(
        &self,
        store: &RecoveryStore,
        binding: &HostBinding,
        put: &CustodyPut,
    ) -> Result<Option<PutAnswer>, Unavailable> {
        let _turn = self.inner.custody_puts.acquire().await.map_err(|_| Unavailable)?;
        let tracked = {
            let routes = self.inner.host_routes.lock().unwrap_or_else(|e| e.into_inner());
            routes.get(&binding.connection.conn).is_some_and(|r| r.binding == *binding)
        };
        if !tracked {
            return Ok(None);
        }
        store.custody_put(binding, put.object_bytes()).await
    }

    pub(super) async fn delegated_call(&self, connection: &str, text: &str) -> Result<bool, ()> {
        // Only classify here. The shared strict reader owns all wire validation.
        let selector: serde_json::Value = serde_json::from_str(text).unwrap_or_default();
        if selector["type"] != "relay"
            || !matches!(
                selector["op"].as_str(),
                Some("control_sync" | "membership_fetch" | "control_ack" | "custody_put")
            )
        {
            return Ok(false);
        }
        let call = match ToStation::decode(text.as_bytes()) {
            Ok(call) => call,
            // An object that isn't one strict I-JSON object: dropped unanswered.
            Err(_) if selector["op"] == "custody_put" => return Ok(true),
            Err(_) => return Err(()),
        };
        let call_kind = match &call {
            ToStation::ControlSync(_) => RefusedCall::ControlSync,
            ToStation::MembershipFetch(_) => RefusedCall::MembershipFetch,
            ToStation::ControlAck(_) => RefusedCall::ControlAck,
            ToStation::CustodyPut(put) => {
                self.custody_put(connection, put.clone());
                return Ok(true);
            }
        };
        let store = self.inner.recovery.get().ok_or(())?;
        let binding = self.host_binding(connection);
        if !store.delegated_enabled() || binding.is_none() {
            let frame = CallRefused {
                call: call_kind,
                code: RefusalCode::Forbidden,
            }
            .to_json()
            .map_err(|_| ())?
            .to_string();
            if !self.send_local_checked(connection, frame, true).await {
                return Err(());
            }
            return Ok(true);
        }
        let binding = binding.unwrap();
        let sent = if let ToStation::ControlAck(ack) = call {
            let reply = store.acknowledge_delegated(&binding, ack).await;
            if reply.0 == axum::http::StatusCode::OK {
                true
            } else if reply.0 == axum::http::StatusCode::FORBIDDEN {
                self.send_local_checked(connection, reply.1 .0.to_string(), true)
                    .await
            } else {
                false
            }
        } else {
            store
                .with_delegated_response(&binding, Some(&call), |response| {
                    self.queue_delegated(&binding, response)
                })
                .await
                == Some(true)
        };
        if sent {
            Ok(true)
        } else {
            Err(())
        }
    }
}

#[cfg(all(test, feature = "delegated-host-work"))]
mod tests {
    use super::*;
    use crate::remote_api::{
        host_route_tests::proof, push_ingress::tests::Fixture, recovery::RecoveryStore,
    };
    use atem_client::{
        host_route::HostChallenge,
        membership::{sign_entry, Action},
        KeyId,
    };

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_delegated_queued_frames_are_discarded_after_a_recovery_fence() {
        const ORIGIN: &str = "https://station-dev.agora.build";
        let database = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
        let store = RecoveryStore::postgres(database.pool.clone());
        store.configure_delegated(ORIGIN, 1).await.unwrap();
        crate::station_integrations::tests::attach_test_room_owner(&store, ORIGIN).await;
        let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
        f.publish(&store).await;
        let hub = RelayHub::new();
        hub.configure_recovery(store.clone());
        let mut outbox = hub.local().register("queued-before-recovery", "phone", SocketRole::Atem { atem_id: "host-a".into() });
        let challenge = HostChallenge::new("phone");
        let (binding, _) = store.admit_host(
            &proof(&f.keys, &f.host_key, &f.log, &challenge, "host-a").to_string(),
            challenge.nonce, "phone", "host-a", hub.me("queued-before-recovery"),
        ).await.unwrap();
        hub.track_host_route(binding.clone());
        assert!(hub.publish_host_route(&binding, None).await.unwrap().is_ok());
        assert!(hub.delegated_heads(&binding).await);
        let first = outbox.frames.recv().await.unwrap();
        outbox.sent(&first);
        let mut written: Vec<Message> = Vec::new();
        assert!(super::super::write_socket_frame(&mut written, first, Some(&hub)).await);
        assert_eq!(written.len(), 1);
        assert!(hub.delegated_heads(&binding).await);
        let stale = outbox.frames.recv().await.unwrap();
        outbox.sent(&stale);
        let recovery = crate::remote_api::recovery::delegated_recovery::Binding::new(ORIGIN, 2).unwrap();
        assert!(!recovery.initialize(&database.pool, false).await.unwrap().ready);
        assert!(super::super::write_socket_frame(&mut written, stale, Some(&hub)).await);
        assert_eq!(written.len(), 1, "the actual sink receives no pre-fence control frame");
        assert!(!hub.delegated_heads(&binding).await);
        assert!(store.admit_host(
            &proof(&f.keys, &f.host_key, &f.log, &challenge, "host-a").to_string(),
            challenge.nonce, "phone", "host-a", hub.me("after-recovery"),
        ).await.is_err());
        drop(hub);
        drop(store);
        database.cleanup().await;
    }

    #[tokio::test]
    async fn delegated_writer_rechecks_the_queued_association_and_preserves_completion_on_close() {
        let store = RecoveryStore::memory();
        store
            .configure_delegated("https://station-dev.agora.build", 1).await
            .unwrap();
        let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
        f.publish(&store).await;
        let challenge = HostChallenge::new("phone");
        let hub = RelayHub::new();
        hub.configure_recovery(store.clone());
        let mut outbox = hub.local().register(
            "queued",
            "phone",
            SocketRole::Atem {
                atem_id: "host-a".into(),
            },
        );
        let (binding, _) = store
            .admit_host(
                &proof(&f.keys, &f.host_key, &f.log, &challenge, "host-a").to_string(),
                challenge.nonce,
                "phone",
                "host-a",
                hub.me("queued"),
            )
            .await
            .unwrap();
        hub.track_host_route(binding.clone());
        assert!(hub
            .publish_host_route(&binding, None)
            .await
            .unwrap()
            .is_ok());
        assert!(hub.delegated_heads(&binding).await);
        let current = outbox.frames.recv().await.unwrap();
        outbox.sent(&current);
        let mut written: Vec<Message> = Vec::new();
        assert!(super::super::write_socket_frame(&mut written, current, Some(&hub)).await);
        assert_eq!(written.len(), 1);
        assert!(hub.delegated_heads(&binding).await);
        let stale = outbox.frames.recv().await.unwrap();
        outbox.sent(&stale);
        let mut host = f.log.host("host-a").unwrap().clone();
        host.host_trust_gen += 1;
        let entry = sign_entry(
            &f.keys,
            &KeyId::new("manager"),
            f.log.draft("phone", f.created, &Action::AddHost { host }),
        )
        .unwrap();
        assert_eq!(
            store
                .append_test_entry(&binding.genesis, "alice", entry, f.log.head())
                .await,
            axum::http::StatusCode::OK
        );
        assert!(super::super::write_socket_frame(&mut written, stale, Some(&hub)).await);
        assert_eq!(
            written.len(),
            1,
            "queued data cannot cross the trust-generation change"
        );

        // The same filtering must run in the bounded flush. Discarding an old
        // control response cannot prevent a queued #80 completion from flushing.
        assert!(hub
            .local()
            .send_scoped(&binding, FrameScope::DelegatedFeed, "obsolete heads".into()));
        assert!(hub
            .local()
            .send_required("queued", "deviceVerified completion".into()));
        hub.local()
            .close_with("queued", CLOSE_TRY_AGAIN, "verification completed");
        super::super::write_loop_checked(&mut written, outbox, "phone".into(), Some(hub)).await;
        assert_eq!(written.len(), 3);
        assert!(matches!(&written[1], Message::Text(text) if text == "deviceVerified completion"));
        assert!(
            matches!(&written[2], Message::Close(Some(close)) if close.code == CLOSE_TRY_AGAIN)
        );
    }

    struct Custody {
        hub: RelayHub,
        f: Fixture,
        binding: HostBinding,
        outbox: crate::cluster::local::SocketOutbox,
    }

    /// A host-a link on the memory store, before its heads.
    async fn custody_link() -> Custody {
        let store = RecoveryStore::memory();
        store.configure_delegated("https://station-dev.agora.build", 1).await.unwrap();
        let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
        f.publish(&store).await;
        let hub = RelayHub::new();
        hub.configure_recovery(store.clone());
        let outbox = hub.local().register("host", "phone", SocketRole::Atem { atem_id: "host-a".into() });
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
        assert!(hub.publish_host_route(&binding, None).await.unwrap().is_ok());
        Custody { hub, f, binding, outbox }
    }

    impl Custody {
        fn put(&self, epoch: u64) -> CustodyPut {
            let copy = crate::remote_api::recovery::custody::tests::fixture_copy(
                &self.f.keys, &self.f.host_key, &self.f.log, "phone", epoch,
            );
            CustodyPut::new(uuid::Uuid::new_v4().to_string(), &copy)
        }

        /// The next frame the host's socket writes, within `wait`.
        async fn written(&mut self, wait: Duration) -> Option<String> {
            let frame = tokio::time::timeout(wait, self.outbox.frames.recv()).await.ok()??;
            self.outbox.sent(&frame);
            let mut written: Vec<Message> = Vec::new();
            assert!(super::super::write_socket_frame(&mut written, frame, Some(&self.hub)).await);
            match written.pop() {
                Some(Message::Text(text)) => Some(text.to_string()),
                _ => None,
            }
        }

        async fn heads(&mut self) {
            assert!(self.hub.delegated_heads(&self.binding).await);
            let heads = self.written(Duration::from_secs(2)).await.unwrap();
            assert!(heads.contains(r#""op":"heads""#), "{heads}");
        }

        async fn answer(&mut self, put: &CustodyPut) -> Option<CustodyPutResult> {
            assert_eq!(self.hub.delegated_call("host", &put.to_text().unwrap()).await, Ok(true));
            let text = self.written(Duration::from_millis(500)).await?;
            let atem_client::control::ToHost::CustodyPutResult(result) =
                atem_client::control::ToHost::decode(text.as_bytes()).unwrap()
            else {
                panic!("{text}")
            };
            assert!(result.answers(put));
            Some(result)
        }
    }

    #[tokio::test]
    async fn custody_puts_wait_for_heads_and_are_answered_on_their_link() {
        use atem_client::custody::Outcome;
        let mut link = custody_link().await;
        let put = link.put(1);
        assert!(link.answer(&put).await.is_none(), "no answer before heads (O20)");
        link.heads().await;
        let stored = link.answer(&put).await.unwrap();
        assert_eq!(stored.outcome, Outcome::Stored);
        assert_eq!(stored.stored(), Some(put.object_bytes()));
        let again = link.answer(&link.put(1)).await.unwrap();
        assert_eq!((again.outcome, again.stored()), (Outcome::CustodyConflict, Some(put.object_bytes())));
        let newer = link.put(2);
        assert_eq!(link.answer(&newer).await.unwrap().outcome, Outcome::Stored);
        assert_eq!(link.answer(&put).await.unwrap().outcome, Outcome::CustodySuperseded);
        // An object that isn't one strict I-JSON object: consumed, unanswered.
        let duplicate = format!(
            r#"{{"type":"relay","op":"custody_put","request_id":"{}","object":{{"a":1,"a":2}}}}"#,
            uuid::Uuid::new_v4()
        );
        assert_eq!(link.hub.delegated_call("host", &duplicate).await, Ok(true));
        assert!(link.written(Duration::from_millis(200)).await.is_none());
        // A put whose object fails the put's own checks is answered `malformed`.
        let malformed = CustodyPut::with_object_text(uuid::Uuid::new_v4().to_string(), r#"{"a":1}"#);
        let refused = link.answer(&malformed).await.unwrap();
        assert_eq!(refused.outcome.as_str(), "malformed");
        assert!(refused.stored().is_none());
    }

    #[tokio::test]
    async fn custody_puts_are_capped_per_link_generation() {
        let mut link = custody_link().await;
        assert!(link.hub.admit_custody_put("host").is_none(), "no heads yet");
        link.heads().await;
        let live: Vec<_> = (0..LIVE_PUTS).map(|_| link.hub.admit_custody_put("host").unwrap()).collect();
        assert!(LIVE_PUTS >= 8, "at least Atem's own cap");
        assert!(link.hub.admit_custody_put("host").is_none());
        let put = link.put(1);
        assert!(link.answer(&put).await.is_none(), "a put over the cap gets no answer");
        drop(live);
        assert!(link.answer(&put).await.is_some());
        // A new link generation counts its own puts and waits for its own heads.
        let held = link.hub.admit_custody_put("host").unwrap();
        link.hub.track_host_route(link.binding.clone());
        assert!(link.hub.admit_custody_put("host").is_none());
        link.heads().await;
        let fresh: Vec<_> = (0..LIVE_PUTS).map(|_| link.hub.admit_custody_put("host").unwrap()).collect();
        drop((held, fresh));
    }

    fn result(text: &str) -> CustodyPutResult {
        match atem_client::control::ToHost::decode(text.as_bytes()).unwrap() {
            atem_client::control::ToHost::CustodyPutResult(result) => result,
            _ => panic!("{text}"),
        }
    }

    #[tokio::test]
    async fn custody_puts_that_need_no_list_are_answered_while_store_puts_wait() {
        use atem_client::custody::Outcome;
        let mut link = custody_link().await;
        link.heads().await;
        let hub = link.hub.clone();
        let taken = hub.inner.custody_puts.acquire_many(custody::STORE_PUTS as u32).await.unwrap();
        let put = link.put(1);
        assert_eq!(link.hub.delegated_call("host", &put.to_text().unwrap()).await, Ok(true));
        assert!(link.written(Duration::from_millis(300)).await.is_none(), "waits for a store put");
        let vectors = crate::remote_api::recovery::custody::tests::Vectors::load();
        let oversize = format!(r#"{{"pad":"{}"}}"#, "a".repeat(atem_client::custody::object::MAX_OBJECT_BYTES));
        for (object, code) in [
            (r#"{"a":1}"#.to_owned(), "malformed"),
            (oversize, "malformed"),
            (String::from_utf8(vectors.bytes("hostb-e1-dev-mac")).unwrap(), "not_this_host"),
        ] {
            let early = link.answer(&CustodyPut::with_object_text(uuid::Uuid::new_v4().to_string(), object)).await;
            let early = early.expect("answered without a store put");
            assert_eq!((early.outcome.as_str(), early.stored()), (code, None));
        }
        drop(taken);
        let stored = result(&link.written(Duration::from_secs(2)).await.unwrap());
        assert!(stored.answers(&put));
        assert_eq!(stored.outcome, Outcome::Stored);
    }

    #[tokio::test]
    async fn custody_put_waiting_for_the_store_is_not_judged_once_its_link_is_gone() {
        use atem_client::custody::Outcome;
        let mut link = custody_link().await;
        link.heads().await;
        let hub = link.hub.clone();
        let taken = hub.inner.custody_puts.acquire_many(custody::STORE_PUTS as u32).await.unwrap();
        let put = link.put(1);
        assert_eq!(link.hub.delegated_call("host", &put.to_text().unwrap()).await, Ok(true));
        // The socket closes; a reconnect starts a new link generation.
        link.hub.inner.host_routes.lock().unwrap().remove("host");
        drop(taken);
        assert!(link.written(Duration::from_millis(300)).await.is_none());
        link.hub.track_host_route(link.binding.clone());
        link.heads().await;
        // Had the old put been judged, this would be `unchanged`.
        assert_eq!(link.answer(&put).await.unwrap().outcome, Outcome::Stored);
    }

    #[tokio::test]
    async fn custody_puts_get_no_answer_once_their_link_is_replaced() {
        let mut link = custody_link().await;
        link.heads().await;
        let put = link.put(1);
        let text = put.to_text().unwrap();
        // The host proves its route again: the old binding is retired.
        let challenge = HostChallenge::new("phone");
        let store = link.hub.inner.recovery.get().unwrap().clone();
        let (replaced, _) = store
            .admit_host(
                &proof(&link.f.keys, &link.f.host_key, &link.f.log, &challenge, "host-a").to_string(),
                challenge.nonce,
                "phone",
                "host-a",
                link.hub.me("other"),
            )
            .await
            .unwrap();
        assert_ne!(replaced, link.binding);
        assert_eq!(link.hub.delegated_call("host", &text).await, Ok(true));
        assert!(link.written(Duration::from_millis(300)).await.is_none());
    }
}
