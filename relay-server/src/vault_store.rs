use async_trait::async_trait;
use chrono::{DateTime, Utc};
use rand::Rng;
use serde::{Deserialize, Serialize};
use sqlx::Row;
use std::collections::HashMap;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::Arc;
use tokio::sync::RwLock;

use crate::encryption::{classify_envelope, classify_hash, hash_kid, valid_envelope, valid_hash, EncryptionCounts};
use crate::scopes::{sent_sql, Judged, Reach, Scope, Stale, NOT_CURRENT};

/// One row in a vault. Field names/types must match the atem client
/// (`Atem/src/vault_client.rs::VaultEntry`) exactly.
#[derive(Debug, Clone, Serialize)]
pub struct VaultEntry {
    pub seq: i64,
    pub entry_no: i32,
    pub version: i32,
    pub kind: String,
    pub writer_id: String,
    pub content: String,
    pub created_at: DateTime<Utc>,
}

/// `GET /api/vault` list item.
#[derive(Debug, Clone, Serialize)]
pub struct VaultListItem {
    pub vault_id: String,
    pub summary: String,
    /// The four scope fields, flat in the item.
    #[serde(flatten)]
    pub scope: Scope,
    /// How many entries it has; an entry's versions count once.
    pub entries: i64,
    /// Who wrote it last, and when. `null` while it has no entry.
    pub last_writer: Option<String>,
    pub last_written_at: Option<DateTime<Utc>>,
}

/// Append/override write result.
#[derive(Debug, Clone, Serialize)]
pub struct WriteResult {
    pub entry_no: i32,
    pub version: i32,
    pub seq: i64,
}

/// Per-vault metadata used for authorization checks.
#[derive(Debug, Clone)]
pub struct VaultMeta {
    pub work_session_id: String,
    /// Covers all the vault's entries.
    pub scope: Scope,
}

#[derive(Debug, Clone, Deserialize)]
pub struct VaultRewriteEntry {
    pub entry_no: i32,
    pub version: i32,
    pub content: String,
}

#[derive(Debug)]
pub enum VaultError {
    NotFound,
    EncryptionConflict,
    /// A vault to seal again moved to another repo, or out of its repo, since it was read.
    RepoChanged,
    /// The device list stopped naming the caller after it was judged (`Judged::hold`).
    NotCurrent,
    /// A vault's new host or project stopped being live after the caller was judged.
    OutOfScope,
    Db(String),
}

impl std::fmt::Display for VaultError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            VaultError::NotFound => write!(f, "vault not found"),
            VaultError::EncryptionConflict => {
                write!(f, "vault content does not match the account encryption mode")
            }
            VaultError::RepoChanged => write!(f, "the vault's repo changed; read it again"),
            VaultError::NotCurrent => write!(f, "{NOT_CURRENT}"),
            VaultError::OutOfScope => write!(f, "out of scope"),
            VaultError::Db(s) => write!(f, "database error: {}", s),
        }
    }
}

/// Refuses `repo`, the hash a vault read earlier gets under the new key, when `stored` has
/// another hash under that key already or is no repo any more: the vault was moved in between.
fn check_repo(stored: &Scope, repo: Option<&str>) -> Result<(), VaultError> {
    match repo {
        Some(repo)
            if stored.scope != "repo"
                || (stored.repo != repo && hash_kid(&stored.repo) == hash_kid(repo)) =>
        {
            Err(VaultError::RepoChanged)
        }
        _ => Ok(()),
    }
}

/// Generate a short, URL-safe, non-sequential vault id: `v-` + 8 base62 chars.
pub fn generate_vault_id() -> String {
    const CHARS: &[u8] = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    let mut rng = rand::thread_rng();
    let suffix: String = (0..8)
        .map(|_| CHARS[rng.gen_range(0..CHARS.len())] as char)
        .collect();
    format!("v-{}", suffix)
}

/// Storage abstraction for vaults. The handlers depend on this trait so tests
/// can use an in-memory implementation and production uses Postgres.
#[async_trait]
pub trait VaultStore: Send + Sync {
    fn backend_name(&self) -> &'static str;

    /// Verify that the backing store can serve requests.
    async fn health_check(&self) -> Result<(), VaultError>;

    /// This store for one judged caller's writes: each first takes the device
    /// list's lock and judges the caller again (`Judged::hold`). `None`: a store
    /// with no device list in its database.
    fn held(&self, _writer: &Judged) -> Option<Arc<dyn VaultStore>> {
        None
    }

    async fn create_vault(
        &self,
        work_session_id: &str,
        created_by: &str,
        scope: &Scope,
        summary: &str,
    ) -> Result<String, VaultError>;

    /// Vaults in this account (work session) that `reach` is sent.
    async fn list_readable(
        &self,
        work_session_id: &str,
        reach: &Reach,
    ) -> Result<Vec<VaultListItem>, VaultError>;

    /// Moves the vault to another scope. It keeps its id, entries and history.
    async fn set_scope(
        &self,
        account: &str,
        vault_id: &str,
        scope: &Scope,
    ) -> Result<(), VaultError>;

    /// Deletes the vault with its entries and history.
    async fn delete_vault(&self, account: &str, vault_id: &str) -> Result<(), VaultError>;

    async fn read(
        &self,
        vault_id: &str,
        since: Option<i64>,
        history: bool,
    ) -> Result<Vec<VaultEntry>, VaultError>;

    /// Append a new content entry (version = 1, fresh entry_no).
    async fn append(
        &self,
        account: &str,
        vault_id: &str,
        writer_id: &str,
        text: &str,
    ) -> Result<WriteResult, VaultError>;

    /// Override an existing entry_no with a new version (max version + 1).
    async fn override_entry(
        &self,
        account: &str,
        vault_id: &str,
        entry_no: i32,
        writer_id: &str,
        text: &str,
    ) -> Result<WriteResult, VaultError>;

    async fn set_summary(
        &self,
        account: &str,
        vault_id: &str,
        text: &str,
    ) -> Result<(), VaultError>;

    async fn get_meta(&self, vault_id: &str) -> Result<Option<VaultMeta>, VaultError>;

    /// DB-less account merge hook. The Postgres account store updates vaults
    /// in the same transaction as account membership and knowledge rows.
    async fn merge_accounts(
        &self,
        _sources: &[String],
        _target: &str,
    ) -> Result<(), VaultError> {
        Err(VaultError::Db(
            "account merge must be coordinated by the durable account store".to_string(),
        ))
    }

