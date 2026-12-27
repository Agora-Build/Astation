use super::*;
use crate::{
    cluster::{local::SocketRole, ConnRef},
    relay::{
        tests::{
            assert_closed, assert_silent, connect_astation, connect_atem, next_client_json, send_json,
            spawn_relay, verified_astation, TestKey, TestSocket,
        },
        RelayHub,
    },
    remote_api::{
        host_route_tests::{proof, prove},
        push_ingress::tests::Fixture,
    },
};
use atem_client::{
    control::{MembershipFetchResult, ToHost},
    host_route::HostChallenge,
    membership::entry::HostRecord,
    KeyId, KeyProvider,
};
use futures_util::SinkExt;
use std::{convert::Infallible, time::Duration};
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::Message as ClientMessage;

const ORIGIN: &str = "https://station-dev.agora.build";

fn fetch(after: u64) -> Value {
    json!({"type":"relay","op":"membership_fetch","after":after})
}

fn page(text: &str) -> MembershipFetchResult {
    match ToHost::decode(text.as_bytes()) {
        Ok(ToHost::MembershipFetchResult(page)) => page,
        _ => panic!("no device-list page: {text}"),
    }
}

fn unknown_host() -> Value {
    RelayReply::refused(&HostRouteRefusal::UnknownHost).to_json()
}

async fn delegated_store() -> Arc<RecoveryStore> {
    let store = RecoveryStore::memory();
    store.configure_delegated(ORIGIN, 1).await.unwrap();
    store
}

fn app(store: Arc<RecoveryStore>, relay: RelayHub) -> AppState {
    AppState { recovery: store, relay, ..crate::tests::test_state() }
}

/// A list that went on after it removed `host-a`, and the list `host-a` holds.
struct Removed {
    f: Fixture,
    held: Membership,
    until: Head,
}

async fn removed(store: &RecoveryStore) -> Removed {
    let mut f = Fixture::new(now().wall_ms);
    f.publish(store).await;
    let held = f.log.clone();
    let change = |f: &mut Fixture, action| f.append("manager", "phone", action);
    let removal = change(&mut f, Action::RemoveHost { host_id: "host-a".into() });
    let until = f.log.head();
    let key = KeyId::new("host-b");
    f.keys.insert_ed25519(key.clone(), &[9; 32]);
    let host = HostRecord {
        host_id: "host-b".into(),
        host_trust_gen: 1,
        host_key: f.keys.public_key(&key).unwrap(),
        machine: None,
    };
    let newer = change(&mut f, Action::AddHost { host });
    for (entry, expected) in [(removal, held.head()), (newer, until)] {
        let genesis = f.log.genesis_hash().to_hex();
        assert_eq!(store.append_test_entry(&genesis, "alice", entry, expected).await, StatusCode::OK);
    }
    Removed { f, held, until }
}

impl Removed {
    /// `host-a` answers the challenge as it did while it was a host.
    async fn answer_challenge(&self, socket: &mut TestSocket) -> Value {
        let challenge = next_client_json(socket).await.to_string();
        let challenge = HostChallenge::parse(challenge.as_bytes()).unwrap();
        let message = proof(&self.f.keys, &self.f.host_key, &self.held, &challenge, "host-a");
        send_json(socket, message.clone()).await;
        message
    }

    async fn refused(&self, base: &str) -> TestSocket {
        let mut socket = connect_atem(base, "phone", "host-a").await;
        self.answer_challenge(&mut socket).await;
        assert_eq!(next_client_json(&mut socket).await, unknown_host());
        socket
    }

    /// The next frame on the link is the answer to this fetch: up to the removal, nothing newer.
    async fn reads(&self, socket: &mut TestSocket, after: u64) {
        send_json(socket, fetch(after)).await;
        let page = page(&next_client_json(socket).await.to_string());
        assert_eq!(page.head, self.until);
        let entries = &self.f.log.entries()[after as usize..self.until.seq as usize];
        assert_eq!(page.entries, entries.iter().map(|e| e.object().clone()).collect::<Vec<_>>());
    }
}

/// A test's clock jump: the sockets keep their real time around it.
async fn pass(time: Duration) {
    tokio::time::pause();
    tokio::time::advance(time).await;
    tokio::time::resume();
}

