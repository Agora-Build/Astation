//! The scope routes over the Postgres stores and a stored signed list.

use super::*;
use crate::account_store::PgAccountStore;
use crate::identity_store::{PgIdentityStore, SessionHost};
use crate::knowledge_store::{MemoryRow, PgKnowledgeStore, SkillRow};
use crate::remote_api::push_ingress::tests::Fixture;
use crate::remote_api::recovery::tests::TestAccountVerifier;
use crate::test_database::TestDatabase;
use crate::vault_store::{PgVaultStore, VaultError};
use atem_client::membership::Action;
use axum::body::Body;
use axum::http::Request;
use serde_json::{json, Value};
use tower::ServiceExt;

const ACCOUNT: &str = "account-test";

/// The Postgres stores beside a stored signed list of `account-test`, owned by
/// the login `alice`: managers `phone` and `desk`, host `host-a`.
struct Stored {
    database: TestDatabase,
    state: AppState,
    f: Fixture,
    genesis: String,
    /// The authorization of `host-a`'s session.
    host: String,
}

impl Stored {
    /// `created` makes the list, and so its lock, this test's own.
    async fn new(created: u64) -> Self {
        use atem_client::membership::Role::{Control, Manage, View};
        let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 16).await;
        let pool = database.pool.clone();
        let mut f = Fixture::new(created);
        f.add_native("desk", &signing::secret("desk"), &[Control, Manage, View]);
        let state = AppState {
            ai: None,
            recovery: RecoveryStore::postgres(pool.clone()),
            relay: crate::relay::RelayHub::new(),
            rtc_sessions: crate::rtc_session::RtcSessionStore::new(),
            identity: Arc::new(PgIdentityStore::new(pool.clone())),
            accounts: Arc::new(PgAccountStore::with_verifier(pool.clone(), Arc::new(TestAccountVerifier))),
            vault: Arc::new(PgVaultStore::new(pool.clone())),
            knowledge: Arc::new(PgKnowledgeStore::new(pool)),
        };
        f.publish_for(&state.recovery, "alice").await;
        // The login is known: its first calls, when concurrent, can collide storing its identity.
        state.accounts.verify_access_token("alice").await.unwrap();
        let genesis = f.log.genesis_hash().to_hex();
        let session = uuid::Uuid::new_v4().to_string();
        let bound = SessionHost { host: "host-a".into(), genesis: genesis.clone() };
        state.identity.bind(&session, ACCOUNT, &bound, chrono::Utc::now().timestamp()).await.unwrap();
        Self { database, state, f, genesis, host: format!("session {session}") }
    }

    /// `host-a`'s call.
    fn host(&self, method: &str, path: &str, body: impl ToString) -> Request<Body> {
        request(&self.host, method, &format!("{path}?id=host-a"), body)
    }

    /// The call of the manager `device`'s app, signed by it.
    fn app(&self, device: &str, method: &str, path: &str, body: impl ToString) -> Request<Body> {
        request("Bearer alice", method, &format!("{path}?id={device}&genesis={}", self.genesis), body)
    }

    /// How many transactions wait for the list's lock.
    async fn waiting(&self) -> i64 {
        sqlx::query_scalar(
            "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted \
             AND ((classid::bigint << 32) | objid::bigint) = hashtextextended($1, 0)",
        )
        .bind(&self.genesis)
        .fetch_one(&self.database.pool)
        .await
        .unwrap()
    }

    async fn until_waiting(&self, count: i64) {
        for _ in 0..500 {
            if self.waiting().await == count {
                return;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        panic!("{} of {count} wait for the list's lock", self.waiting().await);
    }

    /// Answers `calls` with `phone`'s change of the list stored between each
    /// call's judgement and its write: the list's lock is held here while the
    /// append, and then each call's write, queue for it in that order.
    async fn overtaken(&mut self, action: Action, calls: Vec<Request<Body>>) -> Vec<(StatusCode, Value)> {
        let before = self.f.log.head();
        let entry = self.f.append("manager", "phone", action);
        let mut held = self.database.pool.begin().await.unwrap();
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(&self.genesis)
            .execute(&mut *held)
            .await
            .unwrap();
        let (recovery, genesis) = (self.state.recovery.clone(), self.genesis.clone());
        let append = tokio::spawn(async move { recovery.append_test_entry(&genesis, "alice", entry, before).await });
        self.until_waiting(1).await;
        let router = crate::router(self.state.clone());
        let count = calls.len() as i64;
        let calls: Vec<_> = calls.into_iter().map(|call| tokio::spawn(router.clone().oneshot(call))).collect();
        // Each call passed its judgement, by the list as it was, and its write waits.
        self.until_waiting(1 + count).await;
        held.commit().await.unwrap();
        assert_eq!(append.await.unwrap(), StatusCode::OK);
        let mut answers = Vec::new();
        for call in calls {
            let response = call.await.unwrap().unwrap();
            let status = response.status();
            let bytes = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap();
            answers.push((status, serde_json::from_slice(&bytes).unwrap_or(Value::Null)));
        }
        answers
    }
}

fn request(authorization: &str, method: &str, uri: &str, body: impl ToString) -> Request<Body> {
    let request = Request::builder()
        .method(method)
        .uri(uri)
        .header("authorization", authorization)
        .header("content-type", "application/json")
        // The production router's rate limiter keys on the client address.
        .header("x-forwarded-for", "203.0.113.60");
    signing::request(request, body.to_string())
}

fn memory(id: &str, scope: &Scope) -> MemoryRow {
    MemoryRow {
        id: id.into(),
        scope: scope.clone(),
        content: format!("fact {id}"),
        content_hash: format!("h:{id}"),
        confidence: "medium".into(),
        source_agent: "claude".into(),
        source_machine: "host-a".into(),
        created_at: 1_700_000_000,
        deleted: false,
        deleted_at: None,
        valid_at: None,
        invalid_at: None,
        superseded_by: None,
        seq: 0,
    }
}

fn skill(name: &str, version: i64, scope: &Scope) -> SkillRow {
    SkillRow {
        scope: scope.clone(),
        name: name.into(),
        version,
        files: json!({"SKILL.md": "aGk="}),
        content_hash: format!("h:{version}"),
        source_agent: "claude".into(),
        source_machine: "host-a".into(),
        created_at: 1_700_000_000,
        deleted: false,
        purged: false,
        seq: 0,
    }
}

/// A row as a batch carries it.
fn wire(row: impl serde::Serialize) -> Value {
    let mut row = serde_json::to_value(row).unwrap();
    if row.get("files").is_some() {
        row["files_encoding"] = json!("base64");
    }
    row
}

fn not_current() -> (StatusCode, Value) {
    (StatusCode::FORBIDDEN, json!({"error": NOT_CURRENT}))
}

/// A `remove_host` stored between a call's judgement and its write: the removed
/// host's write is refused whole, and a manager's new row in its scope is out of scope.
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn a_memory_or_skill_write_judges_its_caller_again_under_the_lists_lock() {
    let mut stored = Stored::new(1_700_000_003_001).await;
    let (own, global) = (Scope::host("host-a"), Scope::global());
    let knowledge = stored.state.knowledge.clone();
    knowledge.add_memory(ACCOUNT, memory("m-own", &own)).await.unwrap();
    knowledge.add_memory(ACCOUNT, memory("m-global", &global)).await.unwrap();
    knowledge.push_skill(ACCOUNT, skill("notes", 1, &global), 0).await.unwrap();

    let add = |id: &str, scope: &Scope| json!({"op": "add", "memory": wire(memory(id, scope))});
    let push = |name: &str, version: i64, scope: &Scope| {
        json!({"op": "push", "skill": wire(skill(name, version, scope)), "base_version": version - 1})
    };
    let calls = vec![
        stored.host("POST", "/api/memory/batch", json!({"ops": [add("m-late-own", &own), add("m-late-global", &global)]})),
        stored.host("POST", "/api/memory/batch", json!({"ops": [{"op": "delete", "id": "m-global"}]})),
        stored.host("POST", "/api/memory/batch", json!({"ops": [{"op": "invalidate", "id": "m-global", "invalid_at": 5}]})),
        stored.host("POST", "/api/skills/batch", json!({"ops": [push("notes", 2, &global)]})),
        stored.host("POST", "/api/skills/batch", json!({"ops": [{"op": "delete", "scope": "global", "name": "notes"}]})),
        stored.app("phone", "POST", "/api/memory/batch", json!({"ops": [add("m-app-own", &own), add("m-app-global", &global)]})),
        stored.app("desk", "POST", "/api/skills/batch", json!({"ops": [push("late", 1, &own), push("late", 1, &global)]})),
    ];
    let answers = stored.overtaken(Action::RemoveHost { host_id: "host-a".into() }, calls).await;
    for answer in &answers[..5] {
        assert_eq!(*answer, not_current());
    }
    let out_of_scope = json!({"ok": false, "error": "out of scope"});
    for (status, body) in &answers[5..] {
        assert_eq!(*status, StatusCode::OK);
        assert_eq!(body["results"][0], out_of_scope, "{body}");
        assert_eq!(body["results"][1]["ok"], true, "{body}");
    }

    // The host wrote nothing, and its scope stays erased.
    let memories = knowledge.pull_memories(ACCOUNT, &Reach::Manager, 0, 100).await.unwrap();
    let kept: Vec<_> = memories.iter().map(|m| (m.id.as_str(), m.deleted, m.invalid_at)).collect();
    assert_eq!(kept, [("m-global", false, None), ("m-app-global", false, None)]);
    let skills = knowledge.pull_skills(ACCOUNT, &Reach::Manager, 0, 100).await.unwrap();
    let kept: Vec<_> = skills.iter().map(|s| (s.name.as_str(), s.version, s.deleted, s.scope.scope.as_str())).collect();
    assert_eq!(kept, [("notes", 1, false, "global"), ("late", 1, false, "global")]);
    stored.database.cleanup().await;
}

/// The same for the vault routes.
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn a_vault_write_judges_its_caller_again_under_the_lists_lock() {
    let mut stored = Stored::new(1_700_000_003_002).await;
    let vault = stored.state.vault.clone();
    let shared = vault.create_vault(ACCOUNT, "host-a", &Scope::global(), "shared").await.unwrap();
    let own = vault.create_vault(ACCOUNT, "host-a", &Scope::host("host-a"), "own").await.unwrap();
    vault.append(ACCOUNT, &shared, "host-a", "first").await.unwrap();

    let to_host = json!({"scope": "host", "host": "host-a"});
    let calls = vec![
        stored.host("POST", "/api/vault", json!({"summary": "late", "scope": "global"})),
        stored.host("POST", &format!("/api/vault/{shared}"), json!({"text": "late"})),
        stored.host("POST", &format!("/api/vault/{shared}"), json!({"text": "late", "entry_id": 1})),
        stored.host("POST", &format!("/api/vault/{shared}/summary"), json!({"text": "late"})),
        stored.host("POST", &format!("/api/vault/{shared}/scope"), to_host.clone()),
        stored.host("POST", &format!("/api/vault/{own}"), json!({"text": "late"})),
        stored.app("phone", "POST", "/api/vault", json!({"summary": "late", "scope": "host", "host": "host-a"})),
        stored.app("desk", "POST", &format!("/api/vault/{shared}/scope"), to_host),
        // The host's own vault went with its scope.
        stored.app("phone", "POST", &format!("/api/vault/{own}"), json!({"text": "late"})),
    ];
    let answers = stored.overtaken(Action::RemoveHost { host_id: "host-a".into() }, calls).await;
    for answer in &answers[..6] {
        assert_eq!(*answer, not_current());
    }
    for answer in &answers[6..8] {
        assert_eq!(*answer, (StatusCode::FORBIDDEN, json!({"error": "out of scope"})));
    }
    assert_eq!(answers[8], (StatusCode::NOT_FOUND, json!({"error": "vault not found"})));

    let listed = vault.list_readable(ACCOUNT, &Reach::Manager).await.unwrap();
    let kept: Vec<_> = listed.iter().map(|v| (v.vault_id.as_str(), v.summary.as_str(), v.scope.scope.as_str())).collect();
    assert_eq!(kept, [(shared.as_str(), "shared", "global")]);
    let entries = vault.read(&shared, None, true).await.unwrap();
    let kept: Vec<_> = entries.iter().map(|e| (e.entry_no, e.version, e.content.as_str())).collect();
    assert_eq!(kept, [(1, 1, "first")]);
    stored.database.cleanup().await;
}

/// A `project_set` that leaves the host out, then a `project_remove`, each
/// stored between a call's judgement and its write: the host's new row in the
/// project is out of scope, and then a manager's is.
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn a_write_into_a_project_judges_its_scope_again_under_the_lists_lock() {
    use super::tests::{project_set, P1};
    let mut stored = Stored::new(1_700_000_003_004).await;
    let before = stored.f.log.head();
    let entry = stored.f.append("manager", "phone", project_set(P1, "alpha", &["host-a"]));
    assert_eq!(stored.state.recovery.append_test_entry(&stored.genesis, "alice", entry, before).await, StatusCode::OK);

    let (project, global) = (Scope::project(P1), Scope::global());
    let add = |id: &str, scope: &Scope| json!({"op": "add", "memory": wire(memory(id, scope))});
    let out_of_scope = json!({"ok": false, "error": "out of scope"});
    let calls = vec![
        stored.host("POST", "/api/memory/batch", json!({"ops": [add("m-host", &project), add("m-host-global", &global)]})),
        stored.host("POST", "/api/vault", json!({"summary": "late", "scope": "project", "project": P1})),
        stored.app("phone", "POST", "/api/memory/batch", json!({"ops": [add("m-app", &project)]})),
    ];
    let answers = stored.overtaken(project_set(P1, "alpha", &[]), calls).await;
    assert_eq!(answers[0].1["results"][0], out_of_scope, "{answers:?}");
    assert_eq!(answers[0].1["results"][1]["ok"], true, "{answers:?}");
    assert_eq!(answers[1], (StatusCode::FORBIDDEN, json!({"error": "out of scope"})));
    assert_eq!(answers[2].1["results"][0]["ok"], true, "{answers:?}");

    let calls = vec![stored.app(
        "phone",
        "POST",
        "/api/memory/batch",
        json!({"ops": [add("m-app-late", &project), add("m-app-global", &global)]}),
    )];
    let answers = stored.overtaken(Action::ProjectRemove { project_id: P1.into() }, calls).await;
    assert_eq!(answers[0].1["results"][0], out_of_scope, "{answers:?}");
    assert_eq!(answers[0].1["results"][1]["ok"], true, "{answers:?}");

    // The project's rows went with it.
    let memories = stored.state.knowledge.pull_memories(ACCOUNT, &Reach::Manager, 0, 100).await.unwrap();
    assert_eq!(memories.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["m-host-global", "m-app-global"]);
    stored.database.cleanup().await;
}

/// A manager removed between its PUT's judgement and the write stores nothing.
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn a_repos_document_put_judges_its_manager_again_under_the_lists_lock() {
    use base64::Engine;
    let mut stored = Stored::new(1_700_000_003_003).await;
    let sealed = format!("e1.0a1b2c3d.{}", base64::engine::general_purpose::STANDARD.encode([7u8; 48]));
    let path = |digit: &str| format!("/api/project-repos/{}", digit.repeat(64));
    let calls = vec![stored.app("desk", "PUT", &path("1"), &sealed), stored.app("phone", "PUT", &path("2"), &sealed)];
    let answers = stored.overtaken(Action::Remove { device_id: "desk".into() }, calls).await;
    assert_eq!(answers[0], not_current());
    assert_eq!(answers[1].0, StatusCode::NO_CONTENT);
    let kept: Vec<(String, String)> =
        sqlx::query_as("SELECT account_id, repos_hash FROM project_repos").fetch_all(&stored.database.pool).await.unwrap();
    assert_eq!(kept, [(ACCOUNT.to_string(), "2".repeat(64))]);
    stored.database.cleanup().await;
}

/// One row in each scope, interleaved so that a page of a host's rows skips the others'.
fn scopes() -> [(&'static str, Scope); 7] {
    [
        ("g-1", Scope::global()),
        ("z-1", Scope::host("host-z")),
        ("a-1", Scope::host("host-a")),
        ("p-1", Scope::project("p-1")),
        ("z-2", Scope::host("host-z")),
        ("r-1", Scope::repo("repo-a")),
        ("a-2", Scope::host("host-a")),
    ]
}

/// `host-z` is in the project `p-1`, and `host-a` in none.
fn hosts() -> (Reach, Reach) {
    (Reach::of_host("host-a", &[]), Reach::of_host("host-z", &["p-1"]))
}

/// A host's reach with another host's rows beside its own: it is sent `global`,
/// `repo`, its own and its projects' rows, and its delete, invalidate and
/// rewrite of the others' change nothing.
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn a_host_is_neither_sent_nor_changes_another_hosts_memories_and_skills() {
    let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let knowledge = PgKnowledgeStore::new(database.pool.clone());
    for (id, scope) in &scopes() {
        knowledge.add_memory(ACCOUNT, memory(id, scope)).await.unwrap();
        knowledge.push_skill(ACCOUNT, skill(id, 1, scope), 0).await.unwrap();
    }
    let (a, z) = hosts();
    for (reach, limit, sent) in [
        (&a, 100, vec!["g-1", "a-1", "r-1", "a-2"]),
        (&z, 100, vec!["g-1", "z-1", "p-1", "z-2", "r-1"]),
        (&Reach::Manager, 100, vec!["g-1", "z-1", "a-1", "p-1", "z-2", "r-1", "a-2"]),
        // The rows left out don't count against the limit.
        (&a, 3, vec!["g-1", "a-1", "r-1"]),
        (&z, 2, vec!["g-1", "z-1"]),
    ] {
        let memories = knowledge.pull_memories(ACCOUNT, reach, 0, limit).await.unwrap();
        assert_eq!(memories.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), sent, "{reach:?} {limit}");
        let skills = knowledge.pull_skills(ACCOUNT, reach, 0, limit).await.unwrap();
        assert_eq!(skills.iter().map(|s| s.name.as_str()).collect::<Vec<_>>(), sent, "{reach:?} {limit}");
    }

    let stored = knowledge.pull_memories(ACCOUNT, &Reach::Manager, 0, 100).await.unwrap();
    // An `add` under another host's id stores nothing and says whose scope
    // holds it, which the route answers `id conflict`.
    let taken = knowledge.add_memory(ACCOUNT, memory("z-1", &Scope::host("host-a"))).await.unwrap();
    assert_eq!((taken.scope.clone(), a.sent(&taken.scope)), (Scope::host("host-z"), false));
    assert_eq!(knowledge.pull_memories(ACCOUNT, &Reach::Manager, 0, 100).await.unwrap(), stored);

    // A rewrite is a key migration's: the account is `enabling`.
    sqlx::query("INSERT INTO data_account_encryption (data_account, mode, kid, updated_at) VALUES ($1, 'enabling', '0123abcd', 1)")
        .bind(ACCOUNT)
        .execute(&database.pool)
        .await
        .unwrap();
    let sealed = format!("e1.0123abcd.{}", "QUFB".repeat(14));
    let hash = format!("h1.0123abcd.{}", "b".repeat(64));
    for id in ["z-1", "z-2", "p-1"] {
        assert_eq!(knowledge.delete_memory(ACCOUNT, &a, id).await.unwrap(), 0, "{id}");
        assert_eq!(knowledge.invalidate_memory(ACCOUNT, &a, id, 1_700_000_100, None).await.unwrap(), 0, "{id}");
        assert_eq!(knowledge.rewrite_memory_fields(ACCOUNT, &a, id, "", &sealed, &hash).await.unwrap(), 0, "{id}");
    }
    assert_eq!(knowledge.pull_memories(ACCOUNT, &Reach::Manager, 0, 100).await.unwrap(), stored);

    // Its own rows it changes.
    assert_ne!(knowledge.rewrite_memory_fields(ACCOUNT, &a, "a-1", "", &sealed, &hash).await.unwrap(), 0);
    assert_ne!(knowledge.invalidate_memory(ACCOUNT, &a, "a-1", 1_700_000_100, None).await.unwrap(), 0);
    assert_ne!(knowledge.delete_memory(ACCOUNT, &a, "a-2").await.unwrap(), 0);
    let theirs = knowledge.pull_memories(ACCOUNT, &z, 0, 100).await.unwrap();
    let kept: Vec<_> = theirs.iter().map(|m| (m.id.as_str(), m.content.as_str(), m.deleted, m.invalid_at)).collect();
    assert_eq!(
        kept,
        [
            ("g-1", "fact g-1", false, None),
            ("z-1", "fact z-1", false, None),
            ("p-1", "fact p-1", false, None),
            ("z-2", "fact z-2", false, None),
            ("r-1", "fact r-1", false, None)
        ]
    );
    // A project's host changes its rows.
    assert_ne!(knowledge.invalidate_memory(ACCOUNT, &z, "p-1", 1_700_000_100, None).await.unwrap(), 0);
    database.cleanup().await;
}

/// The vault list with another host's vaults beside a host's own.
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn a_host_is_not_listed_another_hosts_vaults() {
    let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let vault = PgVaultStore::new(database.pool.clone());
    for (name, scope) in &scopes() {
        vault.create_vault(ACCOUNT, "host-a", scope, name).await.unwrap();
    }
    let (a, z) = hosts();
    for (reach, sent) in [
        (&a, vec!["g-1", "a-1", "r-1", "a-2"]),
        (&z, vec!["g-1", "z-1", "p-1", "z-2", "r-1"]),
        (&Reach::Manager, vec!["g-1", "z-1", "a-1", "p-1", "z-2", "r-1", "a-2"]),
    ] {
        let listed = vault.list_readable(ACCOUNT, reach).await.unwrap();
        assert_eq!(listed.iter().map(|v| v.summary.as_str()).collect::<Vec<_>>(), sent, "{reach:?}");
    }
    database.cleanup().await;
}

/// The vault list's counts and last writer, and a vault deleted with its history.
#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn a_vault_list_says_who_wrote_last_and_a_deleted_vault_is_gone() {
    let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
    let vault = PgVaultStore::new(database.pool.clone());
    let empty = vault.create_vault(ACCOUNT, "host-a", &Scope::global(), "empty").await.unwrap();
    let notes = vault.create_vault(ACCOUNT, "host-a", &Scope::global(), "notes").await.unwrap();
    vault.append(ACCOUNT, &notes, "host-a", "one").await.unwrap();
    vault.append(ACCOUNT, &notes, "host-a", "two").await.unwrap();
    vault.override_entry(ACCOUNT, &notes, 1, "host-z", "one again").await.unwrap();
    let last = vault.read(&notes, None, true).await.unwrap().pop().unwrap();
    let listed = vault.list_readable(ACCOUNT, &Reach::Manager).await.unwrap();
    let shown: Vec<_> = listed.iter().map(|v| (v.vault_id.as_str(), v.entries, v.last_writer.as_deref(), v.last_written_at)).collect();
    assert_eq!(shown, [(empty.as_str(), 0, None, None), (notes.as_str(), 2, Some("host-z"), Some(last.created_at))]);

    assert!(matches!(vault.delete_vault("other", &notes).await, Err(VaultError::NotFound)));
    vault.delete_vault(ACCOUNT, &notes).await.unwrap();
    assert!(matches!(vault.delete_vault(ACCOUNT, &notes).await, Err(VaultError::NotFound)));
    let left: i64 = sqlx::query_scalar("SELECT count(*) FROM vault_entries WHERE vault_id = $1").bind(&notes).fetch_one(&database.pool).await.unwrap();
    assert_eq!(left, 0);
    assert_eq!(vault.list_readable(ACCOUNT, &Reach::Manager).await.unwrap().len(), 1);
    database.cleanup().await;
}