    async fn encryption_counts(
        &self,
        account: &str,
        kid: Option<&str>,
    ) -> Result<EncryptionCounts, VaultError>;

    /// Re-seals exactly the listed entry versions in one transaction, and the summary when given (`None` keeps
    /// it), so a migration may send a vault's history in several calls. Each keeps its `seq`, so the history
    /// keeps its order. `repo` is the new keyed hash of a vault whose scope is `repo`.
    async fn rewrite_encrypted_fields(
        &self,
        account: &str,
        vault_id: &str,
        summary: Option<&str>,
        repo: Option<&str>,
        entries: &[VaultRewriteEntry],
    ) -> Result<(), VaultError>;

    /// A project's sealed repos document (Atem's projects.md, section 3): one copy
    /// per account and digest. Stores it, or replaces the one stored.
    async fn put_project_repos(
        &self,
        account: &str,
        repos_hash: &str,
        sealed: &str,
    ) -> Result<(), VaultError>;

    async fn get_project_repos(
        &self,
        account: &str,
        repos_hash: &str,
    ) -> Result<Option<String>, VaultError>;
}

// ─────────────────────────── In-memory implementation ───────────────────────────

#[derive(Default)]
struct VaultRow {
    summary: String,
    scope: Scope,
    work_session_id: String,
    #[allow(dead_code)]
    created_by: String,
    next_entry_no: i32,
    entries: Vec<VaultEntry>,
}

/// In-memory vault store for tests and DB-less runs. Mirrors the existing
/// `RwLock<HashMap<…>>` style used by the other relay stores.
#[derive(Clone)]
pub struct InMemoryVaultStore {
    vaults: Arc<RwLock<HashMap<String, VaultRow>>>,
    /// Sealed repos documents by (account, digest).
    project_repos: Arc<RwLock<HashMap<(String, String), String>>>,
    seq: Arc<AtomicI64>,
}

impl InMemoryVaultStore {
    pub fn new() -> Self {
        Self {
            vaults: Arc::new(RwLock::new(HashMap::new())),
            project_repos: Arc::new(RwLock::new(HashMap::new())),
            seq: Arc::new(AtomicI64::new(0)),
        }
    }

    fn next_seq(&self) -> i64 {
        self.seq.fetch_add(1, Ordering::SeqCst) + 1
    }
}

impl Default for InMemoryVaultStore {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl VaultStore for InMemoryVaultStore {
    fn backend_name(&self) -> &'static str {
        "memory"
    }

    async fn health_check(&self) -> Result<(), VaultError> {
        Ok(())
    }

    async fn create_vault(
        &self,
        work_session_id: &str,
        created_by: &str,
        scope: &Scope,
        summary: &str,
    ) -> Result<String, VaultError> {
        let vault_id = generate_vault_id();
        let mut vaults = self.vaults.write().await;
        vaults.insert(
            vault_id.clone(),
            VaultRow {
                summary: summary.to_string(),
                scope: scope.clone(),
                work_session_id: work_session_id.to_string(),
                created_by: created_by.to_string(),
                next_entry_no: 1,
                entries: Vec::new(),
            },
        );
        Ok(vault_id)
    }

    async fn list_readable(
        &self,
        work_session_id: &str,
        reach: &Reach,
    ) -> Result<Vec<VaultListItem>, VaultError> {
        let vaults = self.vaults.read().await;
        let mut out: Vec<(i64, VaultListItem)> = vaults
            .iter()
            .filter(|(_, v)| v.work_session_id == work_session_id && reach.sent(&v.scope))
            .map(|(id, v)| {
                let first_seq = v.entries.first().map(|e| e.seq).unwrap_or(i64::MAX);
                (
                    first_seq,
                    VaultListItem {
                        vault_id: id.clone(),
                        summary: v.summary.clone(),
                        scope: v.scope.clone(),
                        entries: v.entries.iter().map(|e| e.entry_no).collect::<std::collections::HashSet<_>>().len() as i64,
                        last_writer: v.entries.last().map(|e| e.writer_id.clone()),
                        last_written_at: v.entries.last().map(|e| e.created_at),
                    },
                )
            })
            .collect();
        out.sort_by_key(|(s, _)| *s);
        Ok(out.into_iter().map(|(_, item)| item).collect())
    }

    async fn set_scope(
        &self,
        account: &str,
        vault_id: &str,
        scope: &Scope,
    ) -> Result<(), VaultError> {
        let mut vaults = self.vaults.write().await;
        let row = vaults
            .get_mut(vault_id)
            .filter(|row| row.work_session_id == account)
            .ok_or(VaultError::NotFound)?;
        row.scope = scope.clone();
        Ok(())
    }

    async fn delete_vault(&self, account: &str, vault_id: &str) -> Result<(), VaultError> {
        let mut vaults = self.vaults.write().await;
        if vaults.get(vault_id).is_none_or(|row| row.work_session_id != account) {
            return Err(VaultError::NotFound);
        }
        vaults.remove(vault_id);
        Ok(())
    }

    async fn read(
        &self,
        vault_id: &str,
        since: Option<i64>,
        history: bool,
    ) -> Result<Vec<VaultEntry>, VaultError> {
        let vaults = self.vaults.read().await;
        let row = vaults.get(vault_id).ok_or(VaultError::NotFound)?;
        let since = since.unwrap_or(0);

        if history {
            // Every row, ordered by seq, filtered by since.
            let mut entries: Vec<VaultEntry> = row
                .entries
                .iter()
                .filter(|e| e.seq > since)
                .cloned()
                .collect();
            entries.sort_by_key(|e| e.seq);
            Ok(entries)
        } else {
            // Current view: highest version per entry_no, ordered by entry_no.
            let mut latest: HashMap<i32, VaultEntry> = HashMap::new();
            for e in row.entries.iter().filter(|e| e.seq > since) {
                match latest.get(&e.entry_no) {
                    Some(existing) if existing.version >= e.version => {}
                    _ => {
                        latest.insert(e.entry_no, e.clone());
                    }
                }
            }
            let mut entries: Vec<VaultEntry> = latest.into_values().collect();
            entries.sort_by_key(|e| e.entry_no);
            Ok(entries)
        }
    }