/// The core's `removed` vectors, their list built entry by entry as an app publishes it.
#[tokio::test]
async fn the_cores_removed_host_vectors_are_read_up_to_the_removal() {
    let file = |text| serde_json::from_str::<Value>(text).unwrap();
    let base = file(include_str!("fixtures/recovery-public-vectors.json"));
    let vectors = file(include_str!("fixtures/delegated/r9-vectors-host-route.json"));
    let entry = |label: &str| {
        let added = vectors["entries"].as_array().unwrap().iter().find(|e| e["label"] == label);
        let value = added.map_or(&base["entries"][label], |e| &e["entry"]);
        Entry::parse_bytes(value.to_string().as_bytes()).unwrap()
    };
    let genesis = base["genesis"].as_str().unwrap();
    let challenge = &vectors["challenge"];
    let nonce = HostChallenge::parse(challenge["message"].to_string().as_bytes()).unwrap().nonce;
    let (room, atem_id) = (challenge["room"].as_str().unwrap(), challenge["atem_id"].as_str().unwrap());

    for (kind, count) in [("valid", 4), ("invalid", 16)] {
        let cases = vectors["removed"][kind].as_array().unwrap();
        assert_eq!(cases.len(), count);
        for case in cases {
            let label = &case["label"];
            let store = delegated_store().await;
            let chain = case["chain"].as_array().unwrap().iter().map(|l| l.as_str().unwrap());
            for entry in ["E1", "E2", "E3", "E4", "E5", "E6"].into_iter().chain(chain).map(entry) {
                let expected = Head { seq: entry.seq - 1, hash: entry.prev_hash };
                assert_eq!(store.append_test_entry(genesis, "alice", entry, expected).await, StatusCode::OK);
            }
            let message = case["message"].to_string();
            let admitted = store.admit_host(&message, nonce, room, atem_id, ConnRef::new("host", "local")).await;
            let (_, log) = {
                let reply = store.perform(genesis, "alice", Operation::IntegrationSnapshot).await;
                let hash = Hash32::from_hex(genesis).unwrap();
                (reply.0, Membership::from_stored("acct-test-1", &hash, &reply.1 .0["membership"]).unwrap())
            };
            let read = Removal::of(&log, &message, &nonce, room, atem_id);
            if kind == "invalid" {
                assert!(read.is_none(), "{label}");
                assert!(!matches!(admitted, Err(HostRouteError::Removed(..))), "{label}");
                continue;
            }
            let Err(HostRouteError::Removed(refusal, removal)) = admitted else { panic!("{label}: {admitted:?}") };
            assert_eq!(refusal, unknown_host(), "{label}");
            let answer = page(&removal.answer(&fetch(0).to_string()).unwrap());
            let last = case["expect"]["removed_at_seq"].as_u64().unwrap();
            assert_eq!((answer.head.seq, answer.entries.len() as u64), (last, last), "{label}");
            let last = Entry::parse(answer.entries.last().unwrap().clone()).unwrap();
            let host_id = case["expect"]["host_id"].as_str().unwrap().to_owned();
            assert_eq!((last.hash(), last.action), (answer.head.hash, Action::RemoveHost { host_id }), "{label}");
        }
    }
}

async fn reads_only_its_removal(store: Arc<RecoveryStore>) {
    let list = removed(&store).await;
    let state = app(store.clone(), RelayHub::new());
    let genesis = list.f.log.genesis_hash().to_hex();
    let (base, server) = spawn_relay(state.clone()).await;
    let mut host = connect_atem(&base, "phone", "host-a").await;
    let message = list.answer_challenge(&mut host).await;
    assert_eq!(next_client_json(&mut host).await, unknown_host());
    list.reads(&mut host, 0).await;

    let id = uuid::Uuid::new_v4().to_string();
    for frame in [
        message,
        json!({"type":"relay","op":"control_sync","request_id":id,"origin":ORIGIN,"after":0}),
        json!({"type":"relay","op":"control_ack","account_id":"account-test","genesis_hash":genesis,"host_id":"host-a",
            "host_trust_gen":1,"origin":ORIGIN,"feed_id":id,"cursor":0,"results":[]}),
        json!({"type":"relay","op":"custody_put","request_id":id,"object":{"a":1}}),
        json!({"type":"relay","op":"push_hint","hints":[list.f.open().to_json()]}),
        json!({"type":"relay","op":"host_features","features":["host.native_mail"]}),
        json!({"type":"relay","op":"membership_fetch","after":null}),
        json!({"type":"relay","op":"membership_fetch","after":0,"genesis_hash":genesis}),
        json!({"type":"channel","event":"open","channel":"mine","transport":"relay"}),
        json!({"type":"auth_request","nonce":"mine"}),
    ] {
        send_json(&mut host, frame).await;
    }
    host.send(ClientMessage::Text("not json".into())).await.unwrap();
    host.send(ClientMessage::Binary(fetch(0).to_string().into_bytes())).await.unwrap();
    // None of them was answered, or closed the link.
    list.reads(&mut host, 2).await;
    list.reads(&mut host, list.until.seq).await;

    // Station holds no route of it, in the room or in the list.
    assert!(state.relay.room("phone").await.unwrap().is_none());
    let listed = store.perform(&genesis, "alice", Operation::ProbeRoute { host: "host-a".into() }).await;
    assert_ne!(listed.0, StatusCode::OK);
    // An Astation that opens the room now hears nothing of it, and it hears nothing of the Astation.
    let mut owner = verified_astation(&base, "phone", &TestKey::generate(), "registered").await;
    send_json(&mut owner, json!({"type":"auth_required","nonce":"everyone"})).await;
    send_json(&mut host, json!({"type":"auth_request","nonce":"mine"})).await;
    assert_silent(&mut owner, 200).await;
    assert!(state.relay.room("phone").await.unwrap().unwrap().atems.is_empty());
    list.reads(&mut host, 2).await;
    server.abort();
}

