use super::*;
use crate::remote_api::{push_ingress::tests::Fixture, recovery::RecoveryStore};
use atem_client::membership::Head;
use ring::{rand::SystemRandom, signature};
pub(crate) const OWNER: &str = "ab01234567890123456789012345";
pub(crate) const PRINCIPAL: &str = "principal-12345678-1234-4567-89ab-123456789abc";
pub(crate) const ID: &str = "i-01234567890123456789012345";

// Transport fixtures use the same complete built-in Station policy a replica reads in production.
pub(crate) async fn attach_test_room_owner(store: &RecoveryStore, station: &str) {
    let pool = store.pool().unwrap();
    let portal = FeedBinding {
        issuer: "https://auth.example".into(),
        portal_origin: "https://portal.example".into(),
        station_origin: station.into(),
        report_client_id: "s-01234567890123456789012345".into(),
    };
    store.set_verifier_portal(&portal).unwrap();
    sqlx::query("INSERT INTO account_identities (issuer,subject,principal) VALUES ($1,$2,'alice') ON CONFLICT DO NOTHING")
        .bind(&portal.issuer).bind(OWNER).execute(&pool).await.unwrap();
    let policies = PolicyStore(pool);
    let before = policies.load(&portal).await.unwrap();
    let now = chrono::Utc::now().timestamp_millis();
    if before.recent_d27_read(now) {
        return;
    }
    let body = json!({"changes":[],"cursor":0,"checkpoint":{"at":"2026-11-24T10:00:00.000Z",
        "integrations":[],"bindings":[],"pendingReleases":[],"accounts":{"complete":true,"disabled":[]}}});
    let source = crate::integration_checkpoint::PortalCheckpoint::parse(
        body.to_string().as_bytes(),
        &portal,
    )
    .unwrap();
    let page = serde_json::from_value(json!({"changes":[],"cursor":0,"integrations":[]})).unwrap();
    let live = before.apply(0, page, now / 1000).unwrap();
    policies.commit(&before, &live).await.unwrap();
    let mut checkpoint = live.apply_checkpoint(source, now / 1000).unwrap();
    checkpoint.record_completed_read(now, now);
    policies.commit(&live, &checkpoint).await.unwrap();
}

pub(crate) async fn fixture() -> (
    crate::test_database::TestDatabase,
    Arc<StationIntegrations>,
    Fixture,
) {
    fixture_with_issuer("https://auth.example").await
}

pub(crate) async fn fixture_with_issuer(
    issuer: &str,
) -> (
    crate::test_database::TestDatabase,
    Arc<StationIntegrations>,
    Fixture,
) {
    fixture_with_ceiling_cluster(issuer, None).await
}

pub(crate) async fn fixture_with_ceiling_cluster(
    issuer: &str,
    external: Option<&sqlx::PgPool>,
) -> (crate::test_database::TestDatabase, Arc<StationIntegrations>, Fixture) {
    fixture_at_station(issuer, external, "https://custom.example").await
}

pub(crate) async fn fixture_at_station(
    issuer: &str,
    external: Option<&sqlx::PgPool>,
    station: &str,
) -> (crate::test_database::TestDatabase, Arc<StationIntegrations>, Fixture) {
    fixture_with_history(issuer, external, station, chrono::Utc::now().timestamp_millis() as u64).await
}