    async fn append(
        &self,
        account: &str,
        vault_id: &str,
        writer_id: &str,
        text: &str,
    ) -> Result<WriteResult, VaultError> {
        let seq = self.next_seq();
        let mut vaults = self.vaults.write().await;
        let row = vaults.get_mut(vault_id).ok_or(VaultError::NotFound)?;
        if row.work_session_id != account {
            return Err(VaultError::NotFound);
        }
        let entry_no = row.next_entry_no;
        row.next_entry_no += 1;
        let entry = VaultEntry {
            seq,
            entry_no,
            version: 1,
            kind: "content".to_string(),
            writer_id: writer_id.to_string(),
            content: text.to_string(),
            created_at: Utc::now(),
        };
        row.entries.push(entry);
        Ok(WriteResult {
            entry_no,
            version: 1,
            seq,
        })
    }

    async fn override_entry(
        &self,
        account: &str,
        vault_id: &str,
        entry_no: i32,
        writer_id: &str,
        text: &str,
    ) -> Result<WriteResult, VaultError> {
        let seq = self.next_seq();
        let mut vaults = self.vaults.write().await;
        let row = vaults.get_mut(vault_id).ok_or(VaultError::NotFound)?;
        if row.work_session_id != account {
            return Err(VaultError::NotFound);
        }
        let max_version = row
            .entries
            .iter()
            .filter(|e| e.entry_no == entry_no)
            .map(|e| e.version)
            .max()
            .unwrap_or(0);
        let version = max_version + 1;
        let entry = VaultEntry {
            seq,
            entry_no,
            version,
            kind: "content".to_string(),
            writer_id: writer_id.to_string(),
            content: text.to_string(),
            created_at: Utc::now(),
        };
        row.entries.push(entry);
        Ok(WriteResult {
            entry_no,
            version,
            seq,
        })
    }

    async fn set_summary(
        &self,
        account: &str,
        vault_id: &str,
        text: &str,
    ) -> Result<(), VaultError> {
        let mut vaults = self.vaults.write().await;
        let row = vaults.get_mut(vault_id).ok_or(VaultError::NotFound)?;
        if row.work_session_id != account {
            return Err(VaultError::NotFound);
        }
        row.summary = text.to_string();
        Ok(())
    }

    async fn get_meta(&self, vault_id: &str) -> Result<Option<VaultMeta>, VaultError> {
        let vaults = self.vaults.read().await;
        Ok(vaults.get(vault_id).map(|v| VaultMeta {
            work_session_id: v.work_session_id.clone(),
            scope: v.scope.clone(),
        }))
    }

    async fn merge_accounts(
        &self,
        sources: &[String],
        target: &str,
    ) -> Result<(), VaultError> {
        let source_set: std::collections::HashSet<&str> =
            sources.iter().map(String::as_str).collect();
        let mut vaults = self.vaults.write().await;
        for vault in vaults.values_mut() {
            if source_set.contains(vault.work_session_id.as_str()) {
                vault.work_session_id = target.to_string();
            }
        }
        let mut repos = self.project_repos.write().await;
        let moved: Vec<(String, String)> =
            repos.keys().filter(|(account, _)| source_set.contains(account.as_str())).cloned().collect();
        for key in moved {
            if let Some(sealed) = repos.remove(&key) {
                repos.entry((target.to_string(), key.1)).or_insert(sealed);
            }
        }
        Ok(())
    }

    async fn encryption_counts(
        &self,
        account: &str,
        kid: Option<&str>,
    ) -> Result<EncryptionCounts, VaultError> {
        let vaults = self.vaults.read().await;
        let mut counts = EncryptionCounts::default();
        for vault in vaults.values().filter(|vault| vault.work_session_id == account) {
            counts.add(classify_envelope(&vault.summary, kid));
            counts.add(classify_hash(&vault.scope.repo, kid));
            for entry in &vault.entries {
                counts.add(classify_envelope(&entry.content, kid));
            }
        }
        Ok(counts)
    }

    async fn rewrite_encrypted_fields(
        &self,
        account: &str,
        vault_id: &str,
        summary: Option<&str>,
        repo: Option<&str>,
        entries: &[VaultRewriteEntry],
    ) -> Result<(), VaultError> {
        let mut vaults = self.vaults.write().await;
        let vault = vaults.get_mut(vault_id).ok_or(VaultError::NotFound)?;
        if vault.work_session_id != account {
            return Err(VaultError::NotFound);
        }
        // All or nothing, as the Postgres transaction.
        check_repo(&vault.scope, repo)?;
        let mut found = Vec::with_capacity(entries.len());
        for rewrite in entries {
            let index = vault
                .entries
                .iter()
                .position(|entry| entry.entry_no == rewrite.entry_no && entry.version == rewrite.version)
                .ok_or(VaultError::NotFound)?;
            found.push(index);
        }
        if let Some(summary) = summary {
            vault.summary = summary.to_string();
        }
        if let Some(repo) = repo {
            vault.scope.repo = repo.to_string();
        }
        for (index, rewrite) in found.into_iter().zip(entries) {
            vault.entries[index].content = rewrite.content.clone();
        }
        Ok(())
    }

    async fn put_project_repos(
        &self,
        account: &str,
        repos_hash: &str,
        sealed: &str,
    ) -> Result<(), VaultError> {
        self.project_repos
            .write()
            .await
            .insert((account.to_string(), repos_hash.to_string()), sealed.to_string());
        Ok(())
    }

    async fn get_project_repos(
        &self,
        account: &str,
        repos_hash: &str,
    ) -> Result<Option<String>, VaultError> {
        Ok(self
            .project_repos
            .read()
            .await
            .get(&(account.to_string(), repos_hash.to_string()))
            .cloned())
    }

}

// ─────────────────────────── Postgres implementation ───────────────────────────

/// Postgres-backed vault store. Uses runtime-checked queries (no compile-time
/// DB needed). Append/override run inside a transaction so concurrent writers
/// can't collide on (vault_id, entry_no, version).
#[derive(Clone)]
pub struct PgVaultStore {
    pool: sqlx::PgPool,
    /// The caller whose writes these are (`held`).
    writer: Option<Judged>,
}

impl PgVaultStore {
    pub fn new(pool: sqlx::PgPool) -> Self {
        Self { pool, writer: None }
    }

    /// A write's transaction. A judged caller's write takes the device list's
    /// lock first, before the account's; `scope` is the vault's new one.
    async fn begin(&self, scope: Option<&Scope>) -> Result<sqlx::Transaction<'static, sqlx::Postgres>, VaultError> {
        let mut tx = self.pool.begin().await.map_err(db_err)?;
        if let Some(writer) = &self.writer {
            match writer.hold(&mut tx, scope).await.map_err(db_err)? {
                Ok(()) => {}
                Err(Stale::Caller) => return Err(VaultError::NotCurrent),
                Err(Stale::Scope) => return Err(VaultError::OutOfScope),
            }
        }
        Ok(tx)
    }
}

