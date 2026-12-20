//! A manager removed from the signed list keeps its account login and device key. At the new
//! head every Station surface that checks a native member refuses it, and what was sealed or
//! kept for it is deleted in the removal's transaction.
use super::*;
use crate::remote_api::{host_route_tests::proof, push_ingress::tests::Fixture};
use crate::test_database::TestDatabase;
use atem_client::{
    custody::Outcome,
    domain::ASTATION_CUSTODY_READ,
    encoding::{b64u, enc},
    host_route::HostChallenge,
    membership::{sign_entry, Member, MemberKind, Role},
    KeyId, KeyProvider,
};
use axum::{http::Method, http::Request, Router};
use p256::ecdsa::{signature::Signer, Signature, SigningKey};
use tower::ServiceExt;

const ORIGIN: &str = "https://station-dev.agora.build";
/// The fixture's phone, the tablet that is removed, and a laptop without `manage`.
const PHONE: [u8; 32] = [1; 32];
const TABLET: [u8; 32] = [9; 32];
const LAPTOP: [u8; 32] = [11; 32];
/// The account login every device of the account holds.
const LOGIN: &str = "alice";

fn sign(secret: &[u8; 32], message: &[u8]) -> String {
    let sig: Signature = SigningKey::from_slice(secret).unwrap().sign(message);
    b64u(&sig.normalize_s().unwrap_or(sig).to_bytes())
}

fn signed(label: &[u8], secret: &[u8; 32], body: Value) -> Value {
    let sig = sign(secret, &enc(&[label, jcs(&body).unwrap().as_bytes()]));
    json!({"body": body, "sig": sig})
}

struct Station {
    db: TestDatabase,
    store: Arc<RecoveryStore>,
    app: Router,
    f: Fixture,
    genesis: String,
    link: HostBinding,
}

