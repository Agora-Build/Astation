use super::host_lock::tests::{call, code, state, statement, ENV};
use super::*;
use crate::{
    cluster::{
        bus::{BroadcastMessage, BusEvent, InboxMessage, ReplicaBus},
        directory::InMemoryRoomDirectory,
        ConnRef, StoreError,
    },
    relay::{
        tests::{next_client_json, send_json, spawn_relay, TestSocket},
        HubParts, HOST_COPY_PROBE_WAIT,
    },
    remote_api::{
        host_route_tests::{proof, prove},
        push_ingress::tests::Fixture,
    },
    station_integrations::tests::attach_test_room_owner,
    test_database::TestDatabase,
};
use atem_client::{
    encoding::{b64u, enc},
    host_route::HostChallenge,
    membership::Role,
};
use axum::{http::Method, Router};
use futures_util::StreamExt;
use tokio::{sync::mpsc, task::JoinHandle};

const ORIGIN: &str = "https://station-dev.agora.build";
const CUSTODY_READ: &str = "astation-custody-read-v1";
/// The P-256 secrets of the fixture's manager (the device `phone`), a second
/// custodian and a member without `manage`.
const PHONE: [u8; 32] = [1; 32];
const TABLET: [u8; 32] = [9; 32];
const VIEWER: [u8; 32] = [11; 32];

/// The document's form, built here and not by the code under test:
/// `enc([label, jcs({"challenge", "device_id", "genesis_hash", "host_id"})])`.
fn sign(
    secret: &[u8; 32],
    label: &str,
    genesis: &str,
    host: &str,
    device: &str,
    challenge: &str,
) -> String {
    use p256::ecdsa::{signature::Signer, Signature, SigningKey};
    let body = format!(
        r#"{{"challenge":"{challenge}","device_id":"{device}","genesis_hash":"{genesis}","host_id":"{host}"}}"#
    );
    let message = enc(&[label.as_bytes(), body.as_bytes()]);
    let sig: Signature = SigningKey::from_slice(secret).unwrap().sign(&message);
    b64u(&sig.normalize_s().unwrap_or(sig).to_bytes())
}

fn router(state: &AppState) -> Router {
    Router::new()
        .nest("/api/remote/v1", crate::remote_api::routes())
        .with_state(state.clone())
}

/// One replica: its store on its own pool, and its relay.
async fn replica(pool: PgPool) -> AppState {
    let store = RecoveryStore::postgres(pool);
    store.configure_delegated(ORIGIN, 1).await.unwrap();
    attach_test_room_owner(&store, ORIGIN).await;
    state(store)
}

/// A link of `host-a` proves on `state`'s replica and is published, as the
/// socket handler does it. `address`: where the link comes from, or `None`
/// when its network was never recorded.
async fn link(state: &AppState, f: &Fixture, address: Option<&str>) -> ConnRef {
    let connection = ConnRef::new(&uuid::Uuid::new_v4().to_string(), "peer");
    let challenge = HostChallenge::new("phone");
    let message = proof(&f.keys, &f.host_key, &f.log, &challenge, "host-a").to_string();
    let (binding, _) = state
        .recovery
        .admit_host(
            &message,
            challenge.nonce,
            "phone",
            "host-a",
            connection.clone(),
        )
        .await
        .unwrap();
    if let Some(address) = address {
        state.recovery.record_host_link(&binding, address).await;
    }
    shown(state, &connection).await;
    connection
}

/// The shared directory, as `state`'s replica reads it, holds the link.
async fn shown(state: &AppState, connection: &ConnRef) {
    let now = chrono::Utc::now().timestamp();
    state
        .relay
        .ensure_room("phone", "identity", now)
        .await
        .unwrap();
    state
        .relay
        .directory()
        .join_atem("phone", "host-a", connection)
        .await
        .unwrap();
}

struct Station {
    db: TestDatabase,
    state: AppState,
    app: Router,
    f: Fixture,
    genesis: String,
}

/// The fixture's list for "alice": the custodians `phone` and `tablet`, the
/// member `viewer` without `manage`, and the host `host-a`.
async fn station() -> Station {
    let db = TestDatabase::migrated(ENV, 8).await;
    let state = replica(db.pool.clone()).await;
    station_on(db, state).await
}

async fn station_on(db: TestDatabase, state: AppState) -> Station {
    let mut f = Fixture::new(now().wall_ms);
    f.add_native("viewer", &VIEWER, &[Role::View]);
    f.add_native(
        "tablet",
        &TABLET,
        &[Role::Control, Role::Manage, Role::View],
    );
    f.publish(&state.recovery).await;
    Station {
        app: router(&state),
        genesis: f.log.genesis_hash().to_hex(),
        db,
        state,
        f,
    }
}