fn db_err(e: sqlx::Error) -> VaultError {
    VaultError::Db(e.to_string())
}

async fn lock_account(
    conn: &mut sqlx::PgConnection,
    account: &str,
) -> Result<(), VaultError> {
    let key = serde_json::to_string(&["acct", account])
        .map_err(|error| VaultError::Db(error.to_string()))?;
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
        .bind(key)
        .execute(conn)
        .await
        .map_err(db_err)?;
    Ok(())
}

/// `values` are sealed fields; `repo` is a vault's keyed hash (`""` when it has none).
async fn validate_encryption_content<'a>(
    conn: &mut sqlx::PgConnection,
    account: &str,
    values: impl IntoIterator<Item = &'a str>,
    repo: &str,
    migration: bool,
) -> Result<(), VaultError> {
    lock_account(conn, account).await?;
    let state: Option<(String, String)> = sqlx::query_as(
        "SELECT mode, kid FROM data_account_encryption WHERE data_account = $1",
    )
    .bind(account)
    .fetch_optional(&mut *conn)
    .await
    .map_err(db_err)?;
    let (mode, kid) = state
        .map(|(mode, kid)| (mode, Some(kid)))
        .unwrap_or_else(|| ("off".to_string(), None));

    let allowed = values.into_iter().all(|value| {
        if value.is_empty() {
            return true;
        }
        let valid = kid
            .as_deref()
            .is_some_and(|current| valid_envelope(value, current));
        if migration {
            match mode.as_str() {
                "enabling" => valid,
                _ => false,
            }
        } else {
            match mode.as_str() {
                "off" => !value.starts_with("e1."),
                "enabling" | "on" => valid,
                _ => false,
            }
        }
    });
    let hashed = repo.is_empty() || {
        let valid = kid.as_deref().is_some_and(|current| valid_hash(repo, current));
        match (mode.as_str(), migration) {
            ("enabling", _) | ("on", false) => valid,
            ("off", false) => !repo.starts_with("h1."),
            _ => false,
        }
    };
    if allowed && hashed {
        Ok(())
    } else {
        Err(VaultError::EncryptionConflict)
    }
}

pub(crate) async fn postgres_encryption_counts(
    conn: &mut sqlx::PgConnection,
    account: &str,
    kid: Option<&str>,
) -> Result<EncryptionCounts, VaultError> {
    let summaries: Vec<(String, String)> = sqlx::query_as(
        "SELECT summary, repo FROM vaults WHERE work_session_id = $1",
    )
    .bind(account)
    .fetch_all(&mut *conn)
    .await
    .map_err(db_err)?;
    let entries: Vec<String> = sqlx::query_scalar(
        "SELECT e.content FROM vault_entries e JOIN vaults v ON v.vault_id = e.vault_id \
         WHERE v.work_session_id = $1",
    )
    .bind(account)
    .fetch_all(&mut *conn)
    .await
    .map_err(db_err)?;

    let mut counts = EncryptionCounts::default();
    for (summary, repo) in summaries {
        counts.add(classify_envelope(&summary, kid));
        counts.add(classify_hash(&repo, kid));
    }
    for content in entries {
        counts.add(classify_envelope(&content, kid));
    }
    Ok(counts)
}

