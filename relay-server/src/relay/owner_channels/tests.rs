use super::*;
use crate::relay::tests::{
    assert_silent, authenticate, connect_astation, connect_atem, next_client_json, send_json,
    spawn_relay, verified_astation, TestKey, TestSocket,
};
use serde_json::{json, Value};

fn open(handle: &str) -> Value {
    json!({"type":"channel","event":"open","channel":handle,"transport":"relay"})
}

fn closed(handle: &str) -> Value {
    json!({"type":"channel","event":"close","channel":handle,"reason":"closed"})
}

/// Connect a host; returns it with the connection id its owner was told.
async fn host(owner: &mut TestSocket, base: &str, code: &str, atem_id: &str) -> (TestSocket, String) {
    let socket = connect_atem(base, code, atem_id).await;
    let connected = next_client_json(owner).await;
    assert_eq!(connected["relay_event"], "connected");
    assert_eq!(connected["atem_id"], atem_id);
    (socket, connected["connection_id"].as_str().unwrap().to_owned())
}

async fn to_host(owner: &mut TestSocket, atem_id: &str, connection: &str, payload: &Value) {
    send_json(owner, json!({"atem_id":atem_id,"connection_id":connection,"payload":payload})).await;
}

async fn open_on(owner: &mut TestSocket, host: &mut TestSocket, atem_id: &str, connection: &str, handle: &str) {
    to_host(owner, atem_id, connection, &open(handle)).await;
    assert_eq!(next_client_json(host).await, open(handle));
}

/// The next `count` frames, ordered by handle.
async fn frames(host: &mut TestSocket, count: usize) -> Vec<Value> {
    let mut frames = Vec::new();
    for _ in 0..count {
        frames.push(next_client_json(host).await);
    }
    frames.sort_by_key(|frame| frame["channel"].as_str().unwrap_or_default().to_owned());
    frames
}