impl Station {
    async fn link(&self, address: &str) -> ConnRef {
        link(&self.state, &self.f, Some(address)).await
    }

    async fn closed(&self, connection: &ConnRef) {
        let left = self
            .state
            .relay
            .directory()
            .leave_atem("phone", "host-a", &connection.conn)
            .await
            .unwrap();
        assert!(left.removed);
    }

    async fn challenge(&self, device: &str) -> (StatusCode, Value) {
        let uri = format!("/api/remote/v1/logs/{}/custody/challenges", self.genesis);
        let body = json!({"device_id": device});
        call(
            &self.app,
            Method::POST,
            &uri,
            Some("Bearer alice"),
            &[],
            Some(&body),
        )
        .await
    }

    async fn fresh(&self, device: &str) -> String {
        let (status, minted) = self.challenge(device).await;
        assert_eq!(status, StatusCode::OK, "{minted}");
        minted["challenge"].as_str().unwrap().to_owned()
    }

    fn signed(&self, secret: &[u8; 32], host: &str, device: &str, challenge: &str) -> String {
        sign(
            secret,
            ASTATION_HOST_UNLOCKED,
            &self.genesis,
            host,
            device,
            challenge,
        )
    }

    /// The report as sent: the status and the error code, empty for none.
    async fn send(
        &self,
        host: &str,
        device: &str,
        challenge: &str,
        signature: &str,
    ) -> (StatusCode, String) {
        send(
            &self.app,
            &self.genesis,
            "alice",
            host,
            device,
            challenge,
            signature,
        )
        .await
    }

    /// `device`'s report about `host-a`, signed by `secret` over a fresh challenge of its own.
    async fn report(&self, device: &str, secret: &[u8; 32]) -> (StatusCode, String) {
        let challenge = self.fresh(device).await;
        let signature = self.signed(secret, "host-a", device, &challenge);
        self.send("host-a", device, &challenge, &signature).await
    }

    async fn read(&self) -> Value {
        let (status, body) = read(&self.app, &self.genesis, "alice", "host-a").await;
        assert_eq!(status, StatusCode::OK, "{body}");
        body
    }

    async fn network(&self) -> String {
        self.read().await["network"].as_str().unwrap().to_owned()
    }

    /// When the last unlock was recorded, if one was.
    async fn recorded_at(&self) -> Option<i64> {
        sqlx::query_scalar("SELECT unlocked_at_ms FROM station_host_links WHERE host_id='host-a'")
            .fetch_optional(&self.db.pool)
            .await
            .unwrap()
            .flatten()
    }

    /// A lock statement of `host-a` by the phone, stored.
    async fn lock(&self, counter: u64, locked: bool) {
        let lock = statement("account-test", "phone", "host-a", counter, locked, true);
        let uri = format!("/api/remote/v1/logs/{}/hosts/host-a/lock", self.genesis);
        let alice = Some("Bearer alice");
        let put = call(&self.app, Method::PUT, &uri, alice, &[], Some(&lock)).await;
        assert_eq!(put, (StatusCode::OK, json!({"counter": counter})));
    }

    /// A socket of `host-a` from `address` that proved to be the host.
    async fn proved(&self, base: &str, address: &str) -> TestSocket {
        let mut socket = connect_from(base, Some(address)).await;
        prove(
            &mut socket,
            &self.f.keys,
            &self.f.host_key,
            &self.f.log,
            "host-a",
        )
        .await;
        // The heads: a link replaced before they are out closes and answers no ping.
        next_client_json(&mut socket).await;
        socket
    }

    /// The relay's sockets end first, so none is still writing to the schema as it goes.
    async fn done(self) {
        self.state.relay.drain(Duration::from_secs(5)).await;
        drop((self.app, self.state));
        self.db.cleanup().await;
    }
}

/// `copies` in the link read and in presence, which must agree.
async fn marked(app: &Router, genesis: &str) -> bool {
    let (status, link) = read(app, genesis, "alice", "host-a").await;
    assert_eq!(status, StatusCode::OK, "{link}");
    let uri = format!("/api/remote/v1/hosts/presence?genesis={genesis}");
    let alice = Some("Bearer alice");
    let (status, presence) = call(app, Method::GET, &uri, alice, &[], None).await;
    assert_eq!(status, StatusCode::OK, "{presence}");
    let listed = presence["copies"] == json!(["host-a"]);
    assert!(listed || presence["copies"] == json!([]), "{presence}");
    assert_eq!(link["copies"], listed, "{link} {presence}");
    listed
}