#[async_trait]
impl VaultStore for PgVaultStore {
    fn backend_name(&self) -> &'static str {
        "postgres"
    }

    async fn health_check(&self) -> Result<(), VaultError> {
        sqlx::query("SELECT 1")
            .execute(&self.pool)
            .await
            .map_err(db_err)?;
        Ok(())
    }

    fn held(&self, writer: &Judged) -> Option<Arc<dyn VaultStore>> {
        Some(Arc::new(Self { pool: self.pool.clone(), writer: Some(writer.clone()) }))
    }

    async fn create_vault(
        &self,
        work_session_id: &str,
        created_by: &str,
        scope: &Scope,
        summary: &str,
    ) -> Result<String, VaultError> {
        let vault_id = generate_vault_id();
        let mut tx = self.begin(Some(scope)).await?;
        validate_encryption_content(&mut tx, work_session_id, [summary], &scope.repo, false).await?;
        sqlx::query(
            "INSERT INTO vaults (vault_id, summary, work_session_id, created_by, scope, host, project, repo) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
        )
        .bind(&vault_id)
        .bind(summary)
        .bind(work_session_id)
        .bind(created_by)
        .bind(&scope.scope)
        .bind(&scope.host)
        .bind(&scope.project)
        .bind(&scope.repo)
        .execute(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(vault_id)
    }

    async fn list_readable(
        &self,
        work_session_id: &str,
        reach: &Reach,
    ) -> Result<Vec<VaultListItem>, VaultError> {
        let rows: Vec<sqlx::postgres::PgRow> = sqlx::query(&format!(
            "SELECT vaults.vault_id, summary, scope, host, project, repo, \
             (SELECT count(DISTINCT entry_no) FROM vault_entries WHERE vault_id = vaults.vault_id) AS entries, \
             last.writer_id, last.written_at \
             FROM vaults LEFT JOIN LATERAL (SELECT writer_id, created_at AS written_at FROM vault_entries \
             WHERE vault_id = vaults.vault_id ORDER BY seq DESC LIMIT 1) last ON TRUE \
             WHERE work_session_id = $1 AND {} \
             ORDER BY vaults.created_at ASC",
            sent_sql("$2", "$3")
        ))
        .bind(work_session_id)
        .bind(reach.host())
        .bind(reach.projects())
        .fetch_all(&self.pool)
        .await
        .map_err(db_err)?;
        rows.iter()
            .map(|row| {
                Ok(VaultListItem {
                    vault_id: row.try_get("vault_id")?,
                    summary: row.try_get("summary")?,
                    scope: sqlx::FromRow::from_row(row)?,
                    entries: row.try_get("entries")?,
                    last_writer: row.try_get("writer_id")?,
                    last_written_at: row.try_get("written_at")?,
                })
            })
            .collect::<Result<_, sqlx::Error>>()
            .map_err(db_err)
    }

    async fn set_scope(
        &self,
        account: &str,
        vault_id: &str,
        scope: &Scope,
    ) -> Result<(), VaultError> {
        let mut tx = self.begin(Some(scope)).await?;
        validate_encryption_content(&mut tx, account, std::iter::empty(), &scope.repo, false).await?;
        let updated = sqlx::query(
            "UPDATE vaults SET scope = $3, host = $4, project = $5, repo = $6 \
             WHERE vault_id = $1 AND work_session_id = $2",
        )
        .bind(vault_id)
        .bind(account)
        .bind(&scope.scope)
        .bind(&scope.host)
        .bind(&scope.project)
        .bind(&scope.repo)
        .execute(&mut *tx)
        .await
        .map_err(db_err)?;
        if updated.rows_affected() == 0 {
            return Err(VaultError::NotFound);
        }
        tx.commit().await.map_err(db_err)?;
        Ok(())
    }

    async fn delete_vault(&self, account: &str, vault_id: &str) -> Result<(), VaultError> {
        let mut tx = self.begin(None).await?;
        lock_account(&mut tx, account).await?;
        // The vault's row first: an append holds it until its entry is in.
        let found = sqlx::query("SELECT 1 FROM vaults WHERE vault_id = $1 AND work_session_id = $2 FOR UPDATE")
            .bind(vault_id)
            .bind(account)
            .fetch_optional(&mut *tx)
            .await
            .map_err(db_err)?;
        if found.is_none() {
            return Err(VaultError::NotFound);
        }
        for sql in ["DELETE FROM vault_entries WHERE vault_id = $1", "DELETE FROM vaults WHERE vault_id = $1"] {
            sqlx::query(sql).bind(vault_id).execute(&mut *tx).await.map_err(db_err)?;
        }
        tx.commit().await.map_err(db_err)?;
        Ok(())
    }

    async fn read(
        &self,
        vault_id: &str,
        since: Option<i64>,
        history: bool,
    ) -> Result<Vec<VaultEntry>, VaultError> {
        let since = since.unwrap_or(0);
        let sql = if history {
            "SELECT seq, entry_no, version, kind, writer_id, content, created_at \
             FROM vault_entries WHERE vault_id = $1 AND seq > $2 ORDER BY seq ASC"
        } else {
            "SELECT DISTINCT ON (entry_no) seq, entry_no, version, kind, writer_id, content, created_at \
             FROM vault_entries WHERE vault_id = $1 AND seq > $2 \
             ORDER BY entry_no ASC, version DESC"
        };
        let rows: Vec<VaultEntryRow> = sqlx::query_as(sql)
            .bind(vault_id)
            .bind(since)
            .fetch_all(&self.pool)
            .await
            .map_err(db_err)?;
        Ok(rows.into_iter().map(Into::into).collect())
    }

    async fn append(
        &self,
        account: &str,
        vault_id: &str,
        writer_id: &str,
        text: &str,
    ) -> Result<WriteResult, VaultError> {
        let mut tx = self.begin(None).await?;
        validate_encryption_content(&mut tx, account, [text], "", false).await?;
        // Allocate entry_no atomically.
        let entry_no: i32 = sqlx::query_scalar(
            "UPDATE vaults SET next_entry_no = next_entry_no + 1 \
             WHERE vault_id = $1 AND work_session_id = $2 RETURNING next_entry_no - 1",
        )
        .bind(vault_id)
        .bind(account)
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?
        .ok_or(VaultError::NotFound)?;

        let seq: i64 = sqlx::query_scalar(
            "INSERT INTO vault_entries (vault_id, entry_no, version, kind, writer_id, content) \
             VALUES ($1, $2, 1, 'content', $3, $4) RETURNING seq",
        )
        .bind(vault_id)
        .bind(entry_no)
        .bind(writer_id)
        .bind(text)
        .fetch_one(&mut *tx)
        .await
        .map_err(db_err)?;

        tx.commit().await.map_err(db_err)?;
        Ok(WriteResult {
            entry_no,
            version: 1,
            seq,
        })
    }

    async fn override_entry(
        &self,
        account: &str,
        vault_id: &str,
        entry_no: i32,
        writer_id: &str,
        text: &str,
    ) -> Result<WriteResult, VaultError> {
        let mut tx = self.begin(None).await?;
        validate_encryption_content(&mut tx, account, [text], "", false).await?;
        let owns_vault: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM vaults WHERE vault_id = $1 AND work_session_id = $2)",
        )
        .bind(vault_id)
        .bind(account)
        .fetch_one(&mut *tx)
        .await
        .map_err(db_err)?;
        if !owns_vault {
            return Err(VaultError::NotFound);
        }
        let max_version: Option<i32> = sqlx::query_scalar(
            "SELECT MAX(version) FROM vault_entries WHERE vault_id = $1 AND entry_no = $2",
        )
        .bind(vault_id)
        .bind(entry_no)
        .fetch_one(&mut *tx)
        .await
        .map_err(db_err)?;
        let version = max_version.unwrap_or(0) + 1;

        let seq: i64 = sqlx::query_scalar(
            "INSERT INTO vault_entries (vault_id, entry_no, version, kind, writer_id, content) \
             VALUES ($1, $2, $3, 'content', $4, $5) RETURNING seq",
        )
        .bind(vault_id)
        .bind(entry_no)
        .bind(version)
        .bind(writer_id)
        .bind(text)
        .fetch_one(&mut *tx)
        .await
        .map_err(db_err)?;

        tx.commit().await.map_err(db_err)?;
        Ok(WriteResult {
            entry_no,
            version,
            seq,
        })
    }

    async fn set_summary(
        &self,
        account: &str,
        vault_id: &str,
        text: &str,
    ) -> Result<(), VaultError> {
        let mut tx = self.begin(None).await?;
        validate_encryption_content(&mut tx, account, [text], "", false).await?;
        let res = sqlx::query(
            "UPDATE vaults SET summary = $1 WHERE vault_id = $2 AND work_session_id = $3",
        )
            .bind(text)
            .bind(vault_id)
            .bind(account)
            .execute(&mut *tx)
            .await
            .map_err(db_err)?;
        if res.rows_affected() == 0 {
            return Err(VaultError::NotFound);
        }
        tx.commit().await.map_err(db_err)?;
        Ok(())
    }

    async fn get_meta(&self, vault_id: &str) -> Result<Option<VaultMeta>, VaultError> {
        let row: Option<(String, String, String, String, String)> = sqlx::query_as(
            "SELECT work_session_id, scope, host, project, repo FROM vaults WHERE vault_id = $1",
        )
        .bind(vault_id)
        .fetch_optional(&self.pool)
        .await
        .map_err(db_err)?;
        Ok(row.map(|(work_session_id, scope, host, project, repo)| VaultMeta {
            work_session_id,
            scope: Scope { scope, host, project, repo },
        }))
    }

    async fn encryption_counts(
        &self,
        account: &str,
        kid: Option<&str>,
    ) -> Result<EncryptionCounts, VaultError> {
        let mut conn = self.pool.acquire().await.map_err(db_err)?;
        postgres_encryption_counts(&mut conn, account, kid).await
    }

    async fn rewrite_encrypted_fields(
        &self,
        account: &str,
        vault_id: &str,
        summary: Option<&str>,
        repo: Option<&str>,
        entries: &[VaultRewriteEntry],
    ) -> Result<(), VaultError> {
        let mut tx = self.begin(None).await?;
        validate_encryption_content(
            &mut tx,
            account,
            summary.into_iter().chain(entries.iter().map(|entry| entry.content.as_str())),
            repo.unwrap_or_default(),
            true,
        )
        .await?;
        // The account's lock, held from here on, keeps `set_scope` out.
        let stored: Option<Scope> = sqlx::query_as(
            "SELECT scope, host, project, repo FROM vaults WHERE vault_id = $1 AND work_session_id = $2",
        )
        .bind(vault_id)
        .bind(account)
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?;
        check_repo(&stored.ok_or(VaultError::NotFound)?, repo)?;
        sqlx::query("UPDATE vaults SET summary = COALESCE($2, summary), repo = COALESCE($3, repo) WHERE vault_id = $1")
            .bind(vault_id)
            .bind(summary)
            .bind(repo)
            .execute(&mut *tx)
            .await
            .map_err(db_err)?;

        for rewrite in entries {
            let updated = sqlx::query(
                "UPDATE vault_entries SET content = $4 WHERE vault_id = $1 AND entry_no = $2 AND version = $3",
            )
            .bind(vault_id)
            .bind(rewrite.entry_no)
            .bind(rewrite.version)
            .bind(&rewrite.content)
            .execute(&mut *tx)
            .await
            .map_err(db_err)?;
            if updated.rows_affected() == 0 {
                return Err(VaultError::NotFound);
            }
        }
        tx.commit().await.map_err(db_err)?;
        Ok(())
    }
    async fn put_project_repos(
        &self,
        account: &str,
        repos_hash: &str,
        sealed: &str,
    ) -> Result<(), VaultError> {
        let mut tx = self.begin(None).await?;
        sqlx::query(
            "INSERT INTO project_repos (account_id, repos_hash, sealed) VALUES ($1, $2, $3) \
             ON CONFLICT (account_id, repos_hash) DO UPDATE SET sealed = EXCLUDED.sealed, updated_at = now()",
        )
        .bind(account)
        .bind(repos_hash)
        .bind(sealed)
        .execute(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(())
    }

    async fn get_project_repos(
        &self,
        account: &str,
        repos_hash: &str,
    ) -> Result<Option<String>, VaultError> {
        sqlx::query_scalar("SELECT sealed FROM project_repos WHERE account_id = $1 AND repos_hash = $2")
            .bind(account)
            .bind(repos_hash)
            .fetch_optional(&self.pool)
            .await
            .map_err(db_err)
    }

}