impl Station {
    async fn new() -> Self {
        let db = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 8).await;
        let store = RecoveryStore::postgres_for_station(db.pool.clone(), None, Some(ORIGIN), None);
        store.configure_delegated(ORIGIN, 1).await.unwrap();
        crate::station_integrations::tests::attach_test_room_owner(&store, ORIGIN).await;
        let mut f = Fixture::new(now().wall_ms);
        f.add_native("tablet", &TABLET, &[Role::Control, Role::Manage, Role::View]);
        f.add_native("laptop", &LAPTOP, &[Role::Control, Role::View]);
        f.publish(&store).await;
        let challenge = HostChallenge::new("phone");
        let (link, _) = store
            .admit_host(
                &proof(&f.keys, &f.host_key, &f.log, &challenge, "host-a").to_string(),
                challenge.nonce,
                "phone",
                "host-a",
                crate::cluster::ConnRef::new(&uuid::Uuid::new_v4().to_string(), "local"),
            )
            .await
            .unwrap();
        let mut state = crate::tests::test_state();
        state.accounts = Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
            state.knowledge.clone(),
            state.vault.clone(),
            Arc::new(super::tests::TestAccountVerifier),
        ));
        state.recovery = store.clone();
        let app = Router::new().nest("/api/remote/v1", crate::remote_api::routes()).with_state(state);
        let genesis = f.log.genesis_hash().to_hex();
        Self { db, store, app, f, genesis, link }
    }

    async fn call(&self, method: Method, path: &str, headers: &[(&str, &str)], body: Option<Value>) -> (StatusCode, Value) {
        let mut request = Request::builder()
            .method(method)
            .uri(format!("/api/remote/v1/logs/{}/{path}", self.genesis))
            .header("authorization", format!("Bearer {LOGIN}"))
            .header("content-type", "application/json");
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        let body = body.map_or_else(Body::empty, |b| Body::from(b.to_string()));
        let response = self.app.clone().oneshot(request.body(body).unwrap()).await.unwrap();
        let status = response.status();
        let bytes = to_bytes(response.into_body(), 1 << 20).await.unwrap();
        (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
    }

    async fn append(&self, entry: &Entry, expected: Head) -> (StatusCode, Value) {
        let body = json!({"entry": entry.object().to_json(), "expected": expected.to_json()});
        self.call(Method::POST, "entries", &[], Some(body)).await
    }

    async fn challenge(&self, device: &str) -> (StatusCode, Value) {
        self.call(Method::POST, "custody/challenges", &[], Some(json!({"device_id": device}))).await
    }

    async fn custody_read(&self, device: &str, secret: &[u8; 32], challenge: &str) -> (StatusCode, Value) {
        let body = json!({"challenge": challenge, "device_id": device, "genesis_hash": self.genesis, "host_id": "host-a"});
        let sig = sign(secret, &enc(&[ASTATION_CUSTODY_READ.as_bytes(), jcs(&body).unwrap().as_bytes()]));
        let headers = [("astation-custody-challenge", challenge), ("astation-custody-signature", sig.as_str())];
        self.call(Method::GET, &format!("hosts/host-a/custody/{device}"), &headers, None).await
    }

    fn handoff(&self, signer: (&str, &[u8; 32]), target: &str) -> Value {
        let head = self.f.log.head();
        let context = json!({"version": 2, "account": self.f.log.account_id(), "genesis": self.genesis,
            "signer": signer.0, "target": target, "seq": head.seq, "head": head.hash.to_hex()});
        let (enc_text, ciphertext) = (b64u(&[8; 32]), b64u(&[9; 48]));
        let input = enc(&[b"astation-manager-handoff-v2".as_slice(), jcs(&context).unwrap().as_bytes(), enc_text.as_bytes(),
            ciphertext.as_bytes()]);
        json!({"context": context, "enc": enc_text, "ciphertext": ciphertext, "sig": sign(signer.1, &input)})
    }

    /// The laptop's signed request at the current head, with one commitment per `managers`.
    fn request(&self, id: &str, target: (&str, &[u8; 32]), managers: &[&str], opening: &[u8; 32]) -> Value {
        let created = now().wall_ms;
        let commitment = Hash32::of_enc(&[b"astation-manager-code-opening-v1".as_slice(), opening]).to_hex();
        let commitments: serde_json::Map<String, Value> =
            managers.iter().map(|m| (m.to_string(), json!(commitment))).collect();
        signed(b"astation-manager-request-v1", target.1, json!({"station": ORIGIN, "account": self.f.log.account_id(),
            "genesis": self.genesis, "head": self.f.log.head().hash.to_hex(), "id": id, "target": target.0,
            "name": "Laptop", "created": created, "expires": created + 120_000, "commitments": commitments}))
    }

    fn approval(request: &Value, signer: (&str, &[u8; 32]), opening: &[u8; 32]) -> Value {
        let hash = Hash32::of_enc(&[b"astation-manager-request-v1".as_slice(), jcs(&request["body"]).unwrap().as_bytes()]).to_hex();
        signed(b"astation-manager-decision-v1", signer.1,
            json!({"request": hash, "signer": signer.0, "answer": {"action": "approve", "opening": b64u(opening)}}))
    }

    async fn rows(&self, table: &str) -> i64 {
        sqlx::query_scalar(&format!("SELECT count(*) FROM {table} WHERE genesis_hash=$1"))
            .bind(&self.genesis)
            .fetch_one(&self.db.pool)
            .await
            .unwrap()
    }
}