#[tokio::test]
async fn a_removed_host_reads_only_its_removal_in_memory() {
    reads_only_its_removal(delegated_store().await).await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_removed_host_reads_only_its_removal() {
    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let store = RecoveryStore::postgres(db.pool.clone());
    store.configure_delegated(ORIGIN, 1).await.unwrap();
    crate::station_integrations::tests::attach_test_room_owner(&store, ORIGIN).await;
    reads_only_its_removal(store).await;
    db.cleanup().await;
}

#[tokio::test]
async fn the_link_closes_60_seconds_after_the_refusal() {
    let store = delegated_store().await;
    let list = removed(&store).await;
    let (base, server) = spawn_relay(app(store, RelayHub::new())).await;
    let mut host = list.refused(&base).await;
    pass(Duration::from_secs(45)).await;
    list.reads(&mut host, 0).await;
    pass(Duration::from_secs(15)).await;
    assert_closed(&mut host).await;
    server.abort();
}

/// Paused time: nothing here waits for the real clock.
#[tokio::test(start_paused = true)]
async fn a_host_that_keeps_asking_is_cut_off_at_60_seconds() {
    let f = Fixture::new(now().wall_ms);
    let serve = |frames, mut close, sockets| {
        let removal = Removal(f.log.entries().to_vec());
        async move { removal.serve::<Infallible>(&sockets, "host", frames, &mut close).await }
    };
    let asking = || {
        Box::pin(futures_util::stream::unfold((), |()| async {
            tokio::time::sleep(Duration::from_millis(700)).await;
            Some((Ok(Message::Text(fetch(0).to_string())), ()))
        }))
    };
    let sockets = LocalSockets::new();
    let mut outbox = sockets.register("host", "phone", SocketRole::HostCandidate);
    let started = Instant::now();
    serve(asking(), outbox.close.clone(), sockets.clone()).await;
    assert_eq!(started.elapsed().as_secs(), 60);
    let mut answers = 0;
    while let Ok(frame) = outbox.frames.try_recv() {
        assert_eq!(page(&frame.text).head, f.log.head());
        answers += 1;
    }
    assert_eq!(answers, 60_000 / 700);

    // The relay closing the socket (a drain, an eviction) ends it at once.
    let started = Instant::now();
    sockets.close_with("host", 1012, "relay restarting");
    serve(asking(), outbox.close.clone(), sockets.clone()).await;
    let close = sockets.register("evicted", "phone", SocketRole::HostCandidate).close;
    sockets.evict("evicted");
    serve(asking(), close, sockets).await;
    assert_eq!(started.elapsed(), Duration::ZERO);
}

#[tokio::test]
async fn the_link_counts_toward_its_addresss_connection_limit_until_it_closes() {
    let store = delegated_store().await;
    let list = removed(&store).await;
    let relay = RelayHub::with_ws_limit(1, Duration::from_secs(10));
    let (base, server) = spawn_relay(app(store, relay)).await;
    let mut host = list.refused(&base).await;
    list.reads(&mut host, 0).await;
    let url = format!("{base}?role=atem&code=phone&atem_id=host-a");
    let Err(tokio_tungstenite::tungstenite::Error::Http(refused)) = tokio_tungstenite::connect_async(&url).await
    else {
        panic!("a second socket was accepted")
    };
    assert_eq!(refused.status(), StatusCode::TOO_MANY_REQUESTS);
    pass(REMOVED_HOST_READ).await;
    assert_closed(&mut host).await;
    let freed = tokio::time::timeout(Duration::from_secs(3), async {
        while tokio_tungstenite::connect_async(&url).await.is_err() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    });
    assert!(freed.await.is_ok(), "the closed link kept its place");
    server.abort();
}

#[tokio::test]
async fn every_other_refusal_closes_the_link_at_once() {
    // Added again with a new key: a current host's proof is a route, the old key's is refused.
    let store = delegated_store().await;
    let mut list = removed(&store).await;
    let expected = list.f.log.head();
    let key = KeyId::new("host-again");
    list.f.keys.insert_ed25519(key.clone(), &[8; 32]);
    let host = HostRecord {
        host_id: "host-a".into(),
        host_trust_gen: 2,
        host_key: list.f.keys.public_key(&key).unwrap(),
        machine: None,
    };
    let entry = list.f.append("manager", "phone", Action::AddHost { host });
    let genesis = list.f.log.genesis_hash().to_hex();
    assert_eq!(store.append_test_entry(&genesis, "alice", entry, expected).await, StatusCode::OK);
    let (base, server) = spawn_relay(app(store, RelayHub::new())).await;
    let mut old = connect_atem(&base, "phone", "host-a").await;
    list.answer_challenge(&mut old).await;
    assert_eq!(next_client_json(&mut old).await["code"], "bad_signature");
    assert_closed(&mut old).await;
    let mut current = connect_atem(&base, "phone", "host-a").await;
    prove(&mut current, &list.f.keys, &key, &list.f.log, "host-a").await;
    server.abort();

    // A Station that serves no host the device list serves a removed one nothing.
    let store = RecoveryStore::memory();
    let list = removed(&store).await;
    let (base, server) = spawn_relay(app(store, RelayHub::new())).await;
    let mut host = list.refused(&base).await;
    assert_closed(&mut host).await;
    server.abort();
}

/// Its Astation's room lists the link before the proof comes. The refusal takes it
/// out, so the host is told as on any other link, and nothing passes between them.
#[tokio::test]
async fn a_removed_host_is_told_while_its_astation_is_connected() {
    let store = delegated_store().await;
    let list = removed(&store).await;
    let state = app(store, RelayHub::new());
    let (base, server) = spawn_relay(state.clone()).await;
    let mut owner = verified_astation(&base, "phone", &TestKey::generate(), "registered").await;
    let mut host = connect_atem(&base, "phone", "host-a").await;
    let connected = next_client_json(&mut owner).await;
    assert_eq!(connected["relay_event"], "connected");
    list.answer_challenge(&mut host).await;
    assert_eq!(next_client_json(&mut host).await, unknown_host());
    let left = next_client_json(&mut owner).await;
    assert_eq!((&left["relay_event"], &left["connection_id"]), (&json!("disconnected"), &connected["connection_id"]));
    assert!(state.relay.room("phone").await.unwrap().unwrap().atems.is_empty());

    let auth = json!({"type":"auth_required","nonce":"owner"});
    let targeted = json!({"atem_id":"host-a","connection_id":connected["connection_id"],"payload":auth});
    for frame in [auth, targeted] {
        send_json(&mut owner, frame).await;
    }
    send_json(&mut host, json!({"type":"auth_request","nonce":"host"})).await;
    assert_silent(&mut owner, 200).await;
    list.reads(&mut host, 0).await;
    pass(REMOVED_HOST_READ).await;
    assert_closed(&mut host).await;
    server.abort();
}

/// Pairing again: a pairing code's link takes no proof, and `atem unpair` left the
/// host no list, so its link to the Astation it paired with answers no challenge.
#[tokio::test]
async fn a_removed_host_pairs_again() {
    let store = delegated_store().await;
    let list = removed(&store).await;
    let state = app(store, RelayHub::new());
    let code = state.relay.create_pair_room("host-a", chrono::Utc::now().timestamp(), || "PAIR-CODE".into());
    let code = code.await.unwrap().unwrap();
    let (base, server) = spawn_relay(state).await;
    let (mut owner, _) = connect_astation(&base, &code).await;
    let mut host = connect_atem(&base, &code, "host-a").await;
    assert_eq!(next_client_json(&mut owner).await["relay_event"], "connected");
    // A proof nobody asked for changes nothing.
    let challenge = HostChallenge::new(&code);
    send_json(&mut host, proof(&list.f.keys, &list.f.host_key, &list.held, &challenge, "host-a")).await;
    send_json(&mut host, json!({"type":"auth_request","nonce":"pair-again"})).await;
    assert_eq!(next_client_json(&mut owner).await["payload"]["nonce"], "pair-again");
    send_json(&mut owner, json!({"type":"auth_required","nonce":"owner"})).await;
    assert_eq!(next_client_json(&mut host).await["nonce"], "owner");

    let mut owner = verified_astation(&base, "phone", &TestKey::generate(), "registered").await;
    let mut host = connect_atem(&base, "phone", "host-a").await;
    assert_eq!(next_client_json(&mut host).await["op"], "host_challenge");
    assert_eq!(next_client_json(&mut owner).await["relay_event"], "connected");
    send_json(&mut host, json!({"type":"auth_request","nonce":"paired"})).await;
    assert_eq!(next_client_json(&mut owner).await["payload"]["nonce"], "paired");
    server.abort();
}