/// Row shape for sqlx FromRow mapping of vault_entries.
#[derive(sqlx::FromRow)]
struct VaultEntryRow {
    seq: i64,
    entry_no: i32,
    version: i32,
    kind: String,
    writer_id: String,
    content: String,
    created_at: DateTime<Utc>,
}

impl From<VaultEntryRow> for VaultEntry {
    fn from(r: VaultEntryRow) -> Self {
        VaultEntry {
            seq: r.seq,
            entry_no: r.entry_no,
            version: r.version,
            kind: r.kind,
            writer_id: r.writer_id,
            content: r.content,
            created_at: r.created_at,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn append_then_read_current_and_history() {
        let store = InMemoryVaultStore::new();
        let id = store.create_vault("ws-1", "client-a", &Scope::global(), "auth refactor").await.unwrap();

        let w1 = store.append("ws-1", &id, "client-a", "decided: JWT in cookie").await.unwrap();
        assert_eq!(w1.entry_no, 1);
        assert_eq!(w1.version, 1);

        // Override entry 1 → version 2.
        let w2 = store.override_entry("ws-1", &id, 1, "client-a", "JWT, 15m exp").await.unwrap();
        assert_eq!(w2.entry_no, 1);
        assert_eq!(w2.version, 2);

        // Current view: only v2.
        let current = store.read(&id, None, false).await.unwrap();
        assert_eq!(current.len(), 1);
        assert_eq!(current[0].version, 2);
        assert_eq!(current[0].content, "JWT, 15m exp");

        // History: both v1 and v2.
        let history = store.read(&id, None, true).await.unwrap();
        assert_eq!(history.len(), 2);
        assert_eq!(history[0].version, 1);
        assert_eq!(history[1].version, 2);
    }

    #[tokio::test]
    async fn since_filters_by_seq() {
        let store = InMemoryVaultStore::new();
        let id = store.create_vault("ws-1", "a", &Scope::global(), "").await.unwrap();
        let w1 = store.append("ws-1", &id, "a", "first").await.unwrap();
        let _w2 = store.append("ws-1", &id, "a", "second").await.unwrap();

        let after_first = store.read(&id, Some(w1.seq), true).await.unwrap();
        assert_eq!(after_first.len(), 1);
        assert_eq!(after_first[0].content, "second");
    }

    #[tokio::test]
    async fn list_readable_is_this_account_only() {
        let store = InMemoryVaultStore::new();
        store.create_vault("ws-1", "a", &Scope::global(), "vault one").await.unwrap();

        assert_eq!(store.list_readable("ws-1", &Reach::Manager).await.unwrap().len(), 1);
        assert_eq!(store.list_readable("ws-other", &Reach::Manager).await.unwrap().len(), 0);
    }

    #[tokio::test]
    async fn multiple_appends_increment_entry_no_and_seq() {
        let store = InMemoryVaultStore::new();
        let id = store.create_vault("ws-1", "a", &Scope::global(), "").await.unwrap();
        let w1 = store.append("ws-1", &id, "a", "one").await.unwrap();
        let w2 = store.append("ws-1", &id, "a", "two").await.unwrap();
        let w3 = store.append("ws-1", &id, "a", "three").await.unwrap();
        assert_eq!((w1.entry_no, w2.entry_no, w3.entry_no), (1, 2, 3));
        assert!(w1.seq < w2.seq && w2.seq < w3.seq);
        // All version 1 (distinct entries).
        assert_eq!((w1.version, w2.version, w3.version), (1, 1, 1));

        let current = store.read(&id, None, false).await.unwrap();
        assert_eq!(current.len(), 3);
    }

    #[tokio::test]
    async fn overrides_are_isolated_per_entry_no() {
        let store = InMemoryVaultStore::new();
        let id = store.create_vault("ws-1", "a", &Scope::global(), "").await.unwrap();
        store.append("ws-1", &id, "a", "e1v1").await.unwrap(); // entry 1
        store.append("ws-1", &id, "a", "e2v1").await.unwrap(); // entry 2
        let o1 = store.override_entry("ws-1", &id, 1, "a", "e1v2").await.unwrap();
        let o2 = store.override_entry("ws-1", &id, 1, "a", "e1v3").await.unwrap();
        assert_eq!(o1.version, 2);
        assert_eq!(o2.version, 3);

        let current = store.read(&id, None, false).await.unwrap();
        assert_eq!(current.len(), 2, "still two entries");
        // entry 1 shows v3, entry 2 untouched at v1.
        assert_eq!(current[0].entry_no, 1);
        assert_eq!(current[0].version, 3);
        assert_eq!(current[0].content, "e1v3");
        assert_eq!(current[1].entry_no, 2);
        assert_eq!(current[1].version, 1);
    }

    #[tokio::test]
    async fn override_unknown_entry_starts_at_version_1() {
        let store = InMemoryVaultStore::new();
        let id = store.create_vault("ws-1", "a", &Scope::global(), "").await.unwrap();
        // Override an entry_no that was never appended.
        let w = store.override_entry("ws-1", &id, 7, "a", "ghost").await.unwrap();
        assert_eq!(w.entry_no, 7);
        assert_eq!(w.version, 1);
    }

    #[tokio::test]
    async fn operations_on_missing_vault_return_not_found() {
        let store = InMemoryVaultStore::new();
        assert!(matches!(store.read("nope", None, false).await, Err(VaultError::NotFound)));
        assert!(matches!(store.append("ws-1", "nope", "a", "x").await, Err(VaultError::NotFound)));
        assert!(matches!(store.override_entry("ws-1", "nope", 1, "a", "x").await, Err(VaultError::NotFound)));
        assert!(matches!(store.set_summary("ws-1", "nope", "x").await, Err(VaultError::NotFound)));
        assert!(store.get_meta("nope").await.unwrap().is_none());
    }

    #[tokio::test]
    async fn vaults_are_isolated_from_each_other() {
        let store = InMemoryVaultStore::new();
        let a = store.create_vault("ws-1", "x", &Scope::global(), "A").await.unwrap();
        let b = store.create_vault("ws-1", "x", &Scope::global(), "B").await.unwrap();
        assert_ne!(a, b);
        store.append("ws-1", &a, "x", "in-a").await.unwrap();

        let a_entries = store.read(&a, None, true).await.unwrap();
        let b_entries = store.read(&b, None, true).await.unwrap();
        assert_eq!(a_entries.len(), 1);
        assert_eq!(b_entries.len(), 0, "write to A must not leak into B");
    }

    #[tokio::test]
    async fn set_summary_updates_list_view() {
        let store = InMemoryVaultStore::new();
        let id = store.create_vault("ws-1", "a", &Scope::global(), "old").await.unwrap();
        store.set_summary("ws-1", &id, "new").await.unwrap();
        let items = store.list_readable("ws-1", &Reach::Manager).await.unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].summary, "new");
    }