async fn eventually(check: impl Fn() -> bool) {
    for _ in 0..100 {
        if check() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("condition not reached");
}

#[tokio::test]
async fn the_owner_socket_ending_closes_each_handle_it_left_open() {
    let state = crate::tests::test_state();
    let hub = state.relay.clone();
    let (base, server) = spawn_relay(state).await;
    let code = "astation-owner-end";
    let mut owner = verified_astation(&base, code, &TestKey::generate(), "registered").await;
    let (mut first, first_id) = host(&mut owner, &base, code, "first").await;
    let (mut second, second_id) = host(&mut owner, &base, code, "second").await;
    open_on(&mut owner, &mut first, "first", &first_id, "native_a_1").await;
    open_on(&mut owner, &mut first, "first", &first_id, "native_a_2").await;
    open_on(&mut owner, &mut second, "second", &second_id, "native_b_1").await;
    let frame = json!({"type":"channel","event":"frame","channel":"native_a_1","frame":{"ct":"opaque"}});
    to_host(&mut owner, "first", &first_id, &frame).await;
    assert_eq!(next_client_json(&mut first).await, frame);
    // Station-reserved handles are never the owner's to close.
    to_host(&mut owner, "first", &first_id, &open("rc_r1_0123")).await;
    assert_eq!(next_client_json(&mut first).await, open("rc_r1_0123"));
    assert_eq!(hub.owner_channel_count(), 3);

    owner.close(None).await.unwrap();
    assert_eq!(frames(&mut first, 2).await, vec![closed("native_a_1"), closed("native_a_2")]);
    assert_eq!(frames(&mut second, 1).await, vec![closed("native_b_1")]);
    assert_silent(&mut first, 150).await;
    assert_silent(&mut second, 150).await;
    assert_eq!(hub.owner_channel_count(), 0);
    server.abort();
}

#[tokio::test]
async fn a_handle_the_owner_closed_is_not_closed_again() {
    let (base, server) = spawn_relay(crate::tests::test_state()).await;
    let code = "astation-owner-closed";
    let mut owner = verified_astation(&base, code, &TestKey::generate(), "registered").await;
    let (mut host, host_id) = host(&mut owner, &base, code, "host").await;
    open_on(&mut owner, &mut host, "host", &host_id, "native_1").await;
    open_on(&mut owner, &mut host, "host", &host_id, "native_2").await;
    let close = json!({"type":"channel","event":"close","channel":"native_1","reason":"done"});
    to_host(&mut owner, "host", &host_id, &close).await;
    assert_eq!(next_client_json(&mut host).await, close);

    owner.close(None).await.unwrap();
    assert_eq!(next_client_json(&mut host).await, closed("native_2"));
    assert_silent(&mut host, 150).await;
    server.abort();
}

#[tokio::test]
async fn host_closes_and_ended_host_sockets_are_forgotten() {
    let state = crate::tests::test_state();
    let hub = state.relay.clone();
    let (base, server) = spawn_relay(state).await;
    let code = "astation-host-closed";
    let mut owner = verified_astation(&base, code, &TestKey::generate(), "registered").await;
    let (mut first, first_id) = host(&mut owner, &base, code, "first").await;
    let (mut second, second_id) = host(&mut owner, &base, code, "second").await;
    open_on(&mut owner, &mut first, "first", &first_id, "native_1").await;
    open_on(&mut owner, &mut first, "first", &first_id, "native_2").await;
    open_on(&mut owner, &mut second, "second", &second_id, "native_3").await;
    assert_eq!(hub.owner_channel_count(), 3);

    let close = json!({"type":"channel","event":"close","channel":"native_1"});
    send_json(&mut first, close.clone()).await;
    assert_eq!(next_client_json(&mut owner).await["payload"], close);
    second.close(None).await.unwrap();
    assert_eq!(next_client_json(&mut owner).await["relay_event"], "disconnected");
    eventually(|| hub.owner_channel_count() == 1).await;

    owner.close(None).await.unwrap();
    assert_eq!(next_client_json(&mut first).await, closed("native_2"));
    assert_silent(&mut first, 150).await;
    server.abort();
}

#[tokio::test]
async fn re_authenticating_on_the_same_socket_closes_nothing() {
    let state = crate::tests::test_state();
    let hub = state.relay.clone();
    let (base, server) = spawn_relay(state).await;
    let code = "astation-owner-reauth";
    let key = TestKey::generate();
    // Keyless room: the socket owns it before proving a key.
    let (mut owner, challenge) = connect_astation(&base, code).await;
    let (mut host, host_id) = host(&mut owner, &base, code, "host").await;
    open_on(&mut owner, &mut host, "host", &host_id, "native_1").await;

    assert_eq!(authenticate(&mut owner, &key, code, &challenge).await["status"], "registered");
    send_json(&mut owner, key.relay_auth(&challenge, code)).await;
    let link_auth = json!({"type":"statusUpdate","data":{"status":"auth_required","challenge":"c2"}});
    to_host(&mut owner, "host", &host_id, &link_auth).await;
    assert_eq!(next_client_json(&mut host).await, link_auth);
    assert_silent(&mut host, 200).await;
    assert_eq!(hub.owner_channel_count(), 1);

    owner.close(None).await.unwrap();
    assert_eq!(next_client_json(&mut host).await, closed("native_1"));
    server.abort();
}

#[tokio::test]
async fn a_replaced_owner_closes_its_handles_and_the_new_owner_keeps_its_own() {
    let (base, server) = spawn_relay(crate::tests::test_state()).await;
    let code = "astation-owner-replaced";
    let key = TestKey::generate();
    let mut old = verified_astation(&base, code, &key, "registered").await;
    let (mut host, host_id) = host(&mut old, &base, code, "host").await;
    open_on(&mut old, &mut host, "host", &host_id, "native_old").await;

    // The old socket is still open on the client side; the eviction alone closes its handles.
    let mut new = verified_astation(&base, code, &key, "verified").await;
    assert_eq!(next_client_json(&mut new).await["relay_event"], "connected");
    assert_eq!(next_client_json(&mut host).await, closed("native_old"));
    open_on(&mut new, &mut host, "host", &host_id, "native_new").await;
    drop(old);
    assert_silent(&mut host, 200).await;

    new.close(None).await.unwrap();
    assert_eq!(next_client_json(&mut host).await, closed("native_new"));
    server.abort();
}

#[derive(Default)]
struct TwoReplicaBus(std::sync::Mutex<HashMap<String, mpsc::UnboundedSender<BusEvent>>>);

#[async_trait::async_trait]
impl ReplicaBus for TwoReplicaBus {
    fn backend_name(&self) -> &'static str {
        "test"
    }
    async fn send_inbox(&self, replica: &str, message: InboxMessage) -> Result<(), StoreError> {
        let replicas = self.0.lock().unwrap();
        let inbox = replicas.get(replica).ok_or_else(|| StoreError::Unavailable("no replica".into()))?;
        inbox.send(BusEvent::Inbox(message)).map_err(|_| StoreError::Unavailable("bus closed".into()))
    }
    async fn broadcast(&self, _: BroadcastMessage) -> Result<(), StoreError> {
        Ok(())
    }
}