fn code(body: &Value) -> &str {
    body["error"]["code"].as_str().unwrap_or_default()
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_a_removed_manager_is_refused_everywhere_with_its_old_login_and_key() {
    let mut s = Station::new().await;
    let opening = [5; 32];

    // Before the removal the tablet is a custodian with a copy, holds a fresh read challenge,
    // has handoffs in both directions, and is one of the laptop's two approvers.
    for device in ["phone", "tablet"] {
        let copy = custody::tests::fixture_copy(&s.f.keys, &s.f.host_key, &s.f.log, device, 1).to_bytes();
        assert_eq!(s.store.custody_put(&s.link, &copy).await.unwrap().unwrap().outcome, Outcome::Stored);
    }
    let (status, minted) = s.challenge("tablet").await;
    assert_eq!(status, StatusCode::OK);
    let held = minted["challenge"].as_str().unwrap().to_owned();
    for (signer, target) in [(("phone", &PHONE), "tablet"), (("tablet", &TABLET), "phone")] {
        let path = format!("manager-handoffs/{target}");
        assert_eq!(s.call(Method::PUT, &path, &[], Some(s.handoff(signer, target))).await.0, StatusCode::OK);
    }
    let pending = b64u(&[1; 32]);
    let request = s.request(&pending, ("laptop", &LAPTOP), &["phone", "tablet"], &opening);
    let path = format!("manager-requests/{pending}");
    assert_eq!(s.call(Method::PUT, &path, &[], Some(request.clone())).await.0, StatusCode::OK);

    let before = s.f.log.head();
    let removal = s.f.append("manager", "phone", Action::Remove { device_id: "tablet".into() });
    assert_eq!(s.append(&removal, before).await.0, StatusCode::OK);

    // What was kept for the tablet is gone in the removal's transaction, before any read.
    assert_eq!(s.rows("station_manager_handoffs").await, 0);
    let slots: Vec<String> = sqlx::query_scalar("SELECT device_id FROM station_custody_slots WHERE genesis_hash=$1")
        .bind(&s.genesis)
        .fetch_all(&s.db.pool)
        .await
        .unwrap();
    assert_eq!(slots, ["phone"]);

    // The device list: the tablet's signature no longer appends anything.
    s.f.keys.insert_p256(KeyId::new("rogue"), &[13; 32]).unwrap();
    s.f.keys.insert_x25519(KeyId::new("rogue-encryption"), &[13; 32]);
    let rogue = Member {
        device_id: "rogue".into(),
        auth_key: s.f.keys.public_key(&KeyId::new("rogue")).unwrap(),
        kind: MemberKind::Native {
            enc_key: s.f.keys.public_key(&KeyId::new("rogue-encryption")).unwrap(),
            roles: [Role::Control, Role::Manage, Role::View].into(),
        },
    };
    let draft = s.f.log.draft("tablet", s.f.created, &Action::Add { member: rogue });
    let entry = sign_entry(&s.f.keys, &KeyId::new("tablet"), draft).unwrap();
    let (status, body) = s.append(&entry, s.f.log.head()).await;
    assert_eq!((status, code(&body)), (StatusCode::BAD_REQUEST, "invalid_recovery_record"));

    // Custody: the challenge minted while it was a custodian, a new one, and the copy itself.
    let (status, body) = s.custody_read("tablet", &TABLET, &held).await;
    assert_eq!((status, code(&body)), (StatusCode::FORBIDDEN, "custody_read_refused"));
    let (status, body) = s.challenge("tablet").await;
    assert_eq!((status, code(&body)), (StatusCode::FORBIDDEN, "custody_read_refused"));
    let phone = s.challenge("phone").await.1["challenge"].as_str().unwrap().to_owned();
    assert_eq!(s.custody_read("phone", &PHONE, &phone).await.0, StatusCode::OK, "the surviving manager still reads");

    // Handoffs: neither copy is served, and the tablet can't seal a new one at the new head.
    for target in ["tablet", "phone"] {
        let (status, body) = s.call(Method::GET, &format!("manager-handoffs/{target}"), &[], None).await;
        assert_eq!((status, code(&body)), (StatusCode::NOT_FOUND, "manager_handoff_not_found"));
    }
    let resealed = s.handoff(("tablet", &TABLET), "phone");
    let (status, body) = s.call(Method::PUT, "manager-handoffs/phone", &[], Some(resealed)).await;
    assert_eq!((status, code(&body)), (StatusCode::CONFLICT, "manager_handoff_changed"));

    // Manager requests: the one it could approve is stale, a new one doesn't name it, and it
    // can't ask for manager access itself.
    let (status, body) = s.call(Method::POST, &path, &[], Some(Station::approval(&request, ("tablet", &TABLET), &opening))).await;
    assert_eq!((status, code(&body)), (StatusCode::CONFLICT, "manager_request_changed"));
    let fresh = b64u(&[2; 32]);
    let next = s.request(&fresh, ("laptop", &LAPTOP), &["phone"], &opening);
    let next_path = format!("manager-requests/{fresh}");
    assert_eq!(s.call(Method::PUT, &next_path, &[], Some(next.clone())).await.0, StatusCode::OK);
    let (status, body) =
        s.call(Method::POST, &next_path, &[], Some(Station::approval(&next, ("tablet", &TABLET), &opening))).await;
    assert_eq!((status, code(&body)), (StatusCode::BAD_REQUEST, "invalid_manager_request"));
    let (status, body) = s.call(Method::GET, &next_path, &[], None).await;
    assert_eq!((status, &body["decision"]), (StatusCode::OK, &Value::Null));
    let own = b64u(&[3; 32]);
    let (status, body) =
        s.call(Method::PUT, &format!("manager-requests/{own}"), &[], Some(s.request(&own, ("tablet", &TABLET), &["phone"], &opening))).await;
    assert_eq!((status, code(&body)), (StatusCode::CONFLICT, "manager_request_changed"));
    let (status, body) =
        s.call(Method::POST, &next_path, &[], Some(Station::approval(&next, ("phone", &PHONE), &opening))).await;
    assert_eq!((status, body["decision"]["body"]["signer"].as_str()), (StatusCode::OK, Some("phone")));

    drop(s.app);
    s.db.cleanup().await;
}