    #[test]
    fn vault_id_is_prefixed_and_unique() {
        let a = generate_vault_id();
        let b = generate_vault_id();
        assert!(a.starts_with("v-"));
        assert_eq!(a.len(), 10, "v- + 8 chars");
        assert_ne!(a, b);
    }
}

#[cfg(test)]
mod scope_tests {
    use super::*;

    /// A vault is listed to the callers its scope reaches, and a scope move
    /// keeps its id, entries and history.
    #[tokio::test]
    async fn a_vault_is_listed_by_its_scope_and_keeps_its_entries_when_moved() {
        let store = InMemoryVaultStore::new();
        let global = store.create_vault("acct", "host-1", &Scope::global(), "g").await.unwrap();
        let own = store.create_vault("acct", "host-1", &Scope::host("host-1"), "h").await.unwrap();
        store.append("acct", &own, "host-1", "first").await.unwrap();
        store.override_entry("acct", &own, 1, "host-1", "second").await.unwrap();

        let listed = |reach: Reach| {
            let store = store.clone();
            async move {
                let mut ids: Vec<String> =
                    store.list_readable("acct", &reach).await.unwrap().into_iter().map(|v| v.vault_id).collect();
                ids.sort();
                ids
            }
        };
        let mut both = vec![global.clone(), own.clone()];
        both.sort();
        assert_eq!(listed(Reach::Manager).await, both);
        assert_eq!(listed(Reach::of_host("host-1", &[])).await, both);
        assert_eq!(listed(Reach::of_host("host-2", &[])).await, vec![global.clone()]);
        let item = store.list_readable("acct", &Reach::Manager).await.unwrap().into_iter().find(|v| v.vault_id == own).unwrap();
        assert_eq!(
            serde_json::to_value(&item).unwrap(),
            serde_json::json!({"vault_id": own, "summary": "h", "scope": "host", "host": "host-1", "project": "", "repo": "",
                "entries": 1, "last_writer": "host-1", "last_written_at": item.last_written_at.unwrap()})
        );

        store.set_scope("acct", &own, &Scope::host("host-2")).await.unwrap();
        assert_eq!(store.get_meta(&own).await.unwrap().unwrap().scope, Scope::host("host-2"));
        assert_eq!(listed(Reach::of_host("host-1", &[])).await, vec![global.clone()]);
        let history = store.read(&own, None, true).await.unwrap();
        assert_eq!(history.iter().map(|e| (e.entry_no, e.version, e.content.as_str())).collect::<Vec<_>>(), [(1, 1, "first"), (1, 2, "second")]);

        // Another account's vault, or one that doesn't exist, isn't moved.
        assert!(matches!(store.set_scope("other", &own, &Scope::global()).await, Err(VaultError::NotFound)));
        assert!(matches!(store.set_scope("acct", "v-none", &Scope::global()).await, Err(VaultError::NotFound)));

        assert!(matches!(store.delete_vault("other", &own).await, Err(VaultError::NotFound)));
        store.delete_vault("acct", &own).await.unwrap();
        assert!(matches!(store.delete_vault("acct", &own).await, Err(VaultError::NotFound)));
        assert_eq!(listed(Reach::Manager).await, vec![global]);
        assert!(matches!(store.read(&own, None, true).await, Err(VaultError::NotFound)));
    }
}