async fn fixture_with_history(
    issuer: &str,
    external: Option<&sqlx::PgPool>,
    station: &str,
    created: u64,
) -> (crate::test_database::TestDatabase, Arc<StationIntegrations>, Fixture) {
    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 8).await;
    let mut app = crate::tests::test_state();
    app.recovery = RecoveryStore::postgres(db.pool.clone());
    use crate::service_signing_ceilings::SigningCeilings;
    let ceilings = if let Some(external) = external {
        SigningCeilings::connect(&db.pool, (*external.connect_options()).clone()).await.unwrap()
    } else {
        SigningCeilings::fixture(db.reconnect(2).await).await
    };
    assert!(app.recovery.signing_ceilings.set(ceilings).is_ok());
    app.accounts = Arc::new(crate::account_store::PgAccountStore::new(db.pool.clone()));
    sqlx::query("INSERT INTO account_identities (issuer,subject,principal) VALUES ($1,$2,$3)")
        .bind(issuer)
        .bind(OWNER)
        .bind(PRINCIPAL)
        .execute(&db.pool)
        .await
        .unwrap();
    let f = Fixture::new(created);
    for entry in f.log.entries() {
        assert_eq!(
            app.recovery
                .append_test_entry(
                    &f.log.genesis_hash().to_hex(),
                    PRINCIPAL,
                    entry.clone(),
                    Head {
                        seq: entry.seq - 1,
                        hash: entry.prev_hash
                    }
                )
                .await,
            StatusCode::OK
        );
    }
    let report = signature::EcdsaKeyPair::generate_pkcs8(
        &signature::ECDSA_P256_SHA256_FIXED_SIGNING,
        &SystemRandom::new(),
    )
    .unwrap();
    let runtime = StationIntegrations::new(
        app,
        FeedBinding {
            issuer: issuer.into(),
            portal_origin: "https://portal.example".into(),
            station_origin: station.into(),
            report_client_id: "s-01234567890123456789012345".into(),
        },
        ServiceKeyVault::new(&[42; 32], "operator-test").unwrap(),
        StationReportKey::from_pkcs8(report.as_ref()).unwrap(),
    )
    .unwrap();
    let previous = runtime.policies.load(&runtime.binding).await.unwrap();
    let page=serde_json::from_value(json!({"changes":[],"cursor":0,"integrations":[{"id":ID,"ownerAccount":OWNER,"state":"awaiting_approval","scopes":["agent.view","agent.prompt","agent.approve"],"r9Svc":null,"expiresAt":(chrono::Utc::now()+chrono::Duration::days(1)).to_rfc3339(),"quotaPerSecond":10}]})).unwrap();
    runtime
        .policies
        .commit(
            &previous,
            &previous
                .apply(0, page, chrono::Utc::now().timestamp())
                .unwrap(),
        )
        .await
        .unwrap();
    (db, runtime, f)
}
pub(crate) fn request(f: &Fixture) -> ProvisionRequest {
    ProvisionRequest {
        genesis_hash: f.log.genesis_hash().to_hex(),
        manager_id: "phone".into(),
        expected_head: f.log.head().to_json(),
        signed_at: chrono::Utc::now().timestamp_millis() as u64,
        hosts: vec!["host-a".into()],
        sessions: None,
        groups: None,
        mark_tasks: false,
        renewal: false,
    }
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_provisioning_binds_owner_root_exact_scope_and_durable_key() {
    let (db, runtime, f) = fixture().await;
    assert!(runtime
        .prepare(ID, "ab99999999999999999999999999", request(&f))
        .await
        .is_err());
    let first = runtime.prepare(ID, OWNER, request(&f)).await.unwrap();
    let retry = runtime.prepare(ID, OWNER, request(&f)).await.unwrap();
    assert_eq!(first["fingerprint"], retry["fingerprint"]);
    let body: Value = serde_json::from_str(first["bodyJSON"].as_str().unwrap()).unwrap();
    assert_eq!(
        body["member"]["scope"],
        json!({"hosts":["host-a"],"ops":["approval","prompt","rule_revoke","view"]})
    );
    assert_eq!(body["member"]["roles"], json!(["service"]));
    assert!(body["member"].get("enc_key").is_none());
    assert_eq!(first["hostedExecutionEnabled"], false);
    let stored: String = sqlx::query_scalar("SELECT context FROM station_integration_provisioning")
        .fetch_one(&db.pool).await.unwrap();
    let context: ServiceKeyContext = serde_json::from_str(&stored).unwrap();
    assert_eq!(context.owner, OWNER, "external owner stays bound to tokens and sealed service keys");
    assert_eq!(runtime.owner_principal(OWNER).await.unwrap(), PRINCIPAL);
    let mut stale = request(&f);
    stale.expected_head["hash"] = json!("f".repeat(64));
    assert!(runtime.prepare(ID, OWNER, stale).await.is_err());
    let mut overbroad = request(&f);
    overbroad.hosts = vec!["unknown-host".into()];
    assert!(runtime.prepare(ID, OWNER, overbroad).await.is_err());

    let peer = "i-11234567890123456789012345";
    let before = runtime.policies.load(&runtime.binding).await.unwrap();
    let mut next = before.clone();
    let mut policy = before.integrations[ID].clone();
    policy.scopes.extend(["agent.launch", "agent.message", "agent.notify"].map(String::from));
    next.integrations.insert(peer.into(), policy);
    next.revision += 1;
    runtime.policies.commit(&before, &next).await.unwrap();
    let prepared = runtime.prepare(peer, OWNER, request(&f)).await;
    if cfg!(feature = "host-work-api") {
        let draft = prepared.unwrap();
        let body: Value = serde_json::from_str(draft["bodyJSON"].as_str().unwrap()).unwrap();
        assert_eq!(body["member"]["scope"]["ops"],
            json!(["approval", "launch", "message", "notify", "prompt", "rule_revoke", "view"]));
    } else {
        let refusal = prepared.unwrap_err();
        assert_eq!(refusal.status(), StatusCode::SERVICE_UNAVAILABLE);
        let bytes = axum::body::to_bytes(refusal.into_body(), 1024).await.unwrap();
        assert_eq!(serde_json::from_slice::<Value>(&bytes).unwrap(),
            json!({"error":{"code":"host_work_not_verified"}}));
        let other_owner = runtime.prepare(peer, "ab99999999999999999999999999", request(&f)).await;
        assert_eq!(other_owner.unwrap_err().status(), StatusCode::CONFLICT);
        let count: i64 = sqlx::query_scalar(
            "SELECT count(*) FROM station_integration_provisioning WHERE integration_id=$1"
        ).bind(peer).fetch_one(&db.pool).await.unwrap();
        assert_eq!(count, 0);
    }
    runtime.policies.deny(&runtime.binding).await.unwrap();
    assert!(runtime.prepare(ID, OWNER, request(&f)).await.is_err());
    drop(runtime);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_provisioning_across_a_portal_refresh() {
    let (db, runtime, f) = fixture().await;
    for held in [false, true] {
        let mut lock = db.pool.begin().await.unwrap();
        sqlx::query("LOCK TABLE station_integration_provisioning IN SHARE MODE")
            .execute(&mut *lock).await.unwrap();
        let pid: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
            .fetch_one(&mut *lock).await.unwrap();
        let worker = runtime.clone();
        let enrollment = request(&f);
        let draft = tokio::spawn(async move { worker.prepare(ID, OWNER, enrollment).await });
        // The initial policy has been read when the pending-key insert reaches the lock.
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let waiting: bool = sqlx::query_scalar(
                    "SELECT EXISTS(SELECT FROM pg_stat_activity WHERE $1=ANY(pg_blocking_pids(pid)))",
                ).bind(pid).fetch_one(&db.pool).await.unwrap();
                if waiting { break; }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }).await.unwrap();
        let before = runtime.policies.load(&runtime.binding).await.unwrap();
        let mut row = serde_json::to_value(&before.integrations[ID]).unwrap();
        row["id"] = json!(ID);
        if held { row["held"] = json!(true); }
        let page = serde_json::from_value(json!({"changes":[], "cursor":0, "integrations":[row]})).unwrap();
        let after = before.apply(0, page, chrono::Utc::now().timestamp()).unwrap();
        runtime.policies.commit(&before, &after).await.unwrap();
        lock.commit().await.unwrap();
        let result = draft.await.unwrap();
        if held {
            assert_eq!(result.unwrap_err().status(), StatusCode::CONFLICT);
        } else {
            let fingerprint = result.unwrap()["fingerprint"].clone();
            assert_eq!(runtime.prepare(ID, OWNER, request(&f)).await.unwrap()["fingerprint"], fingerprint);
        }
    }
    drop(runtime);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_mark_tasks_need_opt_in_and_cannot_elevate_view_only_consent() {
    let (db, runtime, f) = fixture().await;
    let ordinary = runtime.prepare(ID, OWNER, request(&f)).await.unwrap();
    let ordinary: Value = serde_json::from_str(ordinary["bodyJSON"].as_str().unwrap()).unwrap();
    assert!(!ordinary["member"]["scope"]["ops"].as_array().unwrap().contains(&json!("notify")));
    let mut opted_in = request(&f);
    opted_in.mark_tasks = true;
    if !cfg!(feature = "host-work-api") {
        assert_eq!(runtime.prepare(ID, OWNER, opted_in).await.unwrap_err().status(), StatusCode::SERVICE_UNAVAILABLE);
        drop(runtime); db.cleanup().await;
        return;
    }
    let draft = runtime.prepare(ID, OWNER, opted_in).await.unwrap();
    let draft: Value = serde_json::from_str(draft["bodyJSON"].as_str().unwrap()).unwrap();
    assert_eq!(draft["member"]["scope"]["ops"], json!(["approval", "message", "notify", "prompt", "rule_revoke", "view"]));
    let previous = runtime.policies.load(&runtime.binding).await.unwrap();
    let mut narrowed = previous.clone();
    narrowed.revision += 1;
    narrowed.integrations.get_mut(ID).unwrap().scopes = vec!["agent.view".into()];
    runtime.policies.commit(&previous, &narrowed).await.unwrap();
    let mut opted_in = request(&f); opted_in.mark_tasks = true;
    assert!(runtime.prepare(ID, OWNER, opted_in).await.is_err());
    drop(runtime); db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_provisioning_never_aliases_another_issuer_or_creates_an_owner() {
    let (db, runtime, f) = fixture().await;
    sqlx::query("UPDATE account_identities SET issuer='https://another-issuer.example'")
        .execute(&db.pool).await.unwrap();
    assert_eq!(runtime.prepare(ID, OWNER, request(&f)).await.unwrap_err().status(), StatusCode::SERVICE_UNAVAILABLE);
    assert!(runtime.owner_principal(PRINCIPAL).await.is_err(), "a principal is not an external subject alias");
    let identities: i64 = sqlx::query_scalar("SELECT count(*) FROM account_identities")
        .fetch_one(&db.pool).await.unwrap();
    let keys: i64 = sqlx::query_scalar("SELECT count(*) FROM station_service_keys")
        .fetch_one(&db.pool).await.unwrap();
    assert_eq!(identities, 1, "a policy feed cannot enroll an account identity");
    assert_eq!(keys, 0);
    sqlx::query("UPDATE account_identities SET issuer=$1, principal='unrelated-principal'")
        .bind(&runtime.binding.issuer).execute(&db.pool).await.unwrap();
    assert!(runtime.prepare(ID, OWNER, request(&f)).await.is_err(), "the mapped principal must own the recovery root");
    drop(runtime);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_renewal_preserves_the_expired_grant_and_requires_its_original_key() {
    const DAY: u64 = 86_400_000;
    let now = chrono::Utc::now().timestamp_millis() as u64;
    let (db, runtime, f) = fixture_with_history("https://auth.example", None, "https://custom.example", now - 2 * DAY).await;
    let mut enrollment = request(&f);
    enrollment.sessions = Some(vec!["ses-aaaaaaaaaaaa".into()]);
    let draft = runtime.prepare(ID, OWNER, enrollment).await.unwrap();
    let fingerprint = draft["fingerprint"].as_str().unwrap();
    // Load a genuine signed historical entry with an already-lapsed service.
    let mut original: Value = serde_json::from_str(draft["bodyJSON"].as_str().unwrap()).unwrap();
    original["signed_at"] = json!(f.created + 1);
    original["member"]["expires_at"] = json!(now - DAY);
    append_body(&runtime, &f, original.clone()).await;
    let log = runtime.recovery_log(&f.log.genesis_hash().to_hex(), OWNER).await.unwrap();
    let request_renewal = || ProvisionRequest {
        renewal: true, hosts: Vec::new(), expected_head: log.head().to_json(), ..request(&f)
    };
    assert!(runtime.prepare(ID, OWNER, request_renewal()).await.is_err());
    let previous = runtime.policies.load(&runtime.binding).await.unwrap();
    let mut active = previous.clone();
    active.revision += 1;
    let policy = active.integrations.get_mut(ID).unwrap();
    policy.state = "ready".into();
    policy.r9_svc = Some(fingerprint.into());
    runtime.policies.commit(&previous, &active).await.unwrap();
    let renewed = runtime.prepare(ID, OWNER, request_renewal()).await.unwrap();
    let body: Value = serde_json::from_str(renewed["bodyJSON"].as_str().unwrap()).unwrap();
    assert_eq!(body["action"], "set_roles");
    assert_eq!(body["device_id"], original["member"]["device_id"]);
    assert_eq!(body["scope"], original["member"]["scope"]);
    assert_eq!(body["roles"], original["member"]["roles"]);
    assert_eq!(body["expires_at"], json!(active.integrations[ID].expires_at().unwrap() * 1000));
    assert_eq!(renewed["fingerprint"], fingerprint);
    assert!(body.get("auth_key").is_none());
    let changed = ProvisionRequest { hosts: vec!["host-a".into()], ..request_renewal() };
    assert!(runtime.prepare(ID, OWNER, changed).await.is_err());
    let mut held = active.clone();
    held.revision += 1;
    held.integrations.get_mut(ID).unwrap().held = Some(true);
    runtime.policies.commit(&active, &held).await.unwrap();
    assert!(runtime.prepare(ID, OWNER, request_renewal()).await.is_err());

    append_body(&runtime, &f, body).await;
    let renewed_log = runtime.recovery_log(&f.log.genesis_hash().to_hex(), OWNER).await.unwrap();
    let mut later = active.clone();
    later.revision = held.revision + 1;
    later.integrations.get_mut(ID).unwrap().expires_at = (chrono::Utc::now() + chrono::Duration::days(2)).to_rfc3339();
    runtime.policies.commit(&held, &later).await.unwrap();
    let again = || ProvisionRequest { expected_head: renewed_log.head().to_json(), ..request_renewal() };
    let early = runtime.prepare(ID, OWNER, again()).await.unwrap_err();
    let bytes = axum::body::to_bytes(early.into_body(), 2048).await.unwrap();
    assert_eq!(serde_json::from_slice::<Value>(&bytes).unwrap()["error"]["code"], "service_renewal_too_soon");
    sqlx::query("DELETE FROM station_service_keys").execute(&db.pool).await.unwrap();
    assert!(runtime.prepare(ID, OWNER, again()).await.is_err());
    let key_count: i64 = sqlx::query_scalar("SELECT count(*) FROM station_service_keys").fetch_one(&db.pool).await.unwrap();
    assert_eq!(key_count, 0);
    drop(runtime);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_provisioning_missing_or_unreadable_key_never_rotates_an_identity() {
    let (db, runtime, f) = fixture().await;
    runtime.prepare(ID, OWNER, request(&f)).await.unwrap();
    sqlx::query("UPDATE station_service_keys SET sealed='corrupt'")
        .execute(&db.pool)
        .await
        .unwrap();
    assert!(runtime.prepare(ID, OWNER, request(&f)).await.is_err());
    let stored: String = sqlx::query_scalar("SELECT sealed FROM station_service_keys")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(stored, "corrupt");
    sqlx::query("DELETE FROM station_service_keys")
        .execute(&db.pool)
        .await
        .unwrap();
    assert!(runtime.prepare(ID, OWNER, request(&f)).await.is_err());
    let count: i64 = sqlx::query_scalar("SELECT count(*) FROM station_service_keys")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(
        count, 0,
        "an established missing key must not be regenerated"
    );
    drop(runtime);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_feed_pacing_is_shared_by_replicas() {
    let (db, runtime, _) = fixture().await;
    let replica = PolicyStore(db.reconnect(2).await);
    let (a, b) = tokio::join!(
        runtime.policies.claim_poll(&runtime.binding),
        replica.claim_poll(&runtime.binding)
    );
    assert_ne!(a.unwrap(), b.unwrap());
    assert!(!runtime.policies.claim_poll(&runtime.binding).await.unwrap());
    replica.0.close().await;
    drop(runtime);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_background_poll_nudge_restart_and_closed_readiness() {
    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 6).await;
    let mut portal = crate::integration_portal::tests::Fixture::new().await;
    *portal.shared.feed.lock().await = Some(json!({"changes":[],"cursor":0,"integrations":[{
        "id":ID,"ownerAccount":OWNER,"state":"provisioning","scopes":["agent.view"],"r9Svc":"a".repeat(64),
        "expiresAt":(chrono::Utc::now()+chrono::Duration::days(1)).to_rfc3339(),"quotaPerSecond":10}]}));
    let mut app = crate::tests::test_state();
    app.recovery = RecoveryStore::postgres(db.pool.clone());
    let runtime = StationIntegrations::new(
        app,
        portal.binding.clone(),
        ServiceKeyVault::new(&[42; 32], "operator-test").unwrap(),
        portal.key.take().unwrap(),
    )
    .unwrap();
    let worker = tokio::spawn(runtime.clone().run());
    tokio::time::timeout(Duration::from_secs(4), async {
        while portal.shared.reports.lock().await.is_empty() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        portal.shared.reports.lock().await[0]["state"],
        "waiting_for_host"
    );
    #[cfg(not(feature = "hosted-agent-api"))]
    assert_eq!(
        portal.shared.reports.lock().await[0]["reason"],
        "Hosted execution awaits end-to-end verification"
    );
    #[cfg(feature = "hosted-agent-api")]
    assert!(portal.shared.reports.lock().await[0].get("reason").is_none());
    let saved = runtime.policies.load(&runtime.binding).await.unwrap();
    assert!(!saved.denied);
    // An unsigned nudge asks for a fresh authenticated snapshot, not a cursor jump.
    let response = nudge(
        State(IntegrationState(Some(runtime.clone()))),
        axum::body::Bytes::from_static(br#"{"cursor":999999}"#),
    )
    .await;
    assert_eq!(response.status(), StatusCode::ACCEPTED);
    tokio::time::timeout(Duration::from_secs(4), async {
        while portal.shared.cursors.lock().await.len() < 2 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert!(portal.shared.cursors.lock().await.iter().all(|&v| v == 0));
    tokio::time::timeout(Duration::from_secs(4), async {
        while runtime
            .policies
            .load(&runtime.binding)
            .await
            .unwrap()
            .revision
            <= saved.revision
        {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let before_restart = runtime
        .policies
        .load(&runtime.binding)
        .await
        .unwrap()
        .revision;
    worker.abort();
    let _ = worker.await;
    let worker = tokio::spawn(runtime.clone().run());
    tokio::time::timeout(Duration::from_secs(4), async {
        while runtime
            .policies
            .load(&runtime.binding)
            .await
            .unwrap()
            .revision
            <= before_restart
        {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        runtime
            .policies
            .load(&runtime.binding)
            .await
            .unwrap()
            .cursor,
        0
    );
    assert!(!portal
        .shared
        .reports
        .lock()
        .await
        .iter()
        .any(|v| v["state"] == "ready"));
    worker.abort();
    let _ = worker.await;
    drop(runtime);
    drop(portal);
    db.cleanup().await;
}

/// One Station replica on the shared Postgres and Redis, as `main` starts it.
struct Replica {
    runtime: Arc<StationIntegrations>,
    pool: sqlx::PgPool,
    cluster: crate::cluster::redis::RedisCluster,
    url: String,
    server: tokio::task::JoinHandle<()>,
}

impl Replica {
    async fn start(db: &crate::test_database::TestDatabase, portal: &crate::integration_portal::tests::Fixture,
        shared: &AppState) -> Self {
        use crate::cluster::redis::{connect_cluster, test_support::test_url};
        let pool = db.reconnect(5).await;
        let store = RecoveryStore::postgres(pool.clone());
        store.configure_delegated(&portal.binding.station_origin, 1).await.unwrap();
        let cluster = connect_cluster(&test_url(), shared.identity.clone(), Duration::from_secs(10)).await.unwrap();
        let app = AppState { recovery: store, relay: cluster.relay.clone(), ..shared.clone() };
        let runtime = StationIntegrations::new(app.clone(), portal.binding.clone(),
            ServiceKeyVault::new(&[42; 32], "operator-test").unwrap(), portal.replica_key()).unwrap();
        let (url, server) = crate::relay::tests::spawn_relay(app).await;
        Self { runtime, pool, cluster, url, server }
    }
}

/// A rolling update up to the start of the new replica: the host's replica has stopped and the
/// host has proved its route on the other one.
struct RollingUpdate {
    db: crate::test_database::TestDatabase,
    f: Fixture,
    portal: crate::integration_portal::tests::Fixture,
    other: Replica,
    new: Replica,
    host: crate::relay::tests::TestSocket,
    _mac: crate::relay::tests::TestSocket,
}

impl RollingUpdate {
    /// `end`: the cursor of the newest change at Portal.
    async fn at(end: u64) -> Self {
        use crate::relay::tests::{connect_atem, verified_astation, TestKey};
        use crate::remote_api::host_route_tests::prove;
        crate::cluster::redis::test_support::flush().await;
        let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 5).await;
        let f = Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
        let mut portal = crate::integration_portal::tests::Fixture::new().await;
        portal.binding.station_origin = "https://station-dev.agora.build".into();
        {
            let mut pages = portal.shared.pages.lock().await;
            for from in (0..end).step_by(500).chain([end]) {
                let to = end.min(from + 500);
                let changes: Vec<_> = (from + 1..=to).map(|id| json!({"id":id,"kind":"noop"})).collect();
                pages.insert(from, json!({"changes":changes,"cursor":to}));
            }
            pages.get_mut(&0).unwrap()["integrations"] = json!([]);
        }
        *portal.shared.checkpoint.lock().await = Some(json!({"changes":[],"cursor":end,"checkpoint":{
            "at":"2026-11-24T10:00:00.000Z","integrations":[],"pendingReleases":[],
            "accounts":{"complete":true,"disabled":[]},
            "bindings":[{"account":OWNER,"accountId":f.log.account_id(),"genesisHash":f.log.genesis_hash().to_hex(),
                "bindingId":"bind-1","version":1,"bindingState":"bound"}]}}));

        let shared = crate::tests::test_state();
        let old = Replica::start(&db, &portal, &shared).await;
        let other = Replica::start(&db, &portal, &shared).await;
        f.publish(&old.runtime.app.recovery).await;
        // The replicas have read the whole feed and this minute's checkpoint.
        while old.runtime.portal.poll(&old.runtime.policies, false).await.unwrap() {}
        old.runtime.policies.claim_poll(&portal.binding).await.unwrap();
        old.runtime.collect_portal_checkpoint_if_due().await;
        assert_eq!(old.runtime.portal.poll(&old.runtime.policies, false).await, Ok(false));

        let _mac = verified_astation(&other.url, "phone", &TestKey::generate(), "registered").await;
        let mut host = connect_atem(&old.url, "phone", "host-a").await;
        prove(&mut host, &f.keys, &f.host_key, &f.log, "host-a").await;
        old.cluster.relay.drain(Duration::from_secs(5)).await;
        old.server.abort();
        let mut host = connect_atem(&other.url, "phone", "host-a").await;
        prove(&mut host, &f.keys, &f.host_key, &f.log, "host-a").await;
        let new = Replica::start(&db, &portal, &shared).await;
        Self { db, f, portal, other, new, host, _mac }
    }

    async fn revision(&self) -> u64 {
        self.other.runtime.policies.load(&self.portal.binding).await.unwrap().revision
    }

    async fn end(self, worker: tokio::task::JoinHandle<()>) {
        worker.abort();
        let _ = worker.await;
        for replica in [self.other, self.new] {
            replica.server.abort();
            replica.pool.close().await;
        }
        self.db.cleanup().await;
    }
}

// A feed of one page, one that takes three pages to read from zero, and one whose last page is full.
const FEEDS: [u64; 3] = [47, 1200, 1000];

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires isolated Postgres and Redis"]
async fn postgres_delegated_a_replica_that_starts_leaves_the_others_hosts_connected() {
    use futures_util::StreamExt;
    use tokio_tungstenite::tungstenite::Message;
    let _redis = crate::cluster::redis::test_support::REDIS_LOCK.lock().await;
    for end in FEEDS {
        let mut update = RollingUpdate::at(end).await;
        let (before, asked) = (update.revision().await, update.portal.shared.cursors.lock().await.len());
        let worker = tokio::spawn(update.new.runtime.clone().run());
        // The host works on while the new replica reads the feed from zero, and a second after.
        let mut left = 20;
        while left > 0 {
            crate::relay::tests::send_json(&mut update.host,
                json!({"type":"statusUpdate","data":{"status":"idle","data":{}}})).await;
            match tokio::time::timeout(Duration::from_millis(50), update.host.next()).await {
                Err(_) | Ok(Some(Ok(Message::Text(_) | Message::Ping(_)))) => {}
                Ok(closed) => panic!("the start of a replica closed a host's link (feed of {end}): {closed:?}"),
            }
            left -= i32::from(update.revision().await > before);
        }
        let asked = update.portal.shared.cursors.lock().await[asked..].to_vec();
        assert!(asked.starts_with(&(0..end).step_by(500).collect::<Vec<_>>()), "{asked:?}");
        update.end(worker).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires isolated Postgres and Redis"]
async fn postgres_delegated_a_replica_that_starts_admits_a_host_at_its_first_proof() {
    use crate::relay::tests::{connect_atem, next_client_json};
    let _redis = crate::cluster::redis::test_support::REDIS_LOCK.lock().await;
    for end in FEEDS {
        let update = RollingUpdate::at(end).await;
        let before = update.revision().await;
        let worker = tokio::spawn(update.new.runtime.clone().run());
        while update.revision().await == before {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let mut host = connect_atem(&update.new.url, "phone", "host-a").await;
        crate::remote_api::host_route_tests::prove(
            &mut host, &update.f.keys, &update.f.host_key, &update.f.log, "host-a").await;
        assert_eq!(next_client_json(&mut host).await["op"], "heads");
        update.end(worker).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires isolated Postgres and Redis"]
async fn postgres_delegated_a_replica_that_starts_reads_from_zero_again_after_a_conflict() {
    let _redis = crate::cluster::redis::test_support::REDIS_LOCK.lock().await;
    let update = RollingUpdate::at(1200).await;
    let cursors = &update.portal.shared.cursors;
    let asked = cursors.lock().await.len();
    let worker = tokio::spawn(update.new.runtime.clone().run());
    while cursors.lock().await.len() == asked {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let other = &update.other.runtime;
    assert_eq!(other.portal.poll(&other.policies, false).await, Ok(false));
    let before = update.revision().await;
    tokio::time::timeout(Duration::from_secs(20), async {
        while update.revision().await == before {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }).await.unwrap();
    assert_eq!(cursors.lock().await[asked..], [0, 1200, 500, 1000, 0, 500, 1000]);
    update.end(worker).await;
}

pub(super) async fn signed_action(runtime: &StationIntegrations, f: &Fixture, action: atem_client::membership::Action) {
    let log = runtime.recovery_log(&f.log.genesis_hash().to_hex(), OWNER).await.unwrap();
    let body = log.draft("phone", chrono::Utc::now().timestamp_millis() as u64, &action);
    append_body(runtime, f, body).await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_recovery_review_worker_retains_same_cursor_binding_changes_and_shares_poll_budget() {
    use crate::remote_api::recovery::delegated_recovery::{inspect, Binding};

    let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 6).await;
    let mut portal = crate::integration_portal::tests::Fixture::new().await;
    let origin = "https://station-dev.agora.build";
    portal.binding.station_origin = origin.into();
    let mut app = crate::tests::test_state();
    app.recovery = RecoveryStore::postgres(db.pool.clone());
    assert!(!app.recovery.collects_portal_checkpoint(origin));
    Binding::new(origin, 2).unwrap().initialize(&db.pool, true).await.unwrap();
    app.recovery.configure_recovery_review(origin, 2).await.unwrap();
    assert!(!app.recovery.collects_portal_checkpoint("https://station.agora.build"));
    let runtime = StationIntegrations::new(app, portal.binding.clone(),
        ServiceKeyVault::new(&[42; 32], "operator-test").unwrap(), portal.key.take().unwrap()).unwrap();
    let mut snapshot = json!({"changes":[], "cursor":0, "checkpoint":{
        "at":"2026-11-23T00:00:00.000Z", "integrations":[], "accounts":{"complete":true,"disabled":[]},
        "bindings":[{"account":OWNER,"accountId":"acct","genesisHash":"a".repeat(64),
            "bindingId":"bind-1","version":1,"bindingState":"bound"}]}});
    let replica = PolicyStore(db.reconnect(2).await);
    for version in [1, 2] {
        snapshot["checkpoint"]["bindings"][0]["version"] = json!(version);
        *portal.shared.checkpoint.lock().await = Some(snapshot.clone());
        if version == 2 {
            // Advance only the shared pacing deadlines, retaining every policy row.
            sqlx::query("UPDATE station_integration_feed_poll SET not_before=clock_timestamp(),checkpoint_not_before=clock_timestamp()")
                .execute(&db.pool).await.unwrap();
        }
        let worker = tokio::spawn(runtime.clone().run());
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let state = replica.load(&runtime.binding).await.unwrap();
                if let Some(source) = state.portal_snapshot {
                    if source.bindings.unwrap()[0].version == version {
                        assert_eq!(state.cursor, 0);
                        assert_eq!(state.portal_snapshot_revision, Some(state.revision));
                        break;
                    }
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }).await.unwrap();
        let stamp: (i64, String) = sqlx::query_as("SELECT recovery_generation,recovery_revision::text FROM station_integration_policy WHERE binding=$1")
            .bind(runtime.binding.storage_key().unwrap()).fetch_one(&db.pool).await.unwrap();
        assert_eq!(stamp, (2, replica.load(&runtime.binding).await.unwrap().revision.to_string()));
        assert!(!replica.claim_checkpoint_poll(&runtime.binding).await.unwrap());
        worker.abort();
        let _ = worker.await;
    }
    assert!(!runtime.app.recovery.delegated_enabled());
    assert!(!inspect(&db.pool, origin).await.unwrap().unwrap().ready);
    replica.0.close().await;
    db.cleanup().await;
}

pub(super) async fn append_body(runtime: &StationIntegrations, f: &Fixture, body: Value) {
    use atem_client::{membership::Entry, signed::SignedObject};
    let log = runtime.recovery_log(&f.log.genesis_hash().to_hex(), OWNER).await.unwrap();
    let entry = Entry::parse_bytes(SignedObject::sign(&f.keys, &KeyId::new("manager"), body).unwrap()
        .to_json().to_string().as_bytes()).unwrap();
    assert_eq!(runtime.app.recovery.append_test_entry(&f.log.genesis_hash().to_hex(), PRINCIPAL,
        entry, log.head()).await, StatusCode::OK);
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_revocation_requires_signed_removal_and_durable_key_deletion_before_report() {
    let mut portal = crate::integration_portal::tests::Fixture::new().await;
    let (db, mut runtime, f) = fixture_with_issuer(&portal.binding.issuer).await;
    let original = runtime.policies.load(&runtime.binding).await.unwrap();
    {
        let r = Arc::get_mut(&mut runtime).unwrap();
        r.binding = portal.binding.clone();
        r.portal = PortalReportClient::new(r.binding.clone(), portal.key.take().unwrap()).unwrap();
    }
    let previous = runtime.policies.load(&runtime.binding).await.unwrap();
    let mut next = previous.clone();
    next.integrations = original.integrations;
    next.revision += 1; next.denied = false; next.received_at = chrono::Utc::now().timestamp();
    runtime.policies.commit(&previous, &next).await.unwrap();
    let draft = runtime.prepare(ID, OWNER, request(&f)).await.unwrap();
    let previous = runtime.policies.load(&runtime.binding).await.unwrap();
    let mut next = previous.clone();
    next.revision += 1;
    let policy = next.integrations.get_mut(ID).unwrap();
    policy.state = "revoking".into();
    policy.r9_svc = Some(draft["fingerprint"].as_str().unwrap().into());
    policy.expires_at = (chrono::Utc::now() - chrono::Duration::days(1)).to_rfc3339();
    runtime.policies.commit(&previous, &next).await.unwrap();
    assert!(runtime.revoked_context(ID).await.is_err(), "a never-added member is not a signed removal");
    runtime.report_revocations().await;
    assert!(portal.shared.reports.lock().await.is_empty());

    append_body(&runtime, &f, serde_json::from_str(draft["bodyJSON"].as_str().unwrap()).unwrap()).await;
    assert!(runtime.revoked_context(ID).await.is_err(), "revoking policy alone cannot remove membership");
    signed_action(&runtime, &f, atem_client::membership::Action::Remove { device_id: format!("svc-{ID}") }).await;
    let context = runtime.revoked_context(ID).await.unwrap();

    sqlx::query("UPDATE account_identities SET issuer='https://unrelated-issuer.example'").execute(&db.pool).await.unwrap();
    assert!(runtime.revoked_context(ID).await.is_err(), "revocation cannot alias a different issuer's owner");
    runtime.report_revocations().await;
    assert!(portal.shared.reports.lock().await.is_empty());
    sqlx::query("UPDATE account_identities SET issuer=$1").bind(&runtime.binding.issuer).execute(&db.pool).await.unwrap();

    // A wrong fingerprint or a denied feed cannot authorize cleanup, even
    // though a valid signature removed some service from the account.
    let previous = runtime.policies.load(&runtime.binding).await.unwrap();
    let mut wrong = previous.clone(); wrong.revision += 1;
    wrong.integrations.get_mut(ID).unwrap().r9_svc = Some("f".repeat(64));
    runtime.policies.commit(&previous, &wrong).await.unwrap();
    runtime.report_revocations().await;
    assert!(portal.shared.reports.lock().await.is_empty());
    let mut restored = wrong.clone(); restored.revision += 1;
    restored.integrations = previous.integrations;
    runtime.policies.commit(&wrong, &restored).await.unwrap();
    runtime.policies.deny(&runtime.binding).await.unwrap();
    assert!(runtime.revoked_context(ID).await.is_err());
    let denied = runtime.policies.load(&runtime.binding).await.unwrap();
    let mut renewed = denied.clone(); renewed.revision += 1; renewed.denied = false;
    runtime.policies.commit(&denied, &renewed).await.unwrap();

    sqlx::query("CREATE FUNCTION fail_service_key_delete() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'test delete failure'; END $$")
        .execute(&db.pool).await.unwrap();
    sqlx::query("CREATE TRIGGER fail_service_key_delete BEFORE DELETE ON station_service_keys FOR EACH ROW EXECUTE FUNCTION fail_service_key_delete()")
        .execute(&db.pool).await.unwrap();
    runtime.report_revocations().await;
    assert!(portal.shared.reports.lock().await.is_empty(), "never report completion after failed durable cleanup");
    let keys: i64 = sqlx::query_scalar("SELECT count(*) FROM station_service_keys").fetch_one(&db.pool).await.unwrap();
    assert_eq!(keys, 1);
    sqlx::query("DROP TRIGGER fail_service_key_delete ON station_service_keys").execute(&db.pool).await.unwrap();
    portal.set_status(503);
    runtime.report_revocations().await;
    assert_eq!(*portal.shared.reports.lock().await, vec![json!({"integrationId":ID,"state":"revoked"})]);
    let keys: i64 = sqlx::query_scalar("SELECT count(*) FROM station_service_keys").fetch_one(&db.pool).await.unwrap();
    assert_eq!(keys, 0);
    assert!(service_keys::load_approved(&db.pool, &runtime.vault, &context, draft["fingerprint"].as_str().unwrap()).await.is_err());
    assert!(runtime.prepare(ID, OWNER, request(&f)).await.is_err(), "a retry must not regenerate a revoked key");
    portal.set_status(200);
    runtime.report_revocations().await;
    assert_eq!(portal.shared.reports.lock().await.len(), 2, "a failed report retries with the key already deleted");
    runtime.report_revocations().await;
    assert_eq!(portal.shared.reports.lock().await.len(), 3, "repeated cleanup reports are idempotent");
    drop(runtime); drop(portal); db.cleanup().await;
}

#[cfg(unix)]
#[test]
fn operator_keys_refuse_world_readable_symlink_empty_and_oversized_files() {
    use std::os::unix::fs::{symlink, PermissionsExt};
    let folder = std::env::temp_dir().join(format!("station-key-test-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&folder).unwrap();
    let file = folder.join("wrapping");
    std::fs::write(&file, [9; 32]).unwrap();
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(
        protected_file(file.to_str().unwrap(), 32).unwrap().len(),
        32
    );
    let link = folder.join("link");
    symlink(&file, &link).unwrap();
    assert!(protected_file(link.to_str().unwrap(), 32).is_err());
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(protected_file(file.to_str().unwrap(), 32).is_err());
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
    std::fs::write(&file, [9; 33]).unwrap();
    assert!(protected_file(file.to_str().unwrap(), 32).is_err());
    std::fs::write(&file, []).unwrap();
    assert!(protected_file(file.to_str().unwrap(), 32).is_err());
    std::fs::remove_dir_all(folder).unwrap();
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_delegated_recovery_requires_a_portal_observation_in_this_closed_generation() {
    use crate::integration_checkpoint::PortalCheckpoint;
    use crate::remote_api::recovery::delegated::Command;
    use crate::remote_api::recovery::delegated_recovery::{plan, Binding};
    let (db, runtime, fixture) = fixture().await;
    let genesis = fixture.log.genesis_hash().to_hex();
    let origin = &runtime.binding.station_origin;
    runtime.app.recovery.configure_delegated(origin, 1).await.unwrap();
    let draft = runtime.prepare(ID, OWNER, request(&fixture)).await.unwrap();
    append_body(&runtime, &fixture, serde_json::from_str(draft["bodyJSON"].as_str().unwrap()).unwrap()).await;
    assert_eq!(runtime.app.recovery.delegated_operation(&genesis, PRINCIPAL, Command::Ensure).await.0, StatusCode::OK);
    signed_action(&runtime, &fixture, atem_client::membership::Action::Remove { device_id: format!("svc-{ID}") }).await;
    let source = json!({"changes":[],"cursor":0,"checkpoint":{"at":"2026-11-23T10:00:00.000Z","integrations":[{
        "id":ID,"ownerAccount":OWNER,"state":"revoked","scopes":["agent.view"],"r9Svc":draft["fingerprint"],
        "interruptRunning":true,"revokedAt":null,"expiresAt":"2099-01-01T00:00:00.000Z","quotaPerSecond":10
    }]}});
    let snapshot = PortalCheckpoint::parse(&serde_json::to_vec(&source).unwrap(), &runtime.binding).unwrap();
    let old = runtime.policies.load(&runtime.binding).await.unwrap();
    let unbound = old.apply_checkpoint(snapshot.clone(), old.received_at).unwrap();
    runtime.policies.commit(&old,&unbound).await.unwrap();
    let fence = Binding::new(origin, 2).unwrap();
    fence.initialize(&db.pool, true).await.unwrap();
    let review = |fence| plan::prepare_with_sources(&db.pool, fence, &genesis, None, Some(&runtime.binding), Some(&runtime.vault));
    let before = review(&fence).await.unwrap();
    assert_eq!(before["portal_service_evidence"]["status"], "awaiting_checkpoint");
    let bound = unbound.apply_checkpoint(snapshot.clone(), old.received_at).unwrap();
    runtime.policies.commit_for_recovery(&unbound, &bound, Some(&fence)).await.unwrap();
    let observed = review(&fence).await.unwrap();
    let evidence = &observed["portal_service_evidence"];
    assert_eq!(evidence["generation"], "2");
    assert_eq!(evidence["services"][0]["service_id"], format!("svc-{ID}"));
    let action = &evidence["services"][0]["observation"];
    assert_eq!(action["state"], "revoked");
    assert_eq!(action["interrupt_running"], true);
    assert_eq!(evidence["services"][0]["snapshot_review"],
        json!({"status":"coverage_ended","coverage_end":{"reason":"membership_removed"},
            "fresh_stop_actions":[{"action":"revoke","interrupt_running":true}]}));
    assert!(action["revoked_at"].is_null());
    assert_ne!(before["portal_service_evidence_hash"],observed["portal_service_evidence_hash"]);
    assert_eq!(observed["recovery_ready"],false);

    let mut wrong_key = snapshot.clone();
    wrong_key.integrations.get_mut(ID).unwrap().policy.r9_svc = Some("e".repeat(64));
    let wrong = bound.apply_checkpoint(wrong_key, old.received_at).unwrap();
    runtime.policies.commit_for_recovery(&bound, &wrong, Some(&fence)).await.unwrap();
    let unresolved = review(&fence).await.unwrap();
    assert_eq!(unresolved["portal_service_evidence"]["services"][0]["observation"], json!({"status":"unresolved"}));

    let late = wrong.apply_checkpoint(snapshot, old.received_at).unwrap();
    let newer = Binding::new(origin, 3).unwrap();
    newer.initialize(&db.pool,true).await.unwrap();
    assert!(runtime.policies.commit_for_recovery(&wrong,&late,Some(&fence)).await.is_err());
    assert_eq!(review(&newer).await.unwrap()["portal_service_evidence"]["status"],"awaiting_checkpoint");
    runtime.policies.commit_for_recovery(&wrong,&late,Some(&newer)).await.unwrap();
    // Simulate the policy update of an older replica unaware of the stamp columns.
    sqlx::query("UPDATE station_integration_policy SET checkpoint=jsonb_set(checkpoint::jsonb,'{revision}',to_jsonb(1000))::text")
        .execute(&db.pool).await.unwrap();
    assert_eq!(review(&newer).await.unwrap()["portal_service_evidence"]["status"],"awaiting_checkpoint");
    drop(runtime);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_delegated_snapshot_actions_follow_current_policy_and_exact_provisioning() {
    use crate::integration_checkpoint::PortalCheckpoint;
    use crate::remote_api::recovery::delegated::Command;
    use crate::remote_api::recovery::delegated_recovery::{plan, Binding};
    let (db, runtime, fixture) = fixture().await;
    let genesis = fixture.log.genesis_hash().to_hex();
    let origin = &runtime.binding.station_origin;
    let recovery = &runtime.app.recovery;
    recovery.configure_delegated(origin, 1).await.unwrap();
    let draft = runtime.prepare(ID, OWNER, request(&fixture)).await.unwrap();
    append_body(&runtime, &fixture, serde_json::from_str(draft["bodyJSON"].as_str().unwrap()).unwrap()).await;
    assert_eq!(recovery.delegated_operation(&genesis, PRINCIPAL, Command::Ensure).await.0,StatusCode::OK);
    let fence = Binding::new(origin,2).unwrap();
    fence.initialize(&db.pool,true).await.unwrap();
    let replica = db.reconnect(2).await;
    let review = || plan::prepare_with_sources(&replica,&fence,&genesis,None,Some(&runtime.binding), Some(&runtime.vault));
    let future = "2099-01-01T00:00:00.000Z";
    let elapsed = "2000-01-01T00:00:00.000Z";
    let held_review = json!({"status":"reviewed","fresh_actions":[{"action":"cover"},{"action":"hold"}]});
    let released_review = json!({"status":"reviewed","fresh_actions":[{"action":"cover"},{"action":"release"}]});
    let unknown = json!({"status":"pre_expiry_state_unresolved"});
    for (state, expires_at, held, expected) in [
        ("paused", elapsed, None, &held_review),
        ("expired", future, None, &unknown),
        ("ready", elapsed, None, &unknown),
        ("expired", elapsed, Some(true), &held_review),
        ("expired", elapsed, Some(false), &released_review),
        ("ready", future, None, &released_review),
    ] {
        let previous = runtime.policies.load(&runtime.binding).await.unwrap();
        let mut source = json!({"changes":[],"cursor":previous.cursor,"checkpoint":{"at":"2026-11-23T10:00:00.000Z","integrations":[{
            "id":ID,"ownerAccount":OWNER,"state":state,"scopes":["agent.view"],"r9Svc":draft["fingerprint"],
            "expiresAt":expires_at,"quotaPerSecond":10
        }]}});
        if let Some(held) = held { source["checkpoint"]["integrations"][0]["held"] = json!(held); }
        let snapshot = PortalCheckpoint::parse(&serde_json::to_vec(&source).unwrap(),&runtime.binding).unwrap();
        let next = previous.apply_checkpoint(snapshot, previous.received_at).unwrap();
        runtime.policies.commit_for_recovery(&previous,&next,Some(&fence)).await.unwrap();
        let result = review().await.unwrap();
        let service = &result["portal_service_evidence"]["services"][0];
        assert_eq!(&service["snapshot_review"], expected);
        assert_eq!(service["observation"].get("held").and_then(Value::as_bool), held);
        assert_eq!(result["recovery_ready"], false);
    }
    // An authenticated snapshot alone cannot renew the ordinary policy lease.
    let fresh = runtime.policies.load(&runtime.binding).await.unwrap();
    let snapshot = fresh.portal_snapshot.clone().unwrap();
    let now = chrono::Utc::now().timestamp();
    for (received, release) in [(now - crate::integration_feed::MAX_POLICY_AGE_SECS, false),
                                (now + 600, false), (now, true)] {
        let previous = runtime.policies.load(&runtime.binding).await.unwrap();
        let mut next = previous.apply_checkpoint(snapshot.clone(), now).unwrap();
        next.received_at = received;
        runtime.policies.commit_for_recovery(&previous, &next, Some(&fence)).await.unwrap();
        let prepared = review().await.unwrap();
        let service = &prepared["portal_service_evidence"]["services"][0];
        assert_eq!(service["observation"]["state"], "ready");
        if release {
            assert_eq!(service["snapshot_review"]["fresh_actions"][1]["action"], "release");
        } else {
            assert_eq!(service["snapshot_review"], json!({"status":"owner_availability_unresolved"}));
        }
    }
    sqlx::query("UPDATE station_integration_provisioning SET context=jsonb_set(context::jsonb,'{genesis}',to_jsonb(repeat('a',64)))::text")
        .execute(&db.pool).await.unwrap();
    assert_eq!(review().await.unwrap()["portal_service_evidence"]["services"][0]["snapshot_review"],
        json!({"status":"provisioning_unresolved"}));
    replica.close().await;
    drop(runtime);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_delegated_recovery_commits_to_this_lists_owner_binding() {
    use crate::integration_checkpoint::PortalCheckpoint;
    use crate::remote_api::recovery::delegated::Command;
    use crate::remote_api::recovery::delegated_recovery::{plan, Binding};

    let origin = "https://station-dev.agora.build";
    let (db, runtime, fixture) = fixture_at_station("https://auth.example", None, origin).await;
    let genesis = fixture.log.genesis_hash().to_hex();
    let draft = runtime.prepare(ID, OWNER, request(&fixture)).await.unwrap();
    append_body(
        &runtime,
        &fixture,
        serde_json::from_str(draft["bodyJSON"].as_str().unwrap()).unwrap(),
    )
    .await;
    runtime
        .app
        .recovery
        .configure_delegated(origin, 1)
        .await
        .unwrap();
    assert_eq!(
        runtime
            .app
            .recovery
            .delegated_operation(&genesis, PRINCIPAL, Command::Ensure)
            .await
            .0,
        StatusCode::OK
    );
    let fence = Binding::new(origin, 2).unwrap();
    fence.initialize(&db.pool, true).await.unwrap();
    let replica = db.reconnect(2).await;
    let review =
        || plan::prepare_with_sources(&replica, &fence, &genesis, None, Some(&runtime.binding), Some(&runtime.vault));

    let mut old = runtime.policies.load(&runtime.binding).await.unwrap();
    let mut previous_hash = Value::Null;
    let other = "ab00000000000000000000000001";
    for (version, owner, id, state, complete, disabled) in [
        (1, OWNER, "old", "bound", true, false),
        (2, OWNER, "old", "unbound", true, false),
        (3, OWNER, "old", "released", true, false),
        (4, other, "other-private", "bound", true, false),
        (5, OWNER, "new", "bound", false, false),
        (6, OWNER, "new", "bound", false, true),
        (7, OWNER, "new", "bound", true, false),
    ] {
        let cursor = if version == 7 {
            old.cursor + 1
        } else {
            old.cursor
        };
        let source = json!({"changes":[],"cursor":cursor,"checkpoint":{
            "at":"2026-11-24T10:00:00.000Z","integrations":[{"id":ID,"ownerAccount":OWNER,
                "state":"ready","scopes":["agent.view"],"r9Svc":draft["fingerprint"],
                "expiresAt":"2099-01-01T00:00:00.000Z","quotaPerSecond":10}],
            "accounts":{"complete":complete,"disabled":if disabled { vec![OWNER] } else { vec![] }},
            "pendingReleases":[],
            "bindings":[{"account":owner,"accountId":fixture.log.account_id(),"genesisHash":genesis,
                "bindingId":id,"version":version,"bindingState":state}]}});
        let snapshot =
            PortalCheckpoint::parse(&serde_json::to_vec(&source).unwrap(), &runtime.binding)
                .unwrap();
        let mut next = old.apply_checkpoint(snapshot.clone(), old.received_at).unwrap();
        if version == 1 {
            let now = chrono::Utc::now().timestamp_millis();
            next.record_completed_read(now - 60_000, now);
            runtime.policies.commit_for_recovery(&old, &next, Some(&fence)).await.unwrap();
            let stale = review().await.unwrap();
            let evidence = &stale["portal_service_evidence"];
            assert_eq!(evidence["owner_availability"], "enabled");
            assert_eq!(evidence["owner_binding"]["state"], "bound");
            assert_eq!(evidence["services"][0]["snapshot_review"],
                json!({"status":"owner_availability_unresolved"}));
            old = next;
            next = old.apply_checkpoint(snapshot, old.received_at).unwrap();
        }
        let now = chrono::Utc::now().timestamp_millis();
        next.record_completed_read(now, now);
        runtime
            .policies
            .commit_for_recovery(&old, &next, Some(&fence))
            .await
            .unwrap();
        old = next;
        let prepared = review().await.unwrap();
        let observed = &prepared["portal_service_evidence"];
        if owner == OWNER {
            assert_eq!(
                observed["owner_binding"],
                json!({"status":"observed","binding_id":id,"version":version,"state":state})
            );
        } else {
            assert_eq!(observed["owner_binding"], json!({"status":"unresolved"}));
            let encoded = observed.to_string();
            assert!(!encoded.contains(other) && !encoded.contains(id));
        }
        let availability = if disabled {
            "disabled"
        } else if complete {
            "enabled"
        } else {
            "unknown"
        };
        assert_eq!(observed["owner_availability"], availability);
        let review = &observed["services"][0]["snapshot_review"];
        if version == 1 {
            assert_eq!(review["status"], "reviewed");
        } else {
            assert_eq!(review, &json!({"status":"owner_availability_unresolved"}));
        }
        assert_ne!(prepared["portal_service_evidence_hash"], previous_hash);
        previous_hash = prepared["portal_service_evidence_hash"].clone();
        assert_eq!(prepared["recovery_ready"], false);
    }

    let mut writer = db.pool.begin().await.unwrap();
    sqlx::query("SELECT 1 FROM station_integration_policy WHERE binding=$1 FOR UPDATE")
        .bind(runtime.binding.storage_key().unwrap())
        .execute(&mut *writer)
        .await
        .unwrap();
    let error = review().await.unwrap_err();
    assert_eq!(
        error.as_database_error().and_then(|e| e.code()).as_deref(),
        Some("55P03")
    );
    writer.rollback().await.unwrap();
    assert_eq!(
        review().await.unwrap()["portal_service_evidence_hash"],
        previous_hash
    );
    replica.close().await;
    drop(runtime);
    db.cleanup().await;
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_delegated_recovery_inventories_provisioning_before_enrollment() {
    use crate::integration_checkpoint::PortalCheckpoint;
    use crate::remote_api::recovery::delegated::Command;
    use crate::remote_api::recovery::delegated_recovery::{plan, Binding};

    let (db, runtime, fixture) = fixture().await;
    let genesis = fixture.log.genesis_hash().to_hex();
    let origin = &runtime.binding.station_origin;
    runtime
        .app
        .recovery
        .configure_delegated(origin, 1)
        .await
        .unwrap();
    let draft = runtime.prepare(ID, OWNER, request(&fixture)).await.unwrap();
    assert_eq!(
        runtime
            .app
            .recovery
            .delegated_operation(&genesis, PRINCIPAL, Command::Ensure)
            .await
            .0,
        StatusCode::OK
    );
    let fence = Binding::new(origin, 2).unwrap();
    fence.initialize(&db.pool, true).await.unwrap();
    let previous = runtime.policies.load(&runtime.binding).await.unwrap();
    // The native manager never enrolled this key. The trusted checkpoint
    // does not know its fingerprint, and this restore has no signing store.
    let source = json!({"changes":[],"cursor":previous.cursor,"checkpoint":{
        "at":"2026-11-24T10:00:00.000Z","integrations":[]}});
    let snapshot =
        PortalCheckpoint::parse(&serde_json::to_vec(&source).unwrap(), &runtime.binding).unwrap();
    let next = previous
        .apply_checkpoint(snapshot, previous.received_at)
        .unwrap();
    runtime
        .policies
        .commit_for_recovery(&previous, &next, Some(&fence))
        .await
        .unwrap();

    let binding = runtime.binding.storage_key().unwrap();
    let pending = "i-11111111111111111111111111";
    for (id, owner, list) in [
        (pending, OWNER, genesis.clone()),
        ("i-22222222222222222222222222", OWNER, "a".repeat(64)),
        (
            "i-33333333333333333333333333",
            "ab00000000000000000000000001",
            genesis.clone(),
        ),
    ] {
        let context = ServiceKeyContext {
            issuer: runtime.binding.issuer.clone(),
            station_origin: origin.clone(),
            owner: owner.into(),
            integration_id: id.into(),
            genesis: list,
            service_id: format!("svc-{id}"),
        };
        sqlx::query("INSERT INTO station_integration_provisioning(binding,integration_id,context) VALUES($1,$2,$3)")
            .bind(&binding).bind(id).bind(serde_json::to_string(&context).unwrap())
            .execute(&db.pool).await.unwrap();
    }
    let replica = db.reconnect(2).await;
    let review = || {
        plan::prepare_with_sources(
            &replica,
            &fence,
            &genesis,
            None,
            Some(&runtime.binding),
            Some(&runtime.vault),
        )
    };
    let prepared = review().await.unwrap();
    let evidence = &prepared["portal_service_evidence"];
    assert_eq!(
        evidence["provisioned_without_membership"],
        json!([{
            "service_id":format!("svc-{ID}"), "key_fingerprint":draft["fingerprint"],
            "portal_observation":{"status":"unresolved"}
        }])
    );
    assert_eq!(
        evidence["provisioning_without_fingerprint"],
        json!([format!("svc-{pending}")])
    );
    assert_eq!(evidence["services"], json!([]));
    assert_eq!(prepared["recovery_ready"], false);
    assert_eq!(
        review().await.unwrap()["portal_service_evidence_hash"],
        prepared["portal_service_evidence_hash"]
    );
    let protected = &evidence["protected_service_keys"];
    assert_eq!(protected.as_array().unwrap().len(), 2);
    assert_eq!(protected[0]["status"], "matched");
    assert_eq!(protected[0]["key_fingerprint"], draft["fingerprint"]);
    assert_eq!(protected[1]["status"], "missing");

    let stored: String = sqlx::query_scalar(
        "SELECT context FROM station_integration_provisioning WHERE binding=$1 AND integration_id=$2",
    ).bind(&binding).bind(ID).fetch_one(&db.pool).await.unwrap();
    let context: ServiceKeyContext = serde_json::from_str(&stored).unwrap();
    let (key_context, sealed): (String, String) =
        sqlx::query_as("SELECT context,sealed FROM station_service_keys")
            .fetch_one(&db.pool)
            .await
            .unwrap();

    // Restore between the durable envelope write and fingerprint write.
    sqlx::query("UPDATE station_integration_provisioning SET fingerprint=NULL WHERE binding=$1 AND integration_id=$2")
        .bind(&binding).bind(ID).execute(&db.pool).await.unwrap();
    let interrupted = review().await.unwrap();
    let evidence = &interrupted["portal_service_evidence"];
    assert_eq!(
        evidence["protected_service_keys"][0],
        json!({
            "service_id":context.service_id, "status":"pending", "provisioning_fingerprint":null,
            "key_fingerprint":draft["fingerprint"], "portal_observation":{"status":"unresolved"}
        })
    );
    assert_eq!(
        evidence["provisioning_without_fingerprint"],
        json!([context.service_id, format!("svc-{pending}")])
    );
    assert_eq!(evidence["provisioned_without_membership"], json!([]));
    assert_eq!(evidence["services"], json!([]));
    assert_eq!(interrupted["recovery_ready"], false);
    let repeat = plan::prepare_with_sources(
        &db.pool,
        &fence,
        &genesis,
        None,
        Some(&runtime.binding),
        Some(&runtime.vault),
    )
    .await
    .unwrap();
    assert_eq!(
        interrupted["portal_service_evidence_hash"],
        repeat["portal_service_evidence_hash"]
    );
    let unchanged: (Option<String>, String) = sqlx::query_as(
        "SELECT fingerprint,sealed FROM station_integration_provisioning,station_service_keys
         WHERE binding=$1 AND integration_id=$2 AND station_service_keys.context=$3",
    )
    .bind(&binding)
    .bind(ID)
    .bind(&key_context)
    .fetch_one(&db.pool)
    .await
    .unwrap();
    assert_eq!(unchanged, (None, sealed.clone()));

    let without_vault = plan::prepare_with_sources(
        &db.pool,
        &fence,
        &genesis,
        None,
        Some(&runtime.binding),
        None,
    )
    .await
    .unwrap();
    assert!(without_vault["portal_service_evidence"]
        .get("protected_service_keys")
        .is_none());
    assert_eq!(
        without_vault["portal_service_evidence"]["provisioning_without_fingerprint"],
        evidence["provisioning_without_fingerprint"]
    );
    let other_vault = ServiceKeyVault::new(&[41; 32], "operator-test").unwrap();
    let wrong_vault = plan::prepare_with_sources(
        &db.pool,
        &fence,
        &genesis,
        None,
        Some(&runtime.binding),
        Some(&other_vault),
    )
    .await
    .unwrap();
    let unreadable = json!({"service_id":context.service_id, "status":"unreadable", "provisioning_fingerprint":null});
    assert_eq!(
        wrong_vault["portal_service_evidence"]["protected_service_keys"][0],
        unreadable
    );
    let mut other = context.clone();
    other.owner = "ab00000000000000000000000001".into();
    let foreign = serde_json::to_string(&runtime.vault.generate(&other).unwrap()).unwrap();
    for material in [foreign.as_str(), "corrupt"] {
        sqlx::query("UPDATE station_service_keys SET sealed=$1 WHERE context=$2")
            .bind(material)
            .bind(&key_context)
            .execute(&db.pool)
            .await
            .unwrap();
        assert_eq!(
            review().await.unwrap()["portal_service_evidence"]["protected_service_keys"][0],
            unreadable
        );
    }
    sqlx::query("UPDATE station_service_keys SET sealed=$1 WHERE context=$2")
        .bind(&sealed)
        .bind(&key_context)
        .execute(&db.pool)
        .await
        .unwrap();
    let unrelated = "a".repeat(64);
    sqlx::query("UPDATE station_integration_provisioning SET fingerprint=$1 WHERE binding=$2 AND integration_id=$3")
        .bind(&unrelated).bind(&binding).bind(ID).execute(&db.pool).await.unwrap();
    let mismatch = review().await.unwrap();
    let row = &mismatch["portal_service_evidence"]["protected_service_keys"][0];
    assert_eq!(row["status"], "mismatch");
    assert_eq!(row["provisioning_fingerprint"], unrelated);
    assert_eq!(row["key_fingerprint"], draft["fingerprint"]);
    assert_eq!(mismatch["recovery_ready"], false);
    sqlx::query("DELETE FROM station_service_keys WHERE context=$1")
        .bind(&key_context)
        .execute(&db.pool)
        .await
        .unwrap();
    let missing = review().await.unwrap();
    assert_eq!(
        missing["portal_service_evidence"]["protected_service_keys"][0],
        json!({"service_id":context.service_id,"status":"missing","provisioning_fingerprint":unrelated})
    );
    assert_eq!(
        sqlx::query_scalar::<_, i64>("SELECT count(*) FROM station_service_keys")
            .fetch_one(&db.pool)
            .await
            .unwrap(),
        0
    );
    assert!(!sqlx::query_scalar::<_, bool>(
        "SELECT ready FROM station_delegated_recovery WHERE origin=$1"
    )
    .bind(origin)
    .fetch_one(&db.pool)
    .await
    .unwrap());
    replica.close().await;
    drop(runtime);
    db.cleanup().await;
}