/// Waits for the mark. Presence is limited per login, so only the link read polls.
async fn becomes_marked(app: &Router, genesis: &str) {
    // Well past one probe: a loaded machine has taken more than two.
    let seen = tokio::time::timeout(HOST_COPY_PROBE_WAIT * 5, async {
        while read(app, genesis, "alice", "host-a").await.1["copies"] != true {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    assert!(seen.is_ok(), "the host was never marked");
    assert!(marked(app, genesis).await);
}

/// A host process on its link: it reads, so it answers pings, until the link closes.
fn running(mut socket: TestSocket) -> JoinHandle<()> {
    tokio::spawn(async move { while let Some(Ok(_)) = socket.next().await {} })
}

async fn closes(link: JoinHandle<()>) {
    tokio::time::timeout(Duration::from_secs(3), link)
        .await
        .expect("Station left the earlier link open")
        .unwrap();
}

async fn send(
    app: &Router,
    genesis: &str,
    login: &str,
    host: &str,
    device: &str,
    challenge: &str,
    signature: &str,
) -> (StatusCode, String) {
    let uri = format!("/api/remote/v1/logs/{genesis}/hosts/{host}/custody/{device}/unlocked");
    let headers = [
        ("astation-custody-challenge", challenge),
        ("astation-custody-signature", signature),
    ];
    let login = format!("Bearer {login}");
    let (status, body) = call(app, Method::POST, &uri, Some(&login), &headers, None).await;
    (status, code(&body).to_owned())
}

async fn read(app: &Router, genesis: &str, login: &str, host: &str) -> (StatusCode, Value) {
    let uri = format!("/api/remote/v1/logs/{genesis}/hosts/{host}/link");
    let login = format!("Bearer {login}");
    call(app, Method::GET, &uri, Some(&login), &[], None).await
}

fn refused() -> (StatusCode, String) {
    (StatusCode::FORBIDDEN, "custody_read_refused".into())
}

fn not_connected() -> (StatusCode, String) {
    (StatusCode::CONFLICT, "host_not_connected".into())
}

fn recorded() -> (StatusCode, String) {
    (StatusCode::NO_CONTENT, String::new())
}

#[test]
fn a_network_is_a_public_ipv4_address_or_an_ipv6_64() {
    assert_eq!(network("203.0.113.7"), Some(vec![203, 0, 113, 7]));
    assert_ne!(network("203.0.113.7"), network("203.0.113.8"));
    // An IPv4 address written as IPv6 is the same network.
    assert_eq!(network("::ffff:203.0.113.7"), network("203.0.113.7"));
    // Addresses of one /64 are one network; the next /64 is another.
    let home = network("2001:db8:1:2::10");
    assert_eq!(home, Some(vec![0x20, 0x01, 0x0d, 0xb8, 0, 1, 0, 2]));
    assert_eq!(home, network("2001:db8:1:2:ffff:ffff:ffff:1"));
    assert_ne!(home, network("2001:db8:1:3::10"));
    // No public network: Station can't tell.
    for address in [
        "unknown",
        "",
        "203.0.113.7:443",
        "127.0.0.1",
        "10.0.0.5",
        "172.16.4.4",
        "192.168.1.20",
        "169.254.0.9",
        "0.0.0.0",
        "::1",
        "::",
        "::ffff:10.0.0.5",
        "fd00::1",
        "fe80::1",
    ] {
        assert_eq!(network(address), None, "{address}");
    }
}

#[tokio::test]
async fn link_routes_answer_only_an_account_login_and_need_the_database() {
    let app = router(&state(RecoveryStore::disabled()));
    let genesis = "a".repeat(64);
    let challenge = b64u(&[7; 32]);
    let signature = b64u(&[8; 64]);
    let headers = [
        ("astation-custody-challenge", challenge.as_str()),
        ("astation-custody-signature", signature.as_str()),
    ];
    let report = format!("/api/remote/v1/logs/{genesis}/hosts/host-a/custody/phone/unlocked");
    let link = format!("/api/remote/v1/logs/{genesis}/hosts/host-a/link");
    for (authorization, status, error) in [
        (None, StatusCode::UNAUTHORIZED, "account_login_required"),
        // A host's own login is its pairing session, never an account login.
        (
            Some("session 6f0c2a9e-3b1d-4c8e-9a7f-2d5e1b3c4a6f"),
            StatusCode::UNAUTHORIZED,
            "account_login_required",
        ),
        (
            Some("Bearer rejected"),
            StatusCode::UNAUTHORIZED,
            "account_login_required",
        ),
        (
            Some("Bearer unscoped"),
            StatusCode::FORBIDDEN,
            "insufficient_scope",
        ),
        (
            Some("Bearer alice"),
            StatusCode::SERVICE_UNAVAILABLE,
            "link_unavailable",
        ),
    ] {
        let sent = call(&app, Method::POST, &report, authorization, &headers, None).await;
        assert_eq!(
            (sent.0, code(&sent.1)),
            (status, error),
            "{authorization:?}"
        );
        let read = call(&app, Method::GET, &link, authorization, &[], None).await;
        assert_eq!(
            (read.0, code(&read.1)),
            (status, error),
            "{authorization:?}"
        );
    }
    // A malformed path or header is refused before storage is asked.
    let short = [
        ("astation-custody-challenge", "short"),
        ("astation-custody-signature", signature.as_str()),
    ];
    let unsigned = [("astation-custody-challenge", challenge.as_str())];
    let other = report.replace(&genesis, "not-a-genesis");
    for (uri, headers) in [
        (&report, &short[..]),
        (&report, &unsigned[..]),
        (&report, &[][..]),
        (&other, &headers[..]),
    ] {
        let sent = call(&app, Method::POST, uri, Some("Bearer alice"), headers, None).await;
        assert_eq!(
            (sent.0, code(&sent.1)),
            (StatusCode::BAD_REQUEST, "invalid_custody_request"),
            "{uri} {headers:?}"
        );
    }
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_link_compares_the_links_network_with_the_one_at_the_last_reported_unlock() {
    let s = station().await;
    let unknown = |connected: bool| json!({"connected": connected, "network": "unknown", "copies": false, "lock": null});
    assert_eq!(s.read().await, unknown(false));
    assert_eq!(s.report("phone", &PHONE).await, not_connected());

    // A link, and no unlock reported yet.
    let first = s.link("203.0.113.7").await;
    assert_eq!(s.read().await, unknown(true));
    let before = now().wall_ms as i64;
    assert_eq!(s.report("phone", &PHONE).await, recorded());
    assert_eq!(s.network().await, "same");
    assert!(s.recorded_at().await.unwrap() >= before);

    // An ordinary reconnect from the same address, then one from another.
    s.closed(&first).await;
    assert_eq!(s.read().await, unknown(false));
    s.link("203.0.113.7").await;
    assert_eq!(s.network().await, "same");
    s.link("198.51.100.9").await;
    assert_eq!(s.network().await, "changed");
    // Station holds keyed hashes, never an address.
    let row: String = sqlx::query_scalar("SELECT row_to_json(l)::text FROM station_host_links l")
        .fetch_one(&s.db.pool)
        .await
        .unwrap();
    assert!(!row.contains("198.51") && !row.contains("203.0"), "{row}");
    let (link_network, unlock_network): (Vec<u8>, Vec<u8>) =
        sqlx::query_as("SELECT link_network, unlock_network FROM station_host_links")
            .fetch_one(&s.db.pool)
            .await
            .unwrap();
    assert_eq!((link_network.len(), unlock_network.len()), (32, 32));
    assert!(!link_network
        .windows(4)
        .any(|part| part == [198, 51, 100, 9]));

    // The owner's next unlock there is reported: that network is the recorded one.
    assert_eq!(s.report("tablet", &TABLET).await, recorded());
    assert_eq!(s.network().await, "same");
    let at = s.recorded_at().await;

    // A link whose address Station can't tell, or never recorded: nothing to
    // compare, and a report records nothing.
    for address in [Some("127.0.0.1"), Some("unknown"), None] {
        link(&s.state, &s.f, address).await;
        assert_eq!(s.read().await, unknown(true), "{address:?}");
        assert_eq!(s.report("phone", &PHONE).await, not_connected());
        assert_eq!(s.recorded_at().await, at);
    }
    s.link("198.51.100.9").await;
    assert_eq!(s.network().await, "same");

    // The lock statement comes with the read.
    let lock = statement("account-test", "phone", "host-a", 1, false, true);
    let uri = format!("/api/remote/v1/logs/{}/hosts/host-a/lock", s.genesis);
    let alice = Some("Bearer alice");
    let put = call(&s.app, Method::PUT, &uri, alice, &[], Some(&lock)).await;
    assert_eq!(put, (StatusCode::OK, json!({"counter": 1})));
    assert_eq!(
        s.read().await,
        json!({"connected": true, "network": "same", "copies": false, "lock": lock})
    );
    s.done().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_link_takes_an_ipv6_64_as_one_network() {
    let s = station().await;
    s.link("2001:db8:1:2::10").await;
    assert_eq!(s.report("phone", &PHONE).await, recorded());
    assert_eq!(s.network().await, "same");
    // Another address of the same /64, as a privacy address change gives.
    s.link("2001:db8:1:2:5c1f:9aff:fe02:77").await;
    assert_eq!(s.network().await, "same");
    // Two /64s are two networks.
    s.link("2001:db8:1:3::10").await;
    assert_eq!(s.network().await, "changed");
    // An IPv4 address a proxy wrote as IPv6 is that IPv4 network.
    s.link("::ffff:203.0.113.7").await;
    assert_eq!(s.report("phone", &PHONE).await, recorded());
    s.link("203.0.113.7").await;
    assert_eq!(s.network().await, "same");
    s.done().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_unlock_report_needs_a_custodians_own_fresh_signed_challenge_and_a_failure_records_nothing(
) {
    let s = station().await;
    s.link("203.0.113.7").await;
    let used = s.fresh("phone").await;
    let signature = s.signed(&PHONE, "host-a", "phone", &used);
    assert_eq!(
        s.send("host-a", "phone", &used, &signature).await,
        recorded()
    );
    s.link("198.51.100.9").await;
    assert_eq!(s.network().await, "changed");
    let at = s.recorded_at().await;

    // A spent challenge.
    assert_eq!(
        s.send("host-a", "phone", &used, &signature).await,
        refused()
    );
    // Another key's signature, which spends the challenge all the same.
    let c = s.fresh("phone").await;
    let wrong = s.signed(&TABLET, "host-a", "phone", &c);
    assert_eq!(s.send("host-a", "phone", &c, &wrong).await, refused());
    let right = s.signed(&PHONE, "host-a", "phone", &c);
    assert_eq!(s.send("host-a", "phone", &c, &right).await, refused());
    // Another device's challenge, on either device's path.
    let c = s.fresh("tablet").await;
    let signature = s.signed(&PHONE, "host-a", "phone", &c);
    assert_eq!(s.send("host-a", "phone", &c, &signature).await, refused());
    let c = s.fresh("phone").await;
    let signature = s.signed(&TABLET, "host-a", "tablet", &c);
    assert_eq!(s.send("host-a", "tablet", &c, &signature).await, refused());
    // A challenge Station never made, and one that ran out.
    let c = b64u(&[5; 32]);
    let signature = s.signed(&PHONE, "host-a", "phone", &c);
    assert_eq!(s.send("host-a", "phone", &c, &signature).await, refused());
    let c = s.fresh("phone").await;
    sqlx::query("UPDATE station_custody_challenges SET expires_at_ms=1")
        .execute(&s.db.pool)
        .await
        .unwrap();
    let signature = s.signed(&PHONE, "host-a", "phone", &c);
    assert_eq!(s.send("host-a", "phone", &c, &signature).await, refused());
    // Signed for another host than the path's, or as a custody read.
    let c = s.fresh("phone").await;
    let signature = s.signed(&PHONE, "host-b", "phone", &c);
    assert_eq!(s.send("host-a", "phone", &c, &signature).await, refused());
    let c = s.fresh("phone").await;
    let as_read = sign(&PHONE, CUSTODY_READ, &s.genesis, "host-a", "phone", &c);
    assert_eq!(s.send("host-a", "phone", &c, &as_read).await, refused());
    // A member device that isn't a custodian gets no challenge, and a
    // custodian's challenge doesn't serve it.
    let (status, body) = s.challenge("viewer").await;
    assert_eq!(
        (status, code(&body)),
        (StatusCode::FORBIDDEN, "custody_read_refused")
    );
    let c = s.fresh("phone").await;
    let signature = s.signed(&VIEWER, "host-a", "viewer", &c);
    assert_eq!(s.send("host-a", "viewer", &c, &signature).await, refused());
    // Another login, and a list that isn't there.
    let c = s.fresh("phone").await;
    let signature = s.signed(&PHONE, "host-a", "phone", &c);
    let missing = (StatusCode::NOT_FOUND, "recovery_record_not_found".into());
    let (app, list) = (&s.app, s.genesis.as_str());
    let other = send(app, list, "mallory", "host-a", "phone", &c, &signature).await;
    assert_eq!(other, missing);
    let nowhere = "0".repeat(64);
    let unknown = send(app, &nowhere, "alice", "host-a", "phone", &c, &signature).await;
    assert_eq!(unknown, missing);
    // A host that isn't on the list.
    let signature = s.signed(&PHONE, "host-z", "phone", &c);
    assert_eq!(
        s.send("host-z", "phone", &c, &signature).await,
        (StatusCode::NOT_FOUND, "host_not_found".into())
    );

    // None of them moved the recorded network.
    assert_eq!(s.network().await, "changed");
    assert_eq!(s.recorded_at().await, at);
    // A report's signature doesn't read a custody copy.
    let c = s.fresh("phone").await;
    let signature = s.signed(&PHONE, "host-a", "phone", &c);
    let uri = format!("/api/remote/v1/logs/{list}/hosts/host-a/custody/phone");
    let headers = [
        ("astation-custody-challenge", c.as_str()),
        ("astation-custody-signature", signature.as_str()),
    ];
    let alice = Some("Bearer alice");
    let copy = call(app, Method::GET, &uri, alice, &headers, None).await;
    assert_eq!(
        (copy.0, code(&copy.1)),
        (StatusCode::FORBIDDEN, "custody_read_refused")
    );

    // The other custodian's own report moves it.
    assert_eq!(s.report("tablet", &TABLET).await, recorded());
    assert_eq!(s.network().await, "same");

    // A removed host has no link to report or read.
    let (removed, head) = (s.f.remove_host(), s.f.log.head());
    let appended = s
        .state
        .recovery
        .append_test_entry(list, "alice", removed, head)
        .await;
    assert_eq!(appended, StatusCode::OK);
    let host_not_found = (StatusCode::NOT_FOUND, "host_not_found".to_owned());
    assert_eq!(s.report("phone", &PHONE).await, host_not_found);
    let (status, body) = read(app, list, "alice", "host-a").await;
    assert_eq!((status, code(&body).to_owned()), host_not_found);
    s.done().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_link_read_answers_only_the_lists_login_about_a_current_host() {
    let s = station().await;
    s.link("203.0.113.7").await;
    let nowhere = "0".repeat(64);
    for (list, login, host, error) in [
        (
            s.genesis.as_str(),
            "mallory",
            "host-a",
            "recovery_record_not_found",
        ),
        (
            nowhere.as_str(),
            "alice",
            "host-a",
            "recovery_record_not_found",
        ),
        (
            "not-a-genesis",
            "alice",
            "host-a",
            "recovery_record_not_found",
        ),
        (s.genesis.as_str(), "alice", "host-z", "host_not_found"),
        // A member device of the list is no host.
        (s.genesis.as_str(), "alice", "viewer", "host_not_found"),
    ] {
        let (status, body) = read(&s.app, list, login, host).await;
        assert_eq!(
            (status, code(&body)),
            (StatusCode::NOT_FOUND, error),
            "{login} {host}"
        );
    }
    s.done().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_link_two_replicas_read_one_recorded_network() {
    let s = station().await;
    let pool = s.db.reconnect(4).await;
    let other = replica(pool.clone()).await;
    let app = router(&other);
    let list = s.genesis.as_str();

    // The link proves on one replica; the report and the read reach the other.
    let first = s.link("203.0.113.7").await;
    shown(&other, &first).await;
    let c = s.fresh("phone").await;
    let signature = s.signed(&PHONE, "host-a", "phone", &c);
    let sent = send(&app, list, "alice", "host-a", "phone", &c, &signature).await;
    assert_eq!(sent, recorded());
    for replica in [&app, &s.app] {
        let (_, body) = read(replica, list, "alice", "host-a").await;
        assert_eq!(body["network"], "same");
    }
    // The next links prove on the other replica: one key, so one hash for one network.
    let second = link(&other, &s.f, Some("203.0.113.7")).await;
    shown(&s.state, &second).await;
    assert_eq!(s.network().await, "same");
    let third = link(&other, &s.f, Some("198.51.100.9")).await;
    shown(&s.state, &third).await;
    for replica in [&app, &s.app] {
        let (_, body) = read(replica, list, "alice", "host-a").await;
        assert_eq!(body["network"], "changed");
    }
    let keys: i64 = sqlx::query_scalar("SELECT count(*) FROM station_link_key")
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(keys, 1);
    drop((app, other));
    pool.close().await;
    s.done().await;
}

async fn connect_from(base: &str, address: Option<&str>) -> TestSocket {
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    let mut request = format!("{base}?role=atem&code=phone&atem_id=host-a")
        .into_client_request()
        .unwrap();
    if let Some(address) = address {
        request
            .headers_mut()
            .insert("cf-connecting-ip", address.parse().unwrap());
    }
    tokio_tungstenite::connect_async(request).await.unwrap().0
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_link_records_the_network_a_proving_socket_comes_from() {
    let s = station().await;
    let (base, server) = spawn_relay(s.state.clone()).await;

    let mut host = connect_from(&base, Some("203.0.113.7")).await;
    prove(&mut host, &s.f.keys, &s.f.host_key, &s.f.log, "host-a").await;
    // Recorded before the link shows as connected.
    assert_eq!(s.read().await["connected"], true);
    assert_eq!(s.report("phone", &PHONE).await, recorded());
    assert_eq!(s.network().await, "same");

    let mut moved = connect_from(&base, Some("198.51.100.9")).await;
    prove(&mut moved, &s.f.keys, &s.f.host_key, &s.f.log, "host-a").await;
    assert_eq!(s.network().await, "changed");

    // No header from a proxy: the socket's own loopback address names no network.
    let mut local = connect_from(&base, None).await;
    prove(&mut local, &s.f.keys, &s.f.host_key, &s.f.log, "host-a").await;
    assert_eq!(s.network().await, "unknown");
    assert_eq!(s.report("phone", &PHONE).await, not_connected());
    s.done().await;
    server.abort();
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_copy_marks_a_host_whose_earlier_link_still_answers_until_a_lock_is_cleared()
{
    let s = station().await;
    let (base, server) = spawn_relay(s.state.clone()).await;
    let (app, list) = (&s.app, s.genesis.as_str());
    let first = running(s.proved(&base, "203.0.113.7").await);
    assert!(!marked(app, list).await);

    // The same host proves on a second link while the first still answers.
    let second = running(s.proved(&base, "198.51.100.9").await);
    becomes_marked(app, list).await;
    closes(first).await;

    // A statement with `locked` set leaves the mark; one with it clear ends it.
    s.lock(1, true).await;
    assert!(marked(app, list).await);
    s.lock(2, false).await;
    assert!(!marked(app, list).await);

    // A later copy marks again, and the stored bytes sent again are no later statement.
    let third = running(s.proved(&base, "203.0.113.7").await);
    becomes_marked(app, list).await;
    closes(second).await;
    s.lock(2, false).await;
    assert!(marked(app, list).await);

    // `locked` clear after `locked` clear needs no confirmation, so it leaves the mark.
    s.lock(3, false).await;
    assert!(marked(app, list).await);
    s.lock(4, true).await;
    s.lock(5, false).await;
    assert!(!marked(app, list).await);

    // Presence lists current hosts only; the link read has no removed host.
    let (removed, head) = (s.f.remove_host(), s.f.log.head());
    let appended = s
        .state
        .recovery
        .append_test_entry(list, "alice", removed, head)
        .await;
    assert_eq!(appended, StatusCode::OK);
    let uri = format!("/api/remote/v1/hosts/presence?genesis={list}");
    let alice = Some("Bearer alice");
    let (_, presence) = call(app, Method::GET, &uri, alice, &[], None).await;
    assert_eq!(presence, json!({"connected": [], "copies": []}));
    s.done().await;
    closes(third).await;
    server.abort();
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_copy_an_ordinary_reconnect_does_not_mark_the_host() {
    let s = station().await;
    let (base, server) = spawn_relay(s.state.clone()).await;
    let (app, list) = (&s.app, s.genesis.as_str());

    // The earlier link is gone: the host closed it before it came back.
    let mut gone = s.proved(&base, "203.0.113.7").await;
    gone.close(None).await.unwrap();
    while s.read().await["connected"] == true {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    // The earlier link is silent: still open at Station, with nobody behind it.
    let mut silent = s.proved(&base, "203.0.113.7").await;
    let current = running(s.proved(&base, "198.51.100.9").await);
    tokio::time::sleep(HOST_COPY_PROBE_WAIT + Duration::from_millis(500)).await;
    assert!(!marked(app, list).await);
    assert_eq!(s.read().await["connected"], true);
    // Station closed the silent link once its ping went unanswered.
    let closed = tokio::time::timeout(Duration::from_secs(3), async {
        while let Some(Ok(_)) = silent.next().await {}
    })
    .await;
    assert!(closed.is_ok(), "Station left the silent link open");
    assert!(!marked(app, list).await);
    s.done().await;
    closes(current).await;
    server.abort();
}

/// The link a removed host may still read its removal on (`removed_host.rs`).
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_link_and_copy_know_nothing_of_a_removed_hosts_link() {
    let s = station().await;
    let (base, server) = spawn_relay(s.state.clone()).await;
    let list = s.genesis.as_str();
    // The link it had as a host still answers pings: another route of the host would mark a copy.
    let earlier = running(s.proved(&base, "203.0.113.7").await);
    let removed = s.state.recovery.append_test_entry(list, "alice", s.f.remove_host(), s.f.log.head()).await;
    assert_eq!(removed, StatusCode::OK);
    let rows = || async {
        let link: (String, Option<Vec<u8>>, bool) =
            sqlx::query_as("SELECT link, link_network, copies FROM station_host_links")
                .fetch_one(&s.db.pool)
                .await
                .unwrap();
        let root: Value = sqlx::query_scalar("SELECT state FROM remote_recovery_roots")
            .fetch_one(&s.db.pool)
            .await
            .unwrap();
        (link, root)
    };
    let before = rows().await;

    let mut host = connect_from(&base, Some("198.51.100.9")).await;
    let challenge = next_client_json(&mut host).await.to_string();
    let challenge = HostChallenge::parse(challenge.as_bytes()).unwrap();
    let proof = proof(&s.f.keys, &s.f.host_key, &s.f.log, &challenge, "host-a");
    send_json(&mut host, proof).await;
    assert_eq!(next_client_json(&mut host).await["code"], "unknown_host");
    tokio::time::sleep(HOST_COPY_PROBE_WAIT + Duration::from_millis(500)).await;
    send_json(&mut host, json!({"type":"relay","op":"membership_fetch","after":0})).await;
    let page = next_client_json(&mut host).await;
    assert_eq!(page["head"]["seq"], s.f.log.head().seq + 1);
    assert_eq!(rows().await, before);
    let uri = format!("/api/remote/v1/hosts/presence?genesis={list}");
    let (_, presence) = call(&s.app, Method::GET, &uri, Some("Bearer alice"), &[], None).await;
    assert_eq!(presence, json!({"connected": [], "copies": []}));
    s.done().await;
    closes(earlier).await;
    server.abort();
}

/// Both replicas' inboxes, read by the production dispatcher.
#[derive(Default)]
struct TestBus(std::sync::Mutex<HashMap<String, mpsc::UnboundedSender<BusEvent>>>);

#[async_trait::async_trait]
impl ReplicaBus for TestBus {
    fn backend_name(&self) -> &'static str {
        "test"
    }
    async fn send_inbox(&self, replica: &str, message: InboxMessage) -> Result<(), StoreError> {
        // Serialized, as it crosses between replicas.
        let message = serde_json::from_str(&serde_json::to_string(&message).unwrap()).unwrap();
        let _ = self.0.lock().unwrap()[replica].send(BusEvent::Inbox(message));
        Ok(())
    }
    async fn broadcast(&self, message: BroadcastMessage) -> Result<(), StoreError> {
        for inbox in self.0.lock().unwrap().values() {
            let _ = inbox.send(BusEvent::Broadcast(message.clone()));
        }
        Ok(())
    }
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_host_copy_two_replicas_mark_a_host_whose_links_are_on_each() {
    let db = TestDatabase::migrated(ENV, 8).await;
    let pool = db.reconnect(8).await;
    let bus = Arc::new(TestBus::default());
    let directory = InMemoryRoomDirectory::new();
    let mut replicas = Vec::new();
    let mut tasks = Vec::new();
    for (id, pool) in [("one", db.pool.clone()), ("two", pool.clone())] {
        let mut state = replica(pool).await;
        let (inbox, events) = mpsc::unbounded_channel();
        bus.0.lock().unwrap().insert(id.into(), inbox);
        state.relay = RelayHub::from_parts(HubParts {
            replica_id: id.into(),
            bus: bus.clone(),
            ..HubParts::single_instance(directory.clone(), Duration::from_secs(2))
        });
        tasks.push(
            state
                .relay
                .spawn_bus_dispatcher(state.identity.clone(), events),
        );
        replicas.push(state);
    }
    let other = replicas.remove(1);
    let s = station_on(db, replicas.remove(0)).await;
    let (other_app, list) = (router(&other), s.genesis.as_str());
    let (one, server_one) = spawn_relay(s.state.clone()).await;
    let (two, server_two) = spawn_relay(other.clone()).await;

    // The first link is on one replica; the second proves on the other, which
    // asks the first link's replica to ping it.
    let first = running(s.proved(&one, "203.0.113.7").await);
    let second = running(s.proved(&two, "198.51.100.9").await);
    becomes_marked(&other_app, list).await;
    assert!(marked(&s.app, list).await);
    closes(first).await;
    assert_eq!(s.read().await["connected"], true);

    // Either replica stores the statement that ends the mark for both: the one that clears a lock.
    s.lock(1, true).await;
    assert!(marked(&other_app, list).await);
    s.lock(2, false).await;
    assert!(!marked(&other_app, list).await);
    other.relay.drain(Duration::from_secs(5)).await;
    closes(second).await;
    drop((other_app, other));
    pool.close().await;
    s.done().await;
    for task in tasks.into_iter().chain([server_one, server_two]) {
        task.abort();
    }
}