#[cfg(test)]
mod key_change_tests {
    use super::*;
    use crate::test_database::TestDatabase;

    const OLD: &str = "0123abcd";
    const NEW: &str = "4567cdef";

    fn sealed(kid: &str, text: &str) -> String {
        use base64::Engine;
        format!("e1.{kid}.{}", base64::engine::general_purpose::STANDARD.encode(format!("{text:>40}")))
    }

    fn hashed(kid: &str, marker: char) -> String {
        format!("h1.{kid}.{}", marker.to_string().repeat(64))
    }

    /// The change to `kid` runs. The memory store holds no mode.
    async fn enabling(pool: Option<&sqlx::PgPool>, kid: &str) {
        let Some(pool) = pool else { return };
        sqlx::query(
            "INSERT INTO data_account_encryption (data_account, mode, kid, updated_at) VALUES ('acct', 'enabling', $1, 1) \
             ON CONFLICT (data_account) DO UPDATE SET kid = EXCLUDED.kid",
        )
        .bind(kid)
        .execute(pool)
        .await
        .unwrap();
    }

    fn entry(entry_no: i32, version: i32, text: &str) -> VaultRewriteEntry {
        VaultRewriteEntry { entry_no, version, content: sealed(NEW, text) }
    }

    async fn entries_sealed_again_keep_their_order(s: &dyn VaultStore, pool: Option<&sqlx::PgPool>) {
        enabling(pool, OLD).await;
        let id = s.create_vault("acct", "host-1", &Scope::global(), &sealed(OLD, "notes")).await.unwrap();
        s.append("acct", &id, "host-1", &sealed(OLD, "one")).await.unwrap();
        s.append("acct", &id, "host-2", &sealed(OLD, "two")).await.unwrap();
        s.override_entry("acct", &id, 1, "host-3", &sealed(OLD, "one again")).await.unwrap();
        let before = s.read(&id, None, true).await.unwrap();

        // In two calls, the last version first.
        enabling(pool, NEW).await;
        let (last, first) = ([entry(1, 2, "one again")], [entry(2, 1, "two"), entry(1, 1, "one")]);
        s.rewrite_encrypted_fields("acct", &id, Some(&sealed(NEW, "notes")), None, &last).await.unwrap();
        s.rewrite_encrypted_fields("acct", &id, None, None, &first).await.unwrap();

        let after = s.read(&id, None, true).await.unwrap();
        assert_eq!(after.iter().map(|e| e.seq).collect::<Vec<_>>(), before.iter().map(|e| e.seq).collect::<Vec<_>>());
        let rows: Vec<_> = after.iter().map(|e| (e.entry_no, e.version, e.content.clone())).collect();
        assert_eq!(rows, [(1, 1, sealed(NEW, "one")), (2, 1, sealed(NEW, "two")), (1, 2, sealed(NEW, "one again"))]);
        let item = &s.list_readable("acct", &Reach::Manager).await.unwrap()[0];
        assert_eq!(item.last_writer.as_deref(), Some("host-3"));
    }

    async fn a_vault_moved_since_it_was_read_keeps_its_repo(s: &dyn VaultStore, pool: Option<&sqlx::PgPool>) {
        enabling(pool, OLD).await;
        let id = s.create_vault("acct", "host-1", &Scope::repo(&hashed(OLD, 'a')), &sealed(OLD, "notes")).await.unwrap();
        s.append("acct", &id, "host-1", &sealed(OLD, "one")).await.unwrap();
        enabling(pool, NEW).await;
        let (summary, one) = (sealed(NEW, "notes"), [entry(1, 1, "one")]);
        let rewrite = |marker: char| {
            let (repo, id, summary, one) = (hashed(NEW, marker), &id, &summary, &one);
            async move { s.rewrite_encrypted_fields("acct", id, Some(summary), Some(&repo), one).await }
        };

        for moved in [Scope::repo(&hashed(NEW, 'b')), Scope::global()] {
            s.set_scope("acct", &id, &moved).await.unwrap();
            assert!(matches!(rewrite('a').await, Err(VaultError::RepoChanged)), "{moved:?}");
            let item = &s.list_readable("acct", &Reach::Manager).await.unwrap()[0];
            assert_eq!((&item.scope, &item.summary), (&moved, &sealed(OLD, "notes")));
            assert_eq!(s.read(&id, None, true).await.unwrap()[0].content, sealed(OLD, "one"));
        }
        // Read again, it is sealed with the repo it is in, in as many calls as it takes.
        s.set_scope("acct", &id, &Scope::repo(&hashed(NEW, 'b'))).await.unwrap();
        rewrite('b').await.unwrap();
        rewrite('b').await.unwrap();
        let counts = s.encryption_counts("acct", Some(NEW)).await.unwrap();
        assert_eq!((counts.ciphertext, counts.plaintext, counts.obsolete), (3, 0, 0));
    }

    #[tokio::test]
    async fn memory_entries_sealed_again_keep_their_order() {
        entries_sealed_again_keep_their_order(&InMemoryVaultStore::new(), None).await;
    }

    #[tokio::test]
    async fn memory_a_vault_moved_since_it_was_read_keeps_its_repo() {
        a_vault_moved_since_it_was_read_keeps_its_repo(&InMemoryVaultStore::new(), None).await;
    }

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_entries_sealed_again_keep_their_order() {
        let database = TestDatabase::migrated("KNOWLEDGE_TEST_DATABASE_URL", 2).await;
        let store = PgVaultStore::new(database.pool.clone());
        entries_sealed_again_keep_their_order(&store, Some(&database.pool)).await;
        database.cleanup().await;
    }

    #[tokio::test]
    #[ignore = "requires isolated Postgres"]
    async fn postgres_a_vault_moved_since_it_was_read_keeps_its_repo() {
        let database = TestDatabase::migrated("KNOWLEDGE_TEST_DATABASE_URL", 2).await;
        let store = PgVaultStore::new(database.pool.clone());
        a_vault_moved_since_it_was_read_keeps_its_repo(&store, Some(&database.pool)).await;
        database.cleanup().await;
    }
}