async fn queued(socket: &mut crate::cluster::local::SocketOutbox) -> String {
    let frame = tokio::time::timeout(Duration::from_secs(2), socket.frames.recv()).await;
    frame.expect("no frame queued").expect("socket gone").text
}

#[tokio::test]
async fn closes_and_host_answers_cross_replicas() {
    let bus = Arc::new(TwoReplicaBus::default());
    let identity: Arc<dyn IdentityStore> = Arc::new(crate::identity_store::InMemoryIdentityStore::new());
    let mut hubs = Vec::new();
    let mut tasks = Vec::new();
    for replica in ["r1", "r2"] {
        let hub = RelayHub::from_parts(HubParts {
            replica_id: replica.into(),
            bus: bus.clone(),
            ..HubParts::single_instance(InMemoryRoomDirectory::new(), Duration::from_secs(10))
        });
        let (tx, rx) = mpsc::unbounded_channel();
        bus.0.lock().unwrap().insert(replica.into(), tx);
        tasks.push(hub.spawn_bus_dispatcher(identity.clone(), ReplyWaiters::default(), rx));
        hubs.push(hub);
    }
    let (owner, other_owner, target) = (ConnRef::new("owner", "r1"), ConnRef::new("other", "r1"), ConnRef::new("host", "r2"));
    let mut host = hubs[1].local().register("host", "room", SocketRole::Atem { atem_id: "host".into() });
    for (opener, handle) in [(&owner, "native_1"), (&owner, "native_2"), (&owner, "native_3"), (&other_owner, "native_4")] {
        let frame = open(handle);
        hubs[0].forward_owner_channel(&opener.conn, &target, &frame, &frame.to_string()).await;
        assert_eq!(queued(&mut host).await, frame.to_string());
    }
    assert_eq!(hubs[0].owner_channel_count(), 4);

    // From the host's replica: one host close, then the end of the host's socket for another owner.
    hubs[1].owner_channel_closed(&owner, &target, Some("native_1")).await;
    hubs[1].owner_channel_closed(&other_owner, &target, None).await;
    eventually(|| hubs[0].owner_channel_count() == 2).await;

    hubs[0].close_owner_channels("owner").await;
    let mut sent = vec![queued(&mut host).await, queued(&mut host).await];
    sent.sort();
    assert_eq!(sent, vec![closed("native_2").to_string(), closed("native_3").to_string()]);
    assert!(host.frames.try_recv().is_err());
    hubs[0].close_owner_channels("other").await;
    assert!(host.frames.try_recv().is_err());
    assert_eq!(hubs[0].owner_channel_count(), 0);
    for task in tasks {
        task.abort();
    }
}

#[test]
fn each_owner_socket_is_bounded() {
    let owners = OwnerChannels::default();
    let host = ConnRef::new("host", "r1");
    for n in 0..MAX_OWNER_CHANNELS {
        assert!(owners.open("owner", &host, &format!("native_{n}")));
    }
    assert!(!owners.open("owner", &host, "native_over"));
    assert!(owners.open("owner", &host, "native_0"), "a repeated open is not a new handle");
    assert!(owners.open("other", &host, "native_0"));
    owners.closed("owner", &host, Some("native_0"));
    assert!(owners.open("owner", &host, "native_over"));
}
