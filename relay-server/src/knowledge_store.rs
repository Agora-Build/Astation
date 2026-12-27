//! Account-scoped storage for Atem Memory: memories + versioned skills.
//!
//! The account is the caller's data account (`RowsCaller.account`). Every read
//! and write is limited to it. Callers run the secret checks before calling in;
//! the store never inspects `content` or skill `files` (files are an opaque JSON
//! object of base64 strings, passed through untouched).
//!
//! Mirrors `vault_store.rs`: one trait, an in-memory implementation for tests
//! and DB-less runs, and a Postgres implementation (migration 0002_knowledge).

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use std::sync::Arc;
use tokio::sync::Mutex;

use crate::encryption::{
    classify_envelope, classify_hash, valid_envelope, valid_hash, EncryptionCounts,
};
use crate::scopes::{sent_sql, Judged, Reach, Scope, Stale, NOT_CURRENT};

/// Max rows returned by one pull, regardless of the requested limit.
pub const PULL_LIMIT_CAP: i64 = 500;

/// One memory. Also the wire `Memory`. The client's `seq`, `deleted`,
/// `deleted_at`, `invalid_at` and `superseded_by` are ignored on input
/// (`valid_at` is kept). `deleted` is derived from `deleted_at` (Postgres
/// computes it in `MEMORY_COLS`) and stays on the wire for older atems.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, sqlx::FromRow)]
pub struct MemoryRow {
    pub id: String,
    /// The four scope fields, flat in the row.
    #[serde(flatten)]
    #[sqlx(flatten)]
    pub scope: Scope,
    pub content: String,
    pub content_hash: String,
    pub confidence: String,
    pub source_agent: String,
    pub source_machine: String,
    pub created_at: i64,
    #[serde(default)]
    pub deleted: bool,
    /// When it was deleted (unix seconds); `None` = not deleted.
    #[serde(default)]
    pub deleted_at: Option<i64>,
    /// When the fact became true; `None` = `created_at`.
    #[serde(default)]
    pub valid_at: Option<i64>,
    /// When it stopped being true; `None` = still valid. Final once set.
    #[serde(default)]
    pub invalid_at: Option<i64>,
    /// The memory that replaced it, if any.
    #[serde(default)]
    pub superseded_by: Option<String>,
    #[serde(default)]
    pub seq: i64,
}

/// One skill version. Also the wire `Skill`. `files` is `{relpath: base64}`,
/// kept as raw JSON. A push preserves the client's sealed `version`; the
/// store assigns `seq` and ignores the client's `deleted` flag.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SkillRow {
    /// The four scope fields, flat in the row. With `name` they name the skill.
    #[serde(flatten)]
    pub scope: Scope,
    pub name: String,
    pub version: i64,
    pub files: serde_json::Value,
    pub content_hash: String,
    pub source_agent: String,
    pub source_machine: String,
    pub created_at: i64,
    #[serde(default)]
    pub deleted: bool,
    /// Set by `purge`: this version's files were erased. Not on the wire.
    #[serde(skip)]
    pub purged: bool,
    #[serde(default)]
    pub seq: i64,
}

/// Result of `add_memory`. `id` is the id that was submitted; `canonical_id`
/// is set when the memory was deduplicated onto an existing live row (and then
/// `seq` is that row's seq).
#[derive(Debug, Clone, PartialEq)]
pub struct MemoryAddOutcome {
    pub id: String,
    pub canonical_id: Option<String>,
    pub seq: i64,
    /// The scope of the row that holds the id. One stored before keeps its own,
    /// which the caller may not be sent.
    pub scope: Scope,
}

/// Result of `push_skill` / `delete_skill`.
#[derive(Debug, Clone, PartialEq)]
pub struct SkillPushOutcome {
    pub version: i64,
    pub seq: i64,
    pub superseded_concurrent: bool,
}

/// One entry of a skill's history (`GET /api/skills/versions`). No files.
#[derive(Debug, Clone, PartialEq, Serialize, sqlx::FromRow)]
pub struct SkillVersionInfo {
    pub version: i64,
    pub created_at: i64,
    pub source_agent: String,
    pub source_machine: String,
    pub file_count: i64,
    pub deleted: bool,
    pub purged: bool,
}

#[derive(Debug)]
pub enum KnowledgeError {
    /// The memory id exists under a different account.
    IdConflict,
    EncryptionConflict,
    InvalidSkillVersion,
    VersionConflict { current_version: i64 },
    /// The device list stopped naming the caller after it was judged (`Judged::hold`).
    NotCurrent,
    /// A new row's host or project stopped being live after the caller was judged.
    OutOfScope,
    Db(String),
}

impl std::fmt::Display for KnowledgeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            KnowledgeError::IdConflict => write!(f, "id conflict"),
            KnowledgeError::EncryptionConflict => {
                write!(f, "content does not match the account encryption mode")
            }
            KnowledgeError::InvalidSkillVersion => write!(f, "invalid skill version"),
            KnowledgeError::VersionConflict { .. } => write!(f, "version_conflict"),
            KnowledgeError::NotCurrent => write!(f, "{NOT_CURRENT}"),
            KnowledgeError::OutOfScope => write!(f, "out of scope"),
            KnowledgeError::Db(s) => write!(f, "database error: {}", s),
        }
    }
}

fn clamp_limit(limit: i64) -> i64 {
    limit.clamp(0, PULL_LIMIT_CAP)
}

fn now_secs() -> i64 {
    chrono::Utc::now().timestamp()
}

/// Storage abstraction for memories and skills.
#[async_trait]
pub trait KnowledgeStore: Send + Sync {
    fn backend_name(&self) -> &'static str;

    /// Verify that the backing store can serve requests.
    async fn health_check(&self) -> Result<(), KnowledgeError>;

    /// This store for one judged caller's writes: each first takes the device
    /// list's lock and judges the caller again (`Judged::hold`). `None`: a store
    /// with no device list in its database.
    fn held(&self, _writer: &Judged) -> Option<Arc<dyn KnowledgeStore>> {
        None
    }

    /// Idempotent by id; dedups onto a valid, undeleted row with the same
    /// `(account, scope fields, content_hash)`; else inserts
    /// (keeping the client's `valid_at`).
    async fn add_memory(
        &self,
        account: &str,
        m: MemoryRow,
    ) -> Result<MemoryAddOutcome, KnowledgeError>;

    /// Blank + tombstone the memory (`deleted_at`, first deletion time kept),
    /// returning its new seq. Unknown id, or an id owned by another account →
    /// `Ok(0)` (no change, no existence oracle). So is a row `reach` isn't
    /// sent, here and in `invalidate_memory` and `rewrite_memory_fields`.
    async fn delete_memory(&self, account: &str, reach: &Reach, id: &str) -> Result<i64, KnowledgeError>;

    /// Mark a valid memory invalid (never touches `content`), returning its
    /// new seq. Final: an id that is already invalid, deleted, unknown, or
    /// owned by another account → `Ok(0)`, no change.
    async fn invalidate_memory(
        &self,
        account: &str,
        reach: &Reach,
        id: &str,
        invalid_at: i64,
        superseded_by: Option<&str>,
    ) -> Result<i64, KnowledgeError>;

    /// Rows with `seq > since` that `reach` is sent, ascending, at most
    /// `min(limit, 500)`: the others are left out before the limit applies.
    /// Includes tombstones.
    async fn pull_memories(
        &self,
        account: &str,
        reach: &Reach,
        since: i64,
        limit: i64,
    ) -> Result<Vec<MemoryRow>, KnowledgeError>;

    /// Atomically append the exact sealed version, requiring `base_version`
    /// to match the current maximum and `s.version == base_version + 1`.
    /// A stale/replayed push is a conflict, never renumbered or duplicated.
    async fn push_skill(
        &self,
        account: &str,
        s: SkillRow,
        base_version: i64,
    ) -> Result<SkillPushOutcome, KnowledgeError>;

    /// Append a tombstone version. Unknown skill → `version: 0, seq: 0`, nothing appended.
    async fn delete_skill(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
    ) -> Result<SkillPushOutcome, KnowledgeError>;

    /// Blank the chosen versions (all when `None`), each with a new seq.
    /// Returns the number of rows purged.
    async fn purge_skill(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
        versions: Option<Vec<i64>>,
    ) -> Result<u64, KnowledgeError>;

    /// Every version of one skill, newest first, without files. An unknown
    /// skill (or another account's) -> empty.
    async fn skill_versions(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
    ) -> Result<Vec<SkillVersionInfo>, KnowledgeError>;

    /// One version with its files; `None` when it doesn't exist (or is
    /// another account's).
    async fn skill_version(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
        version: i64,
    ) -> Result<Option<SkillRow>, KnowledgeError>;

    /// As `pull_memories`.
    async fn pull_skills(
        &self,
        account: &str,
        reach: &Reach,
        since: i64,
        limit: i64,
    ) -> Result<Vec<SkillRow>, KnowledgeError>;

    /// Move all knowledge from `sources` into `target`, assigning fresh
    /// sequence numbers so every connected Atem observes the merged data.
    /// Production performs this inside the account-store transaction; this
    /// hook keeps the DB-less in-memory server behavior equivalent.
    async fn merge_accounts(
        &self,
        _sources: &[String],
        _target: &str,
        _preferred_source: &str,
    ) -> Result<(), KnowledgeError> {
        Err(KnowledgeError::Db(
            "account merge must be coordinated by the durable account store".to_string(),
        ))
    }

    async fn encryption_counts(
        &self,
        account: &str,
        kid: Option<&str>,
    ) -> Result<EncryptionCounts, KnowledgeError>;

    /// `repo` is the row's new keyed hash: set exactly when its scope is `repo`.
    /// A live row that another one already equals under the new key becomes a
    /// tombstone, as a duplicate does in an account merge. A tombstone only takes `repo`.
    async fn rewrite_memory_fields(
        &self,
        account: &str,
        reach: &Reach,
        id: &str,
        repo: &str,
        content: &str,
        content_hash: &str,
    ) -> Result<i64, KnowledgeError>;

    /// `scope` names the stored skill (its `repo` the stored hash); `repo` is the new one.
    /// When the skill already has this version under the new hash, that one stays and the
    /// older row is dropped. A deleted or purged version only takes `repo`.
    #[allow(clippy::too_many_arguments)]
    async fn rewrite_skill_fields(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
        version: i64,
        repo: &str,
        files: serde_json::Value,
        content_hash: &str,
    ) -> Result<i64, KnowledgeError>;
}

// ─────────────────────────── In-memory implementation ───────────────────────────

#[derive(Default)]
struct KnowledgeState {
    seq: i64,
    /// (account, row)
    memories: Vec<(String, MemoryRow)>,
    /// (account, row)
    skills: Vec<(String, SkillRow)>,
}

impl KnowledgeState {
    fn next_seq(&mut self) -> i64 {
        self.seq += 1;
        self.seq
    }
}

/// In-memory knowledge store for tests and DB-less runs. A single mutex guards
/// all state so seq allocation and each write are atomic together.
#[derive(Clone, Default)]
pub struct InMemoryKnowledgeStore {
    state: Arc<Mutex<KnowledgeState>>,
}

impl InMemoryKnowledgeStore {
    pub fn new() -> Self {
        Self::default()
    }
}

const MAX_SKILL_VERSION: i64 = 9_007_199_254_740_991;

fn checked_skill_version(version: i64, base: i64, current: i64) -> Result<i64, KnowledgeError> {
    if !(0..MAX_SKILL_VERSION).contains(&base) || version != base + 1 || current > MAX_SKILL_VERSION {
        return Err(KnowledgeError::InvalidSkillVersion);
    }
    if base != current {
        return Err(KnowledgeError::VersionConflict { current_version: current });
    }
    Ok(version)
}

fn skill_key_matches(acct: &str, s: &SkillRow, account: &str, scope: &Scope, name: &str) -> bool {
    acct == account && s.scope == *scope && s.name == name
}

#[async_trait]
impl KnowledgeStore for InMemoryKnowledgeStore {
    fn backend_name(&self) -> &'static str {
        "memory"
    }

    async fn health_check(&self) -> Result<(), KnowledgeError> {
        Ok(())
    }

    async fn add_memory(
        &self,
        account: &str,
        m: MemoryRow,
    ) -> Result<MemoryAddOutcome, KnowledgeError> {
        let mut st = self.state.lock().await;
        if let Some((acct, row)) = st.memories.iter().find(|(_, r)| r.id == m.id) {
            if acct != account {
                return Err(KnowledgeError::IdConflict);
            }
            return Ok(MemoryAddOutcome {
                id: row.id.clone(),
                canonical_id: None,
                seq: row.seq,
                scope: row.scope.clone(),
            });
        }
        if let Some((_, row)) = st.memories.iter().find(|(acct, r)| {
            acct == account
                && r.deleted_at.is_none()
                && r.invalid_at.is_none()
                && r.scope == m.scope
                && r.content_hash == m.content_hash
        }) {
            return Ok(MemoryAddOutcome {
                id: m.id,
                canonical_id: Some(row.id.clone()),
                seq: row.seq,
                scope: m.scope,
            });
        }
        let seq = st.next_seq();
        let (id, scope) = (m.id.clone(), m.scope.clone());
        st.memories.push((
            account.to_string(),
            MemoryRow {
                deleted: false,
                deleted_at: None,
                invalid_at: None,
                superseded_by: None,
                seq,
                ..m
            },
        ));
        Ok(MemoryAddOutcome {
            id,
            canonical_id: None,
            seq,
            scope,
        })
    }

    async fn delete_memory(&self, account: &str, reach: &Reach, id: &str) -> Result<i64, KnowledgeError> {
        let mut st = self.state.lock().await;
        // An id owned by another account is treated exactly like an unknown id.
        let idx = match st
            .memories
            .iter()
            .position(|(acct, r)| acct == account && r.id == id && reach.sent(&r.scope))
        {
            None => return Ok(0),
            Some(i) => i,
        };
        let now = now_secs();
        let seq = st.next_seq();
        let row = &mut st.memories[idx].1;
        row.content.clear();
        row.content_hash.clear();
        row.deleted = true;
        row.deleted_at.get_or_insert(now);
        row.seq = seq;
        Ok(seq)
    }

    async fn invalidate_memory(
        &self,
        account: &str,
        reach: &Reach,
        id: &str,
        invalid_at: i64,
        superseded_by: Option<&str>,
    ) -> Result<i64, KnowledgeError> {
        let mut st = self.state.lock().await;
        let idx = match st.memories.iter().position(|(acct, r)| {
            acct == account
                && r.id == id
                && r.deleted_at.is_none()
                && r.invalid_at.is_none()
                && reach.sent(&r.scope)
        }) {
            None => return Ok(0),
            Some(i) => i,
        };
        let seq = st.next_seq();
        let row = &mut st.memories[idx].1;
        row.invalid_at = Some(invalid_at);
        row.superseded_by = superseded_by.map(str::to_string);
        row.seq = seq;
        Ok(seq)
    }

    async fn pull_memories(
        &self,
        account: &str,
        reach: &Reach,
        since: i64,
        limit: i64,
    ) -> Result<Vec<MemoryRow>, KnowledgeError> {
        let st = self.state.lock().await;
        let mut rows: Vec<MemoryRow> = st
            .memories
            .iter()
            .filter(|(acct, r)| acct == account && r.seq > since && reach.sent(&r.scope))
            .map(|(_, r)| r.clone())
            .collect();
        rows.sort_by_key(|r| r.seq);
        rows.truncate(clamp_limit(limit) as usize);
        Ok(rows)
    }

    async fn push_skill(
        &self,
        account: &str,
        s: SkillRow,
        base_version: i64,
    ) -> Result<SkillPushOutcome, KnowledgeError> {
        let mut st = self.state.lock().await;
        let mut cur = 0;
        for (acct, r) in &st.skills {
            if skill_key_matches(acct, r, account, &s.scope, &s.name) {
                cur = cur.max(r.version);
            }
        }
        let version = checked_skill_version(s.version, base_version, cur)?;
        let seq = st.next_seq();
        st.skills.push((
            account.to_string(),
            SkillRow {
                version,
                deleted: false,
                purged: false,
                seq,
                ..s
            },
        ));
        Ok(SkillPushOutcome {
            version,
            seq,
            superseded_concurrent: false,
        })
    }

    async fn delete_skill(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
    ) -> Result<SkillPushOutcome, KnowledgeError> {
        let mut st = self.state.lock().await;
        let latest = st
            .skills
            .iter()
            .filter(|(acct, r)| skill_key_matches(acct, r, account, scope, name))
            .map(|(_, r)| r)
            .max_by_key(|r| r.version)
            .cloned();
        let latest = match latest {
            None => {
                return Ok(SkillPushOutcome {
                    version: 0,
                    seq: 0,
                    superseded_concurrent: false,
                })
            }
            Some(r) => r,
        };
        let version = latest.version + 1;
        let seq = st.next_seq();
        st.skills.push((
            account.to_string(),
            SkillRow {
                scope: scope.clone(),
                name: name.to_string(),
                version,
                files: serde_json::json!({}),
                content_hash: String::new(),
                source_agent: latest.source_agent,
                source_machine: latest.source_machine,
                created_at: now_secs(),
                deleted: true,
                purged: false,
                seq,
            },
        ));
        Ok(SkillPushOutcome {
            version,
            seq,
            superseded_concurrent: false,
        })
    }

    async fn purge_skill(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
        versions: Option<Vec<i64>>,
    ) -> Result<u64, KnowledgeError> {
        let mut st = self.state.lock().await;
        let mut idxs: Vec<usize> = st
            .skills
            .iter()
            .enumerate()
            .filter(|(_, (acct, r))| {
                skill_key_matches(acct, r, account, scope, name)
                    && versions.as_ref().is_none_or(|v| v.contains(&r.version))
            })
            .map(|(i, _)| i)
            .collect();
        idxs.sort_by_key(|&i| st.skills[i].1.version);
        for &i in &idxs {
            let seq = st.next_seq();
            let row = &mut st.skills[i].1;
            row.files = serde_json::json!({});
            row.content_hash.clear();
            row.deleted = true;
            row.purged = true;
            row.seq = seq;
        }
        Ok(idxs.len() as u64)
    }

    async fn skill_versions(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
    ) -> Result<Vec<SkillVersionInfo>, KnowledgeError> {
        let st = self.state.lock().await;
        let mut out: Vec<SkillVersionInfo> = st
            .skills
            .iter()
            .filter(|(acct, r)| skill_key_matches(acct, r, account, scope, name))
            .map(|(_, r)| SkillVersionInfo {
                version: r.version,
                created_at: r.created_at,
                source_agent: r.source_agent.clone(),
                source_machine: r.source_machine.clone(),
                file_count: r.files.as_object().map_or(0, |o| o.len() as i64),
                deleted: r.deleted,
                purged: r.purged,
            })
            .collect();
        out.sort_by(|a, b| b.version.cmp(&a.version));
        Ok(out)
    }

    async fn skill_version(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
        version: i64,
    ) -> Result<Option<SkillRow>, KnowledgeError> {
        let st = self.state.lock().await;
        Ok(st
            .skills
            .iter()
            .find(|(acct, r)| {
                skill_key_matches(acct, r, account, scope, name) && r.version == version
            })
            .map(|(_, r)| r.clone()))
    }

    async fn pull_skills(
        &self,
        account: &str,
        reach: &Reach,
        since: i64,
        limit: i64,
    ) -> Result<Vec<SkillRow>, KnowledgeError> {
        let st = self.state.lock().await;
        let mut rows: Vec<SkillRow> = st
            .skills
            .iter()
            .filter(|(acct, r)| acct == account && r.seq > since && reach.sent(&r.scope))
            .map(|(_, r)| r.clone())
            .collect();
        rows.sort_by_key(|r| r.seq);
        rows.truncate(clamp_limit(limit) as usize);
        Ok(rows)
    }

    async fn merge_accounts(
        &self,
        sources: &[String],
        target: &str,
        preferred_source: &str,
    ) -> Result<(), KnowledgeError> {
        let source_set: std::collections::HashSet<&str> =
            sources.iter().map(String::as_str).collect();
        let mut st = self.state.lock().await;

        // Keep one live copy of a duplicate fact and turn the rest into
        // tombstones, so clients that knew the duplicate ids also converge.
        let mut memory_indexes: Vec<usize> = st
            .memories
            .iter()
            .enumerate()
            .filter(|(_, (account, _))| source_set.contains(account.as_str()))
            .map(|(index, _)| index)
            .collect();
        memory_indexes.sort_by(|left, right| {
            let (_, a) = &st.memories[*left];
            let (_, b) = &st.memories[*right];
            (&a.scope, &a.content_hash, a.created_at, &a.id).cmp(&(
                &b.scope,
                &b.content_hash,
                b.created_at,
                &b.id,
            ))
        });
        let mut live_keys = std::collections::HashSet::new();
        for index in memory_indexes {
            let duplicate = {
                let row = &st.memories[index].1;
                row.deleted_at.is_none()
                    && row.invalid_at.is_none()
                    && !live_keys.insert((row.scope.clone(), row.content_hash.clone()))
            };
            let seq = st.next_seq();
            let (account, row) = &mut st.memories[index];
            *account = target.to_string();
            if duplicate {
                row.content.clear();
                row.content_hash.clear();
                row.deleted = true;
                row.deleted_at = Some(now_secs());
            }
            row.seq = seq;
        }

        // Histories with the same key are concatenated deterministically.
        let mut skill_indexes: Vec<usize> = st
            .skills
            .iter()
            .enumerate()
            .filter(|(_, (account, _))| source_set.contains(account.as_str()))
            .map(|(index, _)| index)
            .collect();
        skill_indexes.sort_by(|left, right| {
            let (aa, a) = &st.skills[*left];
            let (ba, b) = &st.skills[*right];
            (
                &a.scope,
                &a.name,
                if aa == preferred_source { 0 } else { 1 },
                a.version,
                a.created_at,
            )
                .cmp(&(
                    &b.scope,
                    &b.name,
                    if ba == preferred_source { 0 } else { 1 },
                    b.version,
                    b.created_at,
                ))
        });
        let mut versions: std::collections::HashMap<(Scope, String), i64> =
            std::collections::HashMap::new();
        for index in skill_indexes {
            let key = {
                let row = &st.skills[index].1;
                (row.scope.clone(), row.name.clone())
            };
            let version = versions.entry(key).or_insert(0);
            *version += 1;
            let assigned_version = *version;
            let seq = st.next_seq();
            let (account, row) = &mut st.skills[index];
            *account = target.to_string();
            row.version = assigned_version;
            row.seq = seq;
        }
        Ok(())
    }

    async fn encryption_counts(
        &self,
        account: &str,
        kid: Option<&str>,
    ) -> Result<EncryptionCounts, KnowledgeError> {
        use base64::Engine;
        let st = self.state.lock().await;
        let mut counts = EncryptionCounts::default();
        for (owner, row) in &st.memories {
            if owner != account {
                continue;
            }
            counts.add(classify_envelope(&row.content, kid));
            counts.add(classify_hash(&row.scope.repo, kid));
            counts.add(classify_hash(&row.content_hash, kid));
        }
        for (owner, row) in &st.skills {
            if owner != account {
                continue;
            }
            counts.add(classify_hash(&row.scope.repo, kid));
            counts.add(classify_hash(&row.content_hash, kid));
            if let Some(files) = row.files.as_object() {
                for (path, encoded) in files {
                    counts.add(classify_envelope(path, kid));
                    let value = encoded
                        .as_str()
                        .and_then(|value| base64::engine::general_purpose::STANDARD.decode(value).ok())
                        .and_then(|bytes| String::from_utf8(bytes).ok());
                    match value {
                        Some(value) => counts.add(classify_envelope(&value, kid)),
                        None => counts.plaintext += 1,
                    }
                }
            }
        }
        Ok(counts)
    }

    async fn rewrite_memory_fields(
        &self,
        account: &str,
        reach: &Reach,
        id: &str,
        repo: &str,
        content: &str,
        content_hash: &str,
    ) -> Result<i64, KnowledgeError> {
        let mut st = self.state.lock().await;
        let Some(index) = st.memories.iter().position(|(owner, row)| {
            owner == account
                && row.id == id
                && reach.sent(&row.scope)
                && (row.scope.scope == "repo") != repo.is_empty()
        }) else {
            return Ok(0);
        };
        let live = |row: &MemoryRow| row.deleted_at.is_none() && row.invalid_at.is_none();
        let old = &st.memories[index].1;
        let scope = Scope { repo: repo.to_string(), ..old.scope.clone() };
        let duplicate = live(old)
            && st.memories.iter().enumerate().any(|(other, (owner, row))| {
                other != index
                    && owner == account
                    && live(row)
                    && row.scope == scope
                    && row.content_hash == content_hash
            });
        let seq = st.next_seq();
        let row = &mut st.memories[index].1;
        row.scope = scope;
        if duplicate {
            row.content.clear();
            row.content_hash.clear();
            row.deleted = true;
            row.deleted_at = Some(now_secs());
        } else if !row.deleted {
            row.content = content.to_string();
            row.content_hash = content_hash.to_string();
        }
        row.seq = seq;
        Ok(seq)
    }

    async fn rewrite_skill_fields(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
        version: i64,
        repo: &str,
        files: serde_json::Value,
        content_hash: &str,
    ) -> Result<i64, KnowledgeError> {
        let mut st = self.state.lock().await;
        let Some(index) = st.skills.iter().position(|(owner, row)| {
            skill_key_matches(owner, row, account, scope, name) && row.version == version
        }) else {
            return Ok(0);
        };
        let moved = Scope { repo: repo.to_string(), ..scope.clone() };
        if moved != *scope {
            let held = st.skills.iter().find(|(owner, row)| {
                skill_key_matches(owner, row, account, &moved, name) && row.version == version
            });
            if let Some(seq) = held.map(|(_, row)| row.seq) {
                st.skills.remove(index);
                return Ok(seq);
            }
        }
        let seq = st.next_seq();
        let row = &mut st.skills[index].1;
        row.scope.repo = repo.to_string();
        if !row.deleted {
            row.files = files;
            row.content_hash = content_hash.to_string();
        }
        row.seq = seq;
        Ok(seq)
    }
}

// ─────────────────────────── Postgres implementation ───────────────────────────

/// Postgres-backed knowledge store (tables from `0002_knowledge.sql`).
/// Runtime-checked queries; one transaction per write. `files` is JSONB,
/// written as text cast to `::jsonb` and read back as `::text` (the sqlx
/// `json` feature is not enabled).
#[derive(Clone)]
pub struct PgKnowledgeStore {
    pool: sqlx::PgPool,
    /// The caller whose writes these are (`held`).
    writer: Option<Judged>,
}

impl PgKnowledgeStore {
    pub fn new(pool: sqlx::PgPool) -> Self {
        Self { pool, writer: None }
    }

    /// A write's transaction, with `account` locked. A judged caller's write
    /// takes the device list's lock first; `scope` is a new row's.
    async fn begin(
        &self,
        account: &str,
        scope: Option<&Scope>,
    ) -> Result<sqlx::Transaction<'static, sqlx::Postgres>, KnowledgeError> {
        let mut tx = self.pool.begin().await.map_err(db_err)?;
        if let Some(writer) = &self.writer {
            match writer.hold(&mut tx, scope).await.map_err(db_err)? {
                Ok(()) => {}
                Err(Stale::Caller) => return Err(KnowledgeError::NotCurrent),
                Err(Stale::Scope) => return Err(KnowledgeError::OutOfScope),
            }
        }
        lock_account(&mut tx, account).await?;
        Ok(tx)
    }
}

fn db_err(e: sqlx::Error) -> KnowledgeError {
    KnowledgeError::Db(e.to_string())
}

fn is_unique_violation(e: &sqlx::Error) -> bool {
    match e {
        sqlx::Error::Database(d) => d.is_unique_violation(),
        _ => false,
    }
}

const MEMORY_COLS: &str = "id, scope, host, project, repo, content, content_hash, confidence, \
     source_agent, source_machine, created_at, (deleted_at IS NOT NULL) AS deleted, deleted_at, \
     valid_at, invalid_at, superseded_by, seq";
const SKILL_COLS: &str = "scope, host, project, repo, name, version, files::text AS files, \
     content_hash, source_agent, source_machine, created_at, deleted, purged, seq";
/// A skill by its account, scope fields and name: `$1` to `$6`.
const SKILL_KEY: &str = "account_id = $1 AND scope = $2 AND host = $3 AND project = $4 \
     AND repo = $5 AND name = $6";

/// Serialize every write transaction of one account; call it FIRST in each
/// Pg write, before anything takes a `nextval('knowledge_seq')`.
///
/// Why: a seq is allocated inside the transaction but becomes visible only at
/// commit. Without this lock, T1 (seq 10) could commit after T2 (seq 11); a
/// pull in between returns 11, the client's `since` cursor moves past 10, and
/// T1's row is never pulled. Holding a per-account lock from before `nextval`
/// until commit makes per-account commit order equal seq order, and pulls are
/// account-scoped, so a cursor never skips a row.
///
/// The same lock also serializes skill version computation (`max(version)+1`)
/// for every key of the account, including the first push of a key, which
/// `SELECT … FOR UPDATE` could not cover (no rows to lock yet). So no separate
/// per-skill-key lock is taken, and there is no lock ordering to get wrong.
/// It is a transaction-scoped advisory lock (released at commit/rollback);
/// hash collisions only serialize unrelated accounts.
async fn lock_account(conn: &mut sqlx::PgConnection, account: &str) -> Result<(), KnowledgeError> {
    let key =
        serde_json::to_string(&["acct", account]).map_err(|e| KnowledgeError::Db(e.to_string()))?;
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
        .bind(key)
        .execute(conn)
        .await
        .map_err(db_err)?;
    Ok(())
}

async fn encryption_mode(
    conn: &mut sqlx::PgConnection,
    account: &str,
) -> Result<(String, Option<String>), KnowledgeError> {
    let state: Option<(String, String)> = sqlx::query_as(
        "SELECT mode, kid FROM data_account_encryption WHERE data_account = $1",
    )
    .bind(account)
    .fetch_optional(conn)
    .await
    .map_err(db_err)?;
    Ok(state
        .map(|(mode, kid)| (mode, Some(kid)))
        .unwrap_or_else(|| ("off".to_string(), None)))
}

fn encryption_field_allowed(
    value: &str,
    mode: &str,
    kid: Option<&str>,
    hash: bool,
    migration: bool,
) -> bool {
    if value.is_empty() {
        return true;
    }
    let prefix = if hash { "h1." } else { "e1." };
    let valid = kid.is_some_and(|current| {
        if hash {
            valid_hash(value, current)
        } else {
            valid_envelope(value, current)
        }
    });
    if migration {
        match mode {
            "enabling" => valid,
            _ => false,
        }
    } else {
        match mode {
            "off" => !value.starts_with(prefix),
            "enabling" | "on" => valid,
            _ => false,
        }
    }
}

fn skill_files_allowed(
    files: &serde_json::Value,
    mode: &str,
    kid: Option<&str>,
    migration: bool,
) -> bool {
    use base64::Engine;
    let Some(files) = files.as_object() else {
        return false;
    };
    files.iter().all(|(path, encoded)| {
        let Some(encoded) = encoded.as_str() else {
            return false;
        };
        let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(encoded) else {
            return false;
        };
        if !encryption_field_allowed(path, mode, kid, false, migration) {
            return false;
        }
        match std::str::from_utf8(&bytes) {
            Ok(content) => encryption_field_allowed(content, mode, kid, false, migration),
            Err(_) => mode == "off",
        }
    })
}

async fn validate_memory_encryption(
    conn: &mut sqlx::PgConnection,
    account: &str,
    repo: &str,
    content: &str,
    content_hash: &str,
    migration: bool,
) -> Result<(), KnowledgeError> {
    let (mode, kid) = encryption_mode(conn, account).await?;
    if encryption_field_allowed(repo, &mode, kid.as_deref(), true, migration)
        && encryption_field_allowed(content, &mode, kid.as_deref(), false, migration)
        && encryption_field_allowed(content_hash, &mode, kid.as_deref(), true, migration)
    {
        Ok(())
    } else {
        Err(KnowledgeError::EncryptionConflict)
    }
}

async fn validate_skill_encryption(
    conn: &mut sqlx::PgConnection,
    account: &str,
    repo: &str,
    files: &serde_json::Value,
    content_hash: &str,
    migration: bool,
) -> Result<(), KnowledgeError> {
    let (mode, kid) = encryption_mode(conn, account).await?;
    if encryption_field_allowed(repo, &mode, kid.as_deref(), true, migration)
        && encryption_field_allowed(content_hash, &mode, kid.as_deref(), true, migration)
        && skill_files_allowed(files, &mode, kid.as_deref(), migration)
    {
        Ok(())
    } else {
        Err(KnowledgeError::EncryptionConflict)
    }
}

pub(crate) async fn postgres_encryption_counts(
    conn: &mut sqlx::PgConnection,
    account: &str,
    kid: Option<&str>,
) -> Result<EncryptionCounts, KnowledgeError> {
    use base64::Engine;
    let memories: Vec<(String, String, String)> = sqlx::query_as(
        "SELECT repo, content, content_hash FROM memories WHERE account_id = $1",
    )
    .bind(account)
    .fetch_all(&mut *conn)
    .await
    .map_err(db_err)?;
    let skills: Vec<(String, String, String)> = sqlx::query_as(
        "SELECT repo, files::text, content_hash FROM skill_versions WHERE account_id = $1",
    )
    .bind(account)
    .fetch_all(&mut *conn)
    .await
    .map_err(db_err)?;
    let mut counts = EncryptionCounts::default();
    for (repo, content, content_hash) in memories {
        counts.add(classify_hash(&repo, kid));
        counts.add(classify_envelope(&content, kid));
        counts.add(classify_hash(&content_hash, kid));
    }
    for (repo, files, content_hash) in skills {
        counts.add(classify_hash(&repo, kid));
        counts.add(classify_hash(&content_hash, kid));
        let files: serde_json::Value = serde_json::from_str(&files)
            .map_err(|error| KnowledgeError::Db(error.to_string()))?;
        if let Some(files) = files.as_object() {
            for (path, encoded) in files {
                counts.add(classify_envelope(path, kid));
                let value = encoded
                    .as_str()
                    .and_then(|value| base64::engine::general_purpose::STANDARD.decode(value).ok())
                    .and_then(|bytes| String::from_utf8(bytes).ok());
                match value {
                    Some(value) => counts.add(classify_envelope(&value, kid)),
                    None => counts.plaintext += 1,
                }
            }
        }
    }
    Ok(counts)
}

/// The no-insert outcomes of `add_memory`: the id already exists (own account
/// → its seq; other account → IdConflict), or a live row has the dedup key.
async fn existing_memory_outcome(
    conn: &mut sqlx::PgConnection,
    account: &str,
    m: &MemoryRow,
) -> Result<Option<MemoryAddOutcome>, KnowledgeError> {
    let by_id: Option<(String, i64, String, String, String, String)> =
        sqlx::query_as("SELECT account_id, seq, scope, host, project, repo FROM memories WHERE id = $1")
            .bind(&m.id)
            .fetch_optional(&mut *conn)
            .await
            .map_err(db_err)?;
    if let Some((owner, seq, scope, host, project, repo)) = by_id {
        if owner != account {
            return Err(KnowledgeError::IdConflict);
        }
        return Ok(Some(MemoryAddOutcome {
            id: m.id.clone(),
            canonical_id: None,
            seq,
            scope: Scope { scope, host, project, repo },
        }));
    }
    let dup: Option<(String, i64)> = sqlx::query_as(
        "SELECT id, seq FROM memories WHERE account_id = $1 AND scope = $2 AND host = $3 \
         AND project = $4 AND repo = $5 AND content_hash = $6 \
         AND deleted_at IS NULL AND invalid_at IS NULL",
    )
    .bind(account)
    .bind(&m.scope.scope)
    .bind(&m.scope.host)
    .bind(&m.scope.project)
    .bind(&m.scope.repo)
    .bind(&m.content_hash)
    .fetch_optional(&mut *conn)
    .await
    .map_err(db_err)?;
    Ok(dup.map(|(cid, seq)| MemoryAddOutcome {
        id: m.id.clone(),
        canonical_id: Some(cid),
        seq,
        scope: m.scope.clone(),
    }))
}

/// sqlx row for `skill_versions` with `files` read as text.
#[derive(sqlx::FromRow)]
struct PgSkillRow {
    #[sqlx(flatten)]
    scope: Scope,
    name: String,
    version: i64,
    files: String,
    content_hash: String,
    source_agent: String,
    source_machine: String,
    created_at: i64,
    deleted: bool,
    purged: bool,
    seq: i64,
}

impl TryFrom<PgSkillRow> for SkillRow {
    type Error = KnowledgeError;
    fn try_from(r: PgSkillRow) -> Result<Self, KnowledgeError> {
        Ok(SkillRow {
            scope: r.scope,
            name: r.name,
            version: r.version,
            files: serde_json::from_str(&r.files)
                .map_err(|e| KnowledgeError::Db(format!("bad files json: {e}")))?,
            content_hash: r.content_hash,
            source_agent: r.source_agent,
            source_machine: r.source_machine,
            created_at: r.created_at,
            deleted: r.deleted,
            purged: r.purged,
            seq: r.seq,
        })
    }
}

#[async_trait]
impl KnowledgeStore for PgKnowledgeStore {
    fn backend_name(&self) -> &'static str {
        "postgres"
    }

    async fn health_check(&self) -> Result<(), KnowledgeError> {
        sqlx::query("SELECT 1")
            .execute(&self.pool)
            .await
            .map_err(db_err)?;
        Ok(())
    }

    fn held(&self, writer: &Judged) -> Option<Arc<dyn KnowledgeStore>> {
        Some(Arc::new(Self { pool: self.pool.clone(), writer: Some(writer.clone()) }))
    }

    async fn add_memory(
        &self,
        account: &str,
        m: MemoryRow,
    ) -> Result<MemoryAddOutcome, KnowledgeError> {
        let mut tx = self.begin(account, Some(&m.scope)).await?;
        validate_memory_encryption(
            &mut tx,
            account,
            &m.scope.repo,
            &m.content,
            &m.content_hash,
            false,
        )
        .await?;
        if let Some(o) = existing_memory_outcome(&mut tx, account, &m).await? {
            tx.commit().await.map_err(db_err)?;
            return Ok(o);
        }
        let inserted: Result<i64, sqlx::Error> = sqlx::query_scalar(
            "INSERT INTO memories (id, account_id, scope, host, project, repo, content, \
             content_hash, confidence, source_agent, source_machine, created_at, valid_at) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13) RETURNING seq",
        )
        .bind(&m.id)
        .bind(account)
        .bind(&m.scope.scope)
        .bind(&m.scope.host)
        .bind(&m.scope.project)
        .bind(&m.scope.repo)
        .bind(&m.content)
        .bind(&m.content_hash)
        .bind(&m.confidence)
        .bind(&m.source_agent)
        .bind(&m.source_machine)
        .bind(m.created_at)
        .bind(m.valid_at)
        .fetch_one(&mut *tx)
        .await;
        match inserted {
            Ok(seq) => {
                tx.commit().await.map_err(db_err)?;
                Ok(MemoryAddOutcome {
                    id: m.id,
                    canonical_id: None,
                    seq,
                    scope: m.scope,
                })
            }
            // Lost a race: a concurrent insert of the same id (primary key,
            // possibly from another account, which the account lock does not
            // serialize) or of the same dedup key (`memories_dedup`) committed
            // first. The transaction is aborted; re-read outside it.
            Err(e) if is_unique_violation(&e) => {
                tx.rollback().await.map_err(db_err)?;
                let mut conn = self.pool.acquire().await.map_err(db_err)?;
                match existing_memory_outcome(&mut conn, account, &m).await? {
                    Some(o) => Ok(o),
                    None => Err(KnowledgeError::Db(format!(
                        "memory insert conflicted but no existing row was found: {e}"
                    ))),
                }
            }
            Err(e) => Err(db_err(e)),
        }
    }

    async fn delete_memory(&self, account: &str, reach: &Reach, id: &str) -> Result<i64, KnowledgeError> {
        let mut tx = self.begin(account, None).await?;
        // Scoped to the account: an id owned by another account matches no row
        // and is indistinguishable from an unknown id (Ok(0), no existence oracle).
        let seq: Option<i64> = sqlx::query_scalar(&format!(
            "UPDATE memories SET content = '', content_hash = '', \
             deleted_at = COALESCE(deleted_at, $3), seq = nextval('knowledge_seq') \
             WHERE id = $1 AND account_id = $2 AND {} RETURNING seq",
            sent_sql("$4", "$5")
        ))
        .bind(id)
        .bind(account)
        .bind(now_secs())
        .bind(reach.host())
        .bind(reach.projects())
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(seq.unwrap_or(0))
    }

    async fn invalidate_memory(
        &self,
        account: &str,
        reach: &Reach,
        id: &str,
        invalid_at: i64,
        superseded_by: Option<&str>,
    ) -> Result<i64, KnowledgeError> {
        let mut tx = self.begin(account, None).await?;
        // Final and account-scoped: an invalid, deleted, unknown or foreign id
        // matches no row → Ok(0).
        let seq: Option<i64> = sqlx::query_scalar(&format!(
            "UPDATE memories SET invalid_at = $3, superseded_by = $4, \
             seq = nextval('knowledge_seq') \
             WHERE id = $1 AND account_id = $2 AND deleted_at IS NULL AND invalid_at IS NULL \
             AND {} RETURNING seq",
            sent_sql("$5", "$6")
        ))
        .bind(id)
        .bind(account)
        .bind(invalid_at)
        .bind(superseded_by)
        .bind(reach.host())
        .bind(reach.projects())
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(seq.unwrap_or(0))
    }

    async fn pull_memories(
        &self,
        account: &str,
        reach: &Reach,
        since: i64,
        limit: i64,
    ) -> Result<Vec<MemoryRow>, KnowledgeError> {
        let sql = format!(
            "SELECT {MEMORY_COLS} FROM memories WHERE account_id = $1 AND seq > $2 AND {} \
             ORDER BY seq ASC LIMIT $3",
            sent_sql("$4", "$5")
        );
        sqlx::query_as::<_, MemoryRow>(&sql)
            .bind(account)
            .bind(since)
            .bind(clamp_limit(limit))
            .bind(reach.host())
            .bind(reach.projects())
            .fetch_all(&self.pool)
            .await
            .map_err(db_err)
    }

    async fn push_skill(
        &self,
        account: &str,
        s: SkillRow,
        base_version: i64,
    ) -> Result<SkillPushOutcome, KnowledgeError> {
        let files =
            serde_json::to_string(&s.files).map_err(|e| KnowledgeError::Db(e.to_string()))?;
        let mut tx = self.begin(account, Some(&s.scope)).await?;
        validate_skill_encryption(
            &mut tx,
            account,
            &s.scope.repo,
            &s.files,
            &s.content_hash,
            false,
        )
        .await?;
        let cur: i64 = sqlx::query_scalar(&format!(
            "SELECT COALESCE(MAX(version), 0)::bigint \
             FROM skill_versions WHERE {SKILL_KEY}"
        ))
        .bind(account)
        .bind(&s.scope.scope)
        .bind(&s.scope.host)
        .bind(&s.scope.project)
        .bind(&s.scope.repo)
        .bind(&s.name)
        .fetch_one(&mut *tx)
        .await
        .map_err(db_err)?;
        let version = checked_skill_version(s.version, base_version, cur)?;
        let seq: i64 = sqlx::query_scalar(
            "INSERT INTO skill_versions (account_id, scope, host, project, repo, name, version, \
             files, content_hash, source_agent, source_machine, created_at, deleted) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8::jsonb, $9, $10, $11, $12, false) RETURNING seq",
        )
        .bind(account)
        .bind(&s.scope.scope)
        .bind(&s.scope.host)
        .bind(&s.scope.project)
        .bind(&s.scope.repo)
        .bind(&s.name)
        .bind(version)
        .bind(files)
        .bind(&s.content_hash)
        .bind(&s.source_agent)
        .bind(&s.source_machine)
        .bind(s.created_at)
        .fetch_one(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(SkillPushOutcome {
            version,
            seq,
            superseded_concurrent: false,
        })
    }

    async fn delete_skill(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
    ) -> Result<SkillPushOutcome, KnowledgeError> {
        let mut tx = self.begin(account, None).await?;
        let latest: Option<(i64, String, String)> = sqlx::query_as(&format!(
            "SELECT version, source_agent, source_machine FROM skill_versions \
             WHERE {SKILL_KEY} ORDER BY version DESC LIMIT 1"
        ))
        .bind(account)
        .bind(&scope.scope)
        .bind(&scope.host)
        .bind(&scope.project)
        .bind(&scope.repo)
        .bind(name)
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?;
        let (cur, source_agent, source_machine) = match latest {
            None => {
                return Ok(SkillPushOutcome {
                    version: 0,
                    seq: 0,
                    superseded_concurrent: false,
                })
            }
            Some(r) => r,
        };
        let version = cur + 1;
        let seq: i64 = sqlx::query_scalar(
            "INSERT INTO skill_versions (account_id, scope, host, project, repo, name, version, \
             files, content_hash, source_agent, source_machine, created_at, deleted) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, '{}'::jsonb, '', $8, $9, $10, true) RETURNING seq",
        )
        .bind(account)
        .bind(&scope.scope)
        .bind(&scope.host)
        .bind(&scope.project)
        .bind(&scope.repo)
        .bind(name)
        .bind(version)
        .bind(source_agent)
        .bind(source_machine)
        .bind(now_secs())
        .fetch_one(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(SkillPushOutcome {
            version,
            seq,
            superseded_concurrent: false,
        })
    }

    async fn purge_skill(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
        versions: Option<Vec<i64>>,
    ) -> Result<u64, KnowledgeError> {
        let mut tx = self.begin(account, None).await?;
        // Assign new seqs in version order (matches in-memory). Postgres evaluates a
        // volatile target-list function (nextval) after ORDER BY at the same level.
        let res = sqlx::query(&format!(
            "WITH renum AS ( \
               SELECT version, nextval('knowledge_seq') AS new_seq FROM skill_versions \
               WHERE {SKILL_KEY} AND ($7::bigint[] IS NULL OR version = ANY($7)) \
               ORDER BY version \
             ) \
             UPDATE skill_versions sv SET files = '{{}}'::jsonb, content_hash = '', \
               deleted = true, purged = true, seq = renum.new_seq \
             FROM renum WHERE sv.account_id = $1 AND sv.scope = $2 AND sv.host = $3 \
               AND sv.project = $4 AND sv.repo = $5 AND sv.name = $6 \
               AND sv.version = renum.version"
        ))
        .bind(account)
        .bind(&scope.scope)
        .bind(&scope.host)
        .bind(&scope.project)
        .bind(&scope.repo)
        .bind(name)
        .bind(versions)
        .execute(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(res.rows_affected())
    }

    async fn skill_versions(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
    ) -> Result<Vec<SkillVersionInfo>, KnowledgeError> {
        sqlx::query_as::<_, SkillVersionInfo>(&format!(
            "SELECT version, created_at, source_agent, source_machine, \
             (SELECT count(*) FROM jsonb_object_keys(files))::bigint AS file_count, \
             deleted, purged FROM skill_versions WHERE {SKILL_KEY} ORDER BY version DESC"
        ))
        .bind(account)
        .bind(&scope.scope)
        .bind(&scope.host)
        .bind(&scope.project)
        .bind(&scope.repo)
        .bind(name)
        .fetch_all(&self.pool)
        .await
        .map_err(db_err)
    }

    async fn skill_version(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
        version: i64,
    ) -> Result<Option<SkillRow>, KnowledgeError> {
        let row: Option<PgSkillRow> = sqlx::query_as(&format!(
            "SELECT {SKILL_COLS} FROM skill_versions WHERE {SKILL_KEY} AND version = $7"
        ))
        .bind(account)
        .bind(&scope.scope)
        .bind(&scope.host)
        .bind(&scope.project)
        .bind(&scope.repo)
        .bind(name)
        .bind(version)
        .fetch_optional(&self.pool)
        .await
        .map_err(db_err)?;
        row.map(SkillRow::try_from).transpose()
    }

    async fn pull_skills(
        &self,
        account: &str,
        reach: &Reach,
        since: i64,
        limit: i64,
    ) -> Result<Vec<SkillRow>, KnowledgeError> {
        let sql = format!(
            "SELECT {SKILL_COLS} FROM skill_versions WHERE account_id = $1 AND seq > $2 AND {} \
             ORDER BY seq ASC LIMIT $3",
            sent_sql("$4", "$5")
        );
        let rows: Vec<PgSkillRow> = sqlx::query_as(&sql)
            .bind(account)
            .bind(since)
            .bind(clamp_limit(limit))
            .bind(reach.host())
            .bind(reach.projects())
            .fetch_all(&self.pool)
            .await
            .map_err(db_err)?;
        rows.into_iter().map(SkillRow::try_from).collect()
    }

    async fn encryption_counts(
        &self,
        account: &str,
        kid: Option<&str>,
    ) -> Result<EncryptionCounts, KnowledgeError> {
        let mut conn = self.pool.acquire().await.map_err(db_err)?;
        postgres_encryption_counts(&mut conn, account, kid).await
    }

    async fn rewrite_memory_fields(
        &self,
        account: &str,
        reach: &Reach,
        id: &str,
        repo: &str,
        content: &str,
        content_hash: &str,
    ) -> Result<i64, KnowledgeError> {
        let mut tx = self.begin(account, None).await?;
        validate_memory_encryption(
            &mut tx,
            account,
            repo,
            content,
            content_hash,
            true,
        )
        .await?;
        // First as a duplicate: re-sealed, its row would break `memories_dedup`.
        let duplicate: Option<i64> = sqlx::query_scalar(&format!(
            "UPDATE memories old SET repo = $3, content = '', content_hash = '', deleted_at = $5, \
               seq = nextval('knowledge_seq') WHERE account_id = $1 AND id = $2 \
               AND (scope = 'repo') = ($3 <> '') AND {} AND deleted_at IS NULL AND invalid_at IS NULL \
               AND EXISTS (SELECT 1 FROM memories live WHERE live.account_id = $1 AND live.id <> $2 \
                 AND live.scope = old.scope AND live.host = old.host AND live.project = old.project \
                 AND live.repo = $3 AND live.content_hash = $4 \
                 AND live.deleted_at IS NULL AND live.invalid_at IS NULL) RETURNING seq",
            sent_sql("$6", "$7")
        ))
        .bind(account)
        .bind(id)
        .bind(repo)
        .bind(content_hash)
        .bind(now_secs())
        .bind(reach.host())
        .bind(reach.projects())
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?;
        if let Some(seq) = duplicate {
            tx.commit().await.map_err(db_err)?;
            return Ok(seq);
        }
        let seq: Option<i64> = sqlx::query_scalar(&format!(
            "UPDATE memories SET repo = $3, \
               content = CASE WHEN deleted_at IS NULL THEN $4 ELSE '' END, \
               content_hash = CASE WHEN deleted_at IS NULL THEN $5 ELSE '' END, \
               seq = nextval('knowledge_seq') WHERE account_id = $1 AND id = $2 \
               AND (scope = 'repo') = ($3 <> '') AND {} RETURNING seq",
            sent_sql("$6", "$7")
        ))
        .bind(account)
        .bind(id)
        .bind(repo)
        .bind(content)
        .bind(content_hash)
        .bind(reach.host())
        .bind(reach.projects())
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(seq.unwrap_or(0))
    }

    async fn rewrite_skill_fields(
        &self,
        account: &str,
        scope: &Scope,
        name: &str,
        version: i64,
        repo: &str,
        files: serde_json::Value,
        content_hash: &str,
    ) -> Result<i64, KnowledgeError> {
        let mut tx = self.begin(account, None).await?;
        validate_skill_encryption(
            &mut tx,
            account,
            repo,
            &files,
            content_hash,
            true,
        )
        .await?;
        let files = serde_json::to_string(&files)
            .map_err(|error| KnowledgeError::Db(error.to_string()))?;
        // First as a duplicate: moved, its row would break the primary key.
        let kept: Option<i64> = sqlx::query_scalar(&format!(
            "WITH kept AS (SELECT seq FROM skill_versions WHERE account_id = $1 AND scope = $2 \
               AND host = $3 AND project = $4 AND repo = $8 AND repo <> $5 AND name = $6 AND version = $7) \
             DELETE FROM skill_versions USING kept WHERE {SKILL_KEY} AND version = $7 RETURNING kept.seq"
        ))
        .bind(account)
        .bind(&scope.scope)
        .bind(&scope.host)
        .bind(&scope.project)
        .bind(&scope.repo)
        .bind(name)
        .bind(version)
        .bind(repo)
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?;
        if let Some(seq) = kept {
            tx.commit().await.map_err(db_err)?;
            return Ok(seq);
        }
        let seq: Option<i64> = sqlx::query_scalar(&format!(
            "UPDATE skill_versions SET repo = $8, \
               files = CASE WHEN deleted THEN '{{}}'::jsonb ELSE $9::jsonb END, \
               content_hash = CASE WHEN deleted THEN '' ELSE $10 END, \
               seq = nextval('knowledge_seq') WHERE {SKILL_KEY} AND version = $7 RETURNING seq"
        ))
        .bind(account)
        .bind(&scope.scope)
        .bind(&scope.host)
        .bind(&scope.project)
        .bind(&scope.repo)
        .bind(name)
        .bind(version)
        .bind(repo)
        .bind(files)
        .bind(content_hash)
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(seq.unwrap_or(0))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const A: &str = "astation-a";
    const B: &str = "astation-b";
    /// A manager's reach: every row.
    const ALL: &Reach = &Reach::Manager;

    fn mem(id: &str, content: &str) -> MemoryRow {
        MemoryRow {
            id: id.to_string(),
            scope: Scope::global(),
            content: content.to_string(),
            content_hash: format!("h:{}", content),
            confidence: "medium".to_string(),
            source_agent: "claude".to_string(),
            source_machine: "m1".to_string(),
            created_at: 1_700_000_000,
            deleted: false,
            deleted_at: None,
            valid_at: None,
            invalid_at: None,
            superseded_by: None,
            seq: 0,
        }
    }

    fn skill_files(body: &str) -> serde_json::Value {
        use base64::Engine;
        json!({ "SKILL.md": base64::engine::general_purpose::STANDARD.encode(body) })
    }

    fn skill(name: &str, body: &str) -> SkillRow {
        SkillRow {
            scope: Scope::global(),
            name: name.to_string(),
            version: 1,
            files: skill_files(body),
            content_hash: format!("h:{}", body),
            source_agent: "claude".to_string(),
            source_machine: "m1".to_string(),
            created_at: 1_700_000_000,
            deleted: false,
            purged: false,
            seq: 0,
        }
    }

    fn skill_at(name: &str, body: &str, version: i64) -> SkillRow {
        SkillRow { version, ..skill(name, body) }
    }

    #[test]
    fn skill_version_accepts_the_inclusive_safe_integer_limit() {
        assert_eq!(checked_skill_version(MAX_SKILL_VERSION, MAX_SKILL_VERSION - 1,
            MAX_SKILL_VERSION - 1).unwrap(), MAX_SKILL_VERSION);
    }

    /// Scenarios shared by the in-memory and Postgres tests. Each assumes an
    /// empty store.
    pub(super) mod scenarios {
        use super::*;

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
                "INSERT INTO data_account_encryption (data_account, mode, kid, updated_at) VALUES ($1, 'enabling', $2, 1) \
                 ON CONFLICT (data_account) DO UPDATE SET kid = EXCLUDED.kid",
            )
            .bind(A)
            .bind(kid)
            .execute(pool)
            .await
            .unwrap();
        }

        /// A fact in the repo `r`, whose text is `text`'s, sealed under `kid`.
        fn fact(id: &str, kid: &str, text: &str, marker: char) -> MemoryRow {
            MemoryRow {
                scope: Scope::repo(&hashed(kid, 'a')),
                content: sealed(kid, text),
                content_hash: hashed(kid, marker),
                ..mem(id, "")
            }
        }

        pub async fn a_fact_added_again_under_the_new_key_replaces_the_old_one(
            s: &dyn KnowledgeStore,
            pool: Option<&sqlx::PgPool>,
        ) {
            enabling(pool, OLD).await;
            for old in [fact("old-1", OLD, "use pnpm", 'b'), fact("old-2", OLD, "use fish", 'c'), fact("old-3", OLD, "use tmux", 'd')] {
                s.add_memory(A, old).await.unwrap();
            }
            s.invalidate_memory(A, ALL, "old-3", 5, None).await.unwrap();
            enabling(pool, NEW).await;
            let added = s.add_memory(A, fact("new-1", NEW, "use pnpm", 'b')).await.unwrap();
            assert_eq!(added.canonical_id, None, "its hash differs from the old row's");
            s.add_memory(A, fact("new-3", NEW, "use tmux", 'd')).await.unwrap();

            let repo = hashed(NEW, 'a');
            let mut last = added.seq;
            for (id, text, marker) in [("old-1", "use pnpm", 'b'), ("old-2", "use fish", 'c'), ("old-3", "use tmux", 'd')] {
                let seq =
                    s.rewrite_memory_fields(A, ALL, id, &repo, &sealed(NEW, text), &hashed(NEW, marker)).await.unwrap();
                assert!(seq > last, "{id}");
                last = seq;
            }
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            let row = |id: &str| rows.iter().find(|row| row.id == id).unwrap();
            let gone = row("old-1");
            assert!(gone.deleted && gone.deleted_at.is_some());
            assert_eq!((gone.content.as_str(), gone.content_hash.as_str(), &gone.scope.repo), ("", "", &repo));
            // An equal row counts only while both are live: this one had ended.
            for (id, text) in [("new-1", "use pnpm"), ("old-2", "use fish"), ("old-3", "use tmux"), ("new-3", "use tmux")] {
                assert_eq!((row(id).deleted, &row(id).content), (false, &sealed(NEW, text)), "{id}");
            }
            let counts = s.encryption_counts(A, Some(NEW)).await.unwrap();
            assert_eq!((counts.plaintext, counts.obsolete), (0, 0));

            // A row isn't its own duplicate.
            let (content, hash) = (sealed(NEW, "use pnpm"), hashed(NEW, 'b'));
            assert_ne!(s.rewrite_memory_fields(A, ALL, "new-1", &repo, &content, &hash).await.unwrap(), 0);
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            assert_eq!(rows.iter().filter(|row| row.deleted).count(), 1);
        }

        pub async fn a_skill_version_the_new_key_already_has_stays(
            s: &dyn KnowledgeStore,
            pool: Option<&sqlx::PgPool>,
        ) {
            use base64::Engine;
            let files = |kid: &str, body: &str| json!({ sealed(kid, "SKILL.md"): base64::engine::general_purpose::STANDARD.encode(sealed(kid, body)) });
            let version = |kid: &str, version: i64, body: &str| SkillRow {
                scope: Scope::repo(&hashed(kid, 'a')),
                files: files(kid, body),
                content_hash: hashed(kid, 'b'),
                ..skill_at("deploy", "", version)
            };
            let (old, new) = (Scope::repo(&hashed(OLD, 'a')), Scope::repo(&hashed(NEW, 'a')));
            enabling(pool, OLD).await;
            for (number, body) in [(1, "old one"), (2, "old two"), (3, "old three")] {
                s.push_skill(A, version(OLD, number, body), number - 1).await.unwrap();
            }
            enabling(pool, NEW).await;
            let mut kept = Vec::new();
            for (number, body) in [(1, "new one"), (2, "new two")] {
                kept.push(s.push_skill(A, version(NEW, number, body), number - 1).await.unwrap().seq);
            }

            let rewrite = |scope: &Scope, number: i64, body: &str| {
                let (scope, repo, files, hash) = (scope.clone(), new.repo.clone(), files(NEW, body), hashed(NEW, 'c'));
                async move { s.rewrite_skill_fields(A, &scope, "deploy", number, &repo, files, &hash).await.unwrap() }
            };
            for (number, seq) in [(1, kept[0]), (2, kept[1])] {
                assert_eq!(rewrite(&old, number, "old").await, seq, "the seq of the version that stays");
            }
            assert!(rewrite(&old, 3, "old three").await > kept[1]);
            assert_eq!(s.skill_versions(A, &old, "deploy").await.unwrap(), []);
            for (number, body) in [(1, "new one"), (2, "new two"), (3, "old three")] {
                assert_eq!(s.skill_version(A, &new, "deploy", number).await.unwrap().unwrap().files, files(NEW, body));
            }
            let counts = s.encryption_counts(A, Some(NEW)).await.unwrap();
            assert_eq!((counts.plaintext, counts.obsolete), (0, 0));

            assert_eq!(rewrite(&old, 3, "old three").await, 0, "no such row any more");
            assert!(rewrite(&new, 1, "new one").await > kept[1], "a version isn't in its own way");
            assert_eq!(s.skill_versions(A, &new, "deploy").await.unwrap().len(), 3);
        }

        pub async fn a_row_deleted_since_it_was_read_stays_deleted(s: &dyn KnowledgeStore, pool: Option<&sqlx::PgPool>) {
            use base64::Engine;
            let files = |kid: &str| json!({ sealed(kid, "SKILL.md"): base64::engine::general_purpose::STANDARD.encode(sealed(kid, "x")) });
            let (old, new) = (Scope::repo(&hashed(OLD, 'a')), Scope::repo(&hashed(NEW, 'a')));
            enabling(pool, OLD).await;
            s.add_memory(A, fact("gone", OLD, "use pnpm", 'b')).await.unwrap();
            for number in [1, 2] {
                let row = SkillRow {
                    scope: old.clone(),
                    files: files(OLD),
                    content_hash: hashed(OLD, 'b'),
                    ..skill_at("deploy", "", number)
                };
                s.push_skill(A, row, number - 1).await.unwrap();
            }
            enabling(pool, NEW).await;
            s.delete_memory(A, ALL, "gone").await.unwrap();
            s.purge_skill(A, &old, "deploy", Some(vec![1])).await.unwrap();
            assert_eq!(s.delete_skill(A, &old, "deploy").await.unwrap().version, 3);

            let before = s.pull_memories(A, ALL, 0, 100).await.unwrap()[0].clone();
            let seq = s
                .rewrite_memory_fields(A, ALL, "gone", &new.repo, &sealed(NEW, "use pnpm"), &hashed(NEW, 'b'))
                .await
                .unwrap();
            assert!(seq > before.seq);
            assert_eq!(s.pull_memories(A, ALL, 0, 100).await.unwrap(), [MemoryRow { scope: new.clone(), seq, ..before }]);

            for number in [1, 2, 3] {
                let rewritten =
                    s.rewrite_skill_fields(A, &old, "deploy", number, &new.repo, files(NEW), &hashed(NEW, 'b')).await;
                assert_ne!(rewritten.unwrap(), 0, "{number}");
            }
            for (number, purged) in [(1, true), (3, false)] {
                let row = s.skill_version(A, &new, "deploy", number).await.unwrap().unwrap();
                assert_eq!((row.files, row.content_hash.as_str(), row.deleted, row.purged), (json!({}), "", true, purged));
            }
            assert_eq!(s.skill_version(A, &new, "deploy", 2).await.unwrap().unwrap().files, files(NEW));
            let counts = s.encryption_counts(A, Some(NEW)).await.unwrap();
            assert_eq!((counts.plaintext, counts.obsolete), (0, 0));
        }

        pub async fn add_is_idempotent_by_id(s: &dyn KnowledgeStore) {
            let o1 = s.add_memory(A, mem("mem_1", "use pnpm")).await.unwrap();
            assert_eq!(o1.id, "mem_1");
            assert_eq!(o1.canonical_id, None);
            assert!(o1.seq > 0);
            // Same id again (even with different content) → unchanged.
            let o2 = s
                .add_memory(A, mem("mem_1", "something else"))
                .await
                .unwrap();
            assert_eq!(o2, o1);
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0].content, "use pnpm");
            // Also idempotent against a deleted row: returns the tombstone's seq.
            let d = s.delete_memory(A, ALL, "mem_1").await.unwrap();
            let o3 = s.add_memory(A, mem("mem_1", "use pnpm")).await.unwrap();
            assert_eq!(
                o3,
                MemoryAddOutcome {
                    id: "mem_1".into(),
                    canonical_id: None,
                    seq: d,
                    scope: o1.scope.clone(),
                }
            );
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            assert_eq!(rows.len(), 1);
            assert!(rows[0].deleted);
        }

        pub async fn add_dedups_to_canonical_id(s: &dyn KnowledgeStore) {
            let o1 = s.add_memory(A, mem("mem_1", "use pnpm")).await.unwrap();
            let o2 = s.add_memory(A, mem("mem_2", "use pnpm")).await.unwrap();
            assert_eq!(o2.id, "mem_2");
            assert_eq!(o2.canonical_id.as_deref(), Some("mem_1"));
            assert_eq!(o2.seq, o1.seq);
            assert_eq!(s.pull_memories(A, ALL, 0, 100).await.unwrap().len(), 1);
            // A different part of the dedup key → a new row.
            let mut p = mem("mem_3", "use pnpm");
            p.scope = Scope::repo("github.com/x/y");
            let o3 = s.add_memory(A, p).await.unwrap();
            assert_eq!(o3.canonical_id, None);
            let mut m = mem("mem_4", "use pnpm");
            m.scope = Scope::host("m1");
            assert_eq!(s.add_memory(A, m).await.unwrap().canonical_id, None);
            // The same content in another account is not a dedup hit.
            assert_eq!(
                s.add_memory(B, mem("mem_5", "use pnpm"))
                    .await
                    .unwrap()
                    .canonical_id,
                None
            );
            assert_eq!(s.pull_memories(A, ALL, 0, 100).await.unwrap().len(), 3);
        }

        pub async fn add_after_delete_of_same_content_inserts(s: &dyn KnowledgeStore) {
            s.add_memory(A, mem("mem_1", "use pnpm")).await.unwrap();
            let d = s.delete_memory(A, ALL, "mem_1").await.unwrap();
            let o = s.add_memory(A, mem("mem_2", "use pnpm")).await.unwrap();
            assert_eq!(o.canonical_id, None);
            assert!(o.seq > d);
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            assert_eq!(rows.len(), 2);
            assert_eq!(rows[1].id, "mem_2");
            assert!(!rows[1].deleted);
        }

        pub async fn id_owned_by_other_account_is_rejected(s: &dyn KnowledgeStore) {
            let o = s.add_memory(A, mem("mem_1", "secretly A's")).await.unwrap();
            assert!(matches!(
                s.add_memory(B, mem("mem_1", "x")).await,
                Err(KnowledgeError::IdConflict)
            ));
            // Deleting another account's id is indistinguishable from an
            // unknown id: Ok(0), and A's row is untouched.
            assert_eq!(s.delete_memory(B, ALL, "mem_1").await.unwrap(), 0);
            assert_eq!(s.delete_memory(B, ALL, "mem_unknown").await.unwrap(), 0);
            assert!(s.pull_memories(B, ALL, 0, 100).await.unwrap().is_empty());
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0].content, "secretly A's");
            assert_eq!(rows[0].seq, o.seq);
            assert!(!rows[0].deleted);
        }

        pub async fn delete_blanks_and_is_idempotent(s: &dyn KnowledgeStore) {
            let o = s.add_memory(A, mem("mem_1", "use pnpm")).await.unwrap();
            let d = s.delete_memory(A, ALL, "mem_1").await.unwrap();
            assert!(d > o.seq);
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            assert_eq!(rows.len(), 1);
            let r = &rows[0];
            assert_eq!((r.content.as_str(), r.content_hash.as_str()), ("", ""));
            assert!(r.deleted);
            assert_eq!(r.seq, d);
            // Unknown id → Ok(0), nothing changes.
            assert_eq!(s.delete_memory(A, ALL, "mem_nope").await.unwrap(), 0);
            // Deleting again is ok and leaves a blank tombstone.
            let d2 = s.delete_memory(A, ALL, "mem_1").await.unwrap();
            assert!(d2 > 0);
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            assert_eq!(rows.len(), 1);
            assert!(rows[0].deleted && rows[0].content.is_empty());
        }

        pub async fn pull_is_account_scoped_and_ordered(s: &dyn KnowledgeStore) {
            s.add_memory(A, mem("a1", "one")).await.unwrap();
            s.add_memory(B, mem("b1", "one")).await.unwrap();
            s.add_memory(A, mem("a2", "two")).await.unwrap();
            s.add_memory(B, mem("b2", "two")).await.unwrap();
            s.add_memory(A, mem("a3", "three")).await.unwrap();
            s.delete_memory(A, ALL, "a1").await.unwrap(); // a1 moves to the end
            let a = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            let ids: Vec<&str> = a.iter().map(|r| r.id.as_str()).collect();
            assert_eq!(ids, vec!["a2", "a3", "a1"]);
            assert!(a.windows(2).all(|w| w[0].seq < w[1].seq));
            let b = s.pull_memories(B, ALL, 0, 100).await.unwrap();
            let ids: Vec<&str> = b.iter().map(|r| r.id.as_str()).collect();
            assert_eq!(ids, vec!["b1", "b2"]);

            s.push_skill(A, skill("x", "a"), 0).await.unwrap();
            s.push_skill(B, skill("x", "b"), 0).await.unwrap();
            s.push_skill(A, skill("y", "a"), 0).await.unwrap();
            let sk = s.pull_skills(A, ALL, 0, 100).await.unwrap();
            let names: Vec<&str> = sk.iter().map(|r| r.name.as_str()).collect();
            assert_eq!(names, vec!["x", "y"]);
            assert!(sk.iter().all(|r| r.files == skill_files("a")));
            let sk = s.pull_skills(B, ALL, 0, 100).await.unwrap();
            assert_eq!(sk.len(), 1);
            assert_eq!(sk[0].files, skill_files("b"));
        }

        pub async fn pull_respects_since_and_limit_cap(s: &dyn KnowledgeStore) {
            let mut seqs = Vec::new();
            for i in 0..505 {
                let o = s
                    .add_memory(A, mem(&format!("mem_{i}"), &format!("c{i}")))
                    .await
                    .unwrap();
                seqs.push(o.seq);
            }
            assert_eq!(s.pull_memories(A, ALL, 0, 10_000).await.unwrap().len(), 500);
            assert_eq!(s.pull_memories(A, ALL, 0, 2).await.unwrap().len(), 2);
            assert_eq!(s.pull_memories(A, ALL, 0, 0).await.unwrap().len(), 0);
            let rest = s.pull_memories(A, ALL, seqs[499], 10_000).await.unwrap();
            assert_eq!(rest.len(), 5);
            assert_eq!(rest[0].id, "mem_500");
            assert!(rest.iter().all(|r| r.seq > seqs[499]));
            assert!(s.pull_memories(A, ALL, seqs[504], 10).await.unwrap().is_empty());

            for i in 0..3 {
                s.push_skill(A, skill(&format!("s{i}"), "x"), 0)
                    .await
                    .unwrap();
            }
            let all = s.pull_skills(A, ALL, 0, 10).await.unwrap();
            assert_eq!(all.len(), 3);
            let after = s.pull_skills(A, ALL, all[0].seq, 1).await.unwrap();
            assert_eq!(after.len(), 1);
            assert_eq!(after[0].name, "s1");
        }

        pub async fn push_skill_preserves_sealed_version_with_atomic_cas(s: &dyn KnowledgeStore) {
            let p1 = s.push_skill(A, skill("x", "v1"), 0).await.unwrap();
            assert_eq!((p1.version, p1.superseded_concurrent), (1, false));
            // Both an exact retry and freshly sealed/different bytes are conflicts.
            for body in ["v1", "new nonce"] {
                assert!(matches!(s.push_skill(A, skill("x", body), 0).await,
                    Err(KnowledgeError::VersionConflict { current_version: 1 })));
            }
            assert_eq!(s.pull_skills(A, ALL, 0, 100).await.unwrap().len(), 1);
            let mut v2 = skill_at("x", "v2", 2);
            v2.seq = 9999;
            v2.deleted = true;
            let p2 = s.push_skill(A, v2, 1).await.unwrap();
            assert_eq!(p2.version, 2);
            assert_eq!(p2.seq, p1.seq + 1, "conflicts must not allocate sequence numbers");
            let d = s.delete_skill(A, &Scope::global(), "x").await.unwrap();
            assert_eq!(d.version, 3);
            assert!(matches!(s.push_skill(A, skill_at("x", "stale", 3), 2).await,
                Err(KnowledgeError::VersionConflict { current_version: 3 })));
            s.purge_skill(A, &Scope::global(), "x", None).await.unwrap();
            assert!(matches!(s.push_skill(A, skill("x", "reset"), 0).await,
                Err(KnowledgeError::VersionConflict { current_version: 3 })));
            let p4 = s.push_skill(A, skill_at("x", "v4", 4), 3).await.unwrap();
            assert_eq!(p4.version, 4);
            let rows = s.pull_skills(A, ALL, 0, 100).await.unwrap();
            assert_eq!(rows.len(), 4);
            assert_eq!(rows.last().unwrap().files, skill_files("v4"));
            assert!(!rows.last().unwrap().deleted);
            assert_eq!(s.push_skill(B, skill("x", "other account"), 0).await.unwrap().version, 1);
            assert_eq!(s.push_skill(A, skill("y", "other name"), 0).await.unwrap().version, 1);
            for (version, base) in [(0, 0), (2, 0), (1, -1), (1, i64::MAX),
                (MAX_SKILL_VERSION + 1, MAX_SKILL_VERSION), (i64::MAX, i64::MAX)] {
                assert!(matches!(s.push_skill(A, skill_at("invalid", "bad", version), base).await,
                    Err(KnowledgeError::InvalidSkillVersion)));
            }
            assert!(s.skill_versions(A, &Scope::global(), "invalid").await.unwrap().is_empty());
        }

        pub async fn delete_skill_appends_tombstone(s: &dyn KnowledgeStore) {
            let p = s.push_skill(A, skill("x", "v1"), 0).await.unwrap();
            let d = s.delete_skill(A, &Scope::global(), "x").await.unwrap();
            assert_eq!(d.version, 2);
            assert!(d.seq > p.seq);
            assert!(!d.superseded_concurrent);
            let rows = s.pull_skills(A, ALL, 0, 100).await.unwrap();
            assert_eq!(rows.len(), 2);
            let t = &rows[1];
            assert_eq!((t.version, t.deleted, t.seq), (2, true, d.seq));
            assert_eq!(t.files, json!({}));
            assert_eq!(t.content_hash, "");
            assert_eq!(t.source_agent, "claude");
            // v1 is untouched.
            assert_eq!(rows[0].files, skill_files("v1"));
            assert!(!rows[0].deleted);
            // Unknown skill (or another account's) → 0/0, nothing appended.
            let u = s.delete_skill(A, &Scope::global(), "nope").await.unwrap();
            assert_eq!((u.version, u.seq), (0, 0));
            let u = s.delete_skill(B, &Scope::global(), "x").await.unwrap();
            assert_eq!((u.version, u.seq), (0, 0));
            assert_eq!(s.pull_skills(A, ALL, 0, 100).await.unwrap().len(), 2);
            assert!(s.pull_skills(B, ALL, 0, 100).await.unwrap().is_empty());
        }

        pub async fn purge_selected_and_all_versions(s: &dyn KnowledgeStore) {
            for v in 1..=3 {
                s.push_skill(A, skill_at("x", &format!("v{v}"), v), v - 1)
                    .await
                    .unwrap();
            }
            s.push_skill(B, skill("x", "b"), 0).await.unwrap();
            let before = s.pull_skills(A, ALL, 0, 100).await.unwrap();
            let max_before = before.iter().map(|r| r.seq).max().unwrap();

            let n = s
                .purge_skill(A, &Scope::global(), "x", Some(vec![1, 3, 42]))
                .await
                .unwrap();
            assert_eq!(n, 2);
            let rows = s.pull_skills(A, ALL, max_before, 100).await.unwrap();
            let vs: Vec<i64> = rows.iter().map(|r| r.version).collect();
            assert_eq!(vs, vec![1, 3], "purged rows get new seqs, v2 does not");
            assert_ne!(rows[0].seq, rows[1].seq);
            for r in &rows {
                assert!(r.deleted);
                assert!(r.purged);
                assert_eq!(r.files, json!({}));
                assert_eq!(r.content_hash, "");
            }
            let all = s.pull_skills(A, ALL, 0, 100).await.unwrap();
            let v2 = all.iter().find(|r| r.version == 2).unwrap();
            assert!(!v2.deleted);
            assert!(!v2.purged);
            assert_eq!(v2.files, skill_files("v2"));

            let n = s.purge_skill(A, &Scope::global(), "x", None).await.unwrap();
            assert_eq!(n, 3);
            let all = s.pull_skills(A, ALL, 0, 100).await.unwrap();
            assert_eq!(all.len(), 3);
            assert!(all
                .iter()
                .all(|r| r.deleted && r.files == json!({}) && r.content_hash.is_empty()));
            // Unknown skill → 0; the other account is untouched.
            assert_eq!(
                s.purge_skill(A, &Scope::global(), "nope", None).await.unwrap(),
                0
            );
            let b = s.pull_skills(B, ALL, 0, 100).await.unwrap();
            assert_eq!(b.len(), 1);
            assert!(!b[0].deleted);
            assert_eq!(b[0].files, skill_files("b"));
        }

        pub async fn seq_is_global_and_monotonic(s: &dyn KnowledgeStore) {
            let mut seqs = vec![
                s.add_memory(A, mem("m1", "one")).await.unwrap().seq,
                s.push_skill(A, skill("x", "v1"), 0).await.unwrap().seq,
                s.add_memory(B, mem("m2", "two")).await.unwrap().seq,
                s.delete_memory(A, ALL, "m1").await.unwrap(),
                s.push_skill(B, skill("x", "v1"), 0).await.unwrap().seq,
                s.delete_skill(A, &Scope::global(), "x").await.unwrap().seq,
            ];
            s.purge_skill(A, &Scope::global(), "x", Some(vec![1]))
                .await
                .unwrap();
            let purged = s.pull_skills(A, ALL, 0, 100).await.unwrap();
            seqs.push(purged.iter().find(|r| r.version == 1).unwrap().seq);
            seqs.push(s.add_memory(A, mem("m3", "three")).await.unwrap().seq);
            seqs.push(s.invalidate_memory(A, ALL, "m3", 5, None).await.unwrap());
            assert!(seqs.windows(2).all(|w| w[0] < w[1]), "{seqs:?}");
        }

        pub async fn concurrent_skill_pushes_have_one_cas_winner(s: Arc<dyn KnowledgeStore>) {
            let mut handles = Vec::new();
            for i in 0..10 {
                let s = s.clone();
                handles.push(tokio::spawn(async move {
                    s.push_skill(A, skill("race", &format!("v{i}")), 0).await
                }));
            }
            let (mut wins, mut conflicts) = (0, 0);
            for h in handles {
                match h.await.unwrap() {
                    Ok(out) => { wins += 1; assert_eq!(out.version, 1); },
                    Err(KnowledgeError::VersionConflict { current_version: 1 }) => conflicts += 1,
                    other => panic!("unexpected result: {other:?}"),
                }
            }
            assert_eq!((wins, conflicts), (1, 9));
            assert_eq!(s.pull_skills(A, ALL, 0, 100).await.unwrap().len(), 1);
        }

        /// Concurrent writers on one account while a reader pulls with a
        /// cursor (`since = max seq seen`). Every write must eventually be
        /// observed: a row that becomes visible with a seq below the cursor
        /// would be skipped forever.
        pub async fn cursor_pull_never_skips_rows(s: Arc<dyn KnowledgeStore>) {
            use std::collections::HashSet;
            use std::sync::atomic::{AtomicBool, Ordering};
            const WRITERS: usize = 8;
            const OPS: usize = 30;
            let done = Arc::new(AtomicBool::new(false));

            let reader = {
                let (s, done) = (s.clone(), done.clone());
                tokio::spawn(async move {
                    let (mut mcur, mut scur) = (0i64, 0i64);
                    let mut mem_seen: HashSet<(String, bool)> = HashSet::new();
                    let mut skill_seen: HashSet<(String, i64)> = HashSet::new();
                    loop {
                        // Read the flag BEFORE pulling: once it is set, every
                        // write has committed, so this pass drains the rest.
                        let finished = done.load(Ordering::SeqCst);
                        loop {
                            let rows = s.pull_memories(A, ALL, mcur, 500).await.unwrap();
                            let skills = s.pull_skills(A, ALL, scur, 500).await.unwrap();
                            if rows.is_empty() && skills.is_empty() {
                                break;
                            }
                            for r in rows {
                                assert!(r.seq > mcur, "pull must be ascending past the cursor");
                                mcur = r.seq;
                                mem_seen.insert((r.id, r.deleted));
                            }
                            for r in skills {
                                assert!(r.seq > scur, "pull must be ascending past the cursor");
                                scur = r.seq;
                                skill_seen.insert((r.name, r.version));
                            }
                        }
                        if finished {
                            return (mem_seen, skill_seen);
                        }
                        tokio::task::yield_now().await;
                    }
                })
            };

            let mut writers = Vec::new();
            for w in 0..WRITERS {
                let s = s.clone();
                writers.push(tokio::spawn(async move {
                    let mut added = Vec::new();
                    let mut deleted = Vec::new();
                    let mut pushed = Vec::new();
                    for i in 0..OPS {
                        let id = format!("mem_{w}_{i}");
                        s.add_memory(A, mem(&id, &id)).await.unwrap();
                        added.push(id.clone());
                        if i % 3 == 0 {
                            assert!(s.delete_memory(A, ALL, &id).await.unwrap() > 0);
                            deleted.push(id);
                        }
                        if i % 2 == 0 {
                            let name = format!("skill_{w}");
                            let o = s
                                .push_skill(A, skill_at(&name, &format!("{i}"), (i / 2 + 1) as i64), (i / 2) as i64)
                                .await
                                .unwrap();
                            pushed.push((name, o.version));
                        }
                    }
                    (added, deleted, pushed)
                }));
            }
            let mut want_mem: HashSet<(String, bool)> = HashSet::new();
            let mut want_skill: HashSet<(String, i64)> = HashSet::new();
            for h in writers {
                let (added, deleted, pushed) = h.await.unwrap();
                // Each add was visible live at some point unless it was
                // deleted before the reader could see it; the tombstone of a
                // deleted id must always be seen.
                for id in added {
                    if !deleted.contains(&id) {
                        want_mem.insert((id, false));
                    }
                }
                for id in deleted {
                    want_mem.insert((id, true));
                }
                want_skill.extend(pushed);
            }
            done.store(true, Ordering::SeqCst);
            let (mem_seen, skill_seen) = reader.await.unwrap();
            let missing_mem: Vec<_> = want_mem.difference(&mem_seen).collect();
            let missing_skill: Vec<_> = want_skill.difference(&skill_seen).collect();
            assert!(
                missing_mem.is_empty() && missing_skill.is_empty(),
                "cursor skipped rows: {} memories {:?}, {} skills {:?}",
                missing_mem.len(),
                missing_mem.iter().take(5).collect::<Vec<_>>(),
                missing_skill.len(),
                missing_skill.iter().take(5).collect::<Vec<_>>()
            );
        }

        pub async fn invalidate_is_final_and_keeps_content(s: &dyn KnowledgeStore) {
            let a = s.add_memory(A, mem("mem_1", "port 8765")).await.unwrap();
            let b = s.add_memory(A, mem("mem_2", "port 9000")).await.unwrap();
            let i = s
                .invalidate_memory(A, ALL, "mem_1", 1_790_000_000, Some("mem_2"))
                .await
                .unwrap();
            assert!(i > a.seq && i > b.seq);
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            let r1 = rows.iter().find(|r| r.id == "mem_1").unwrap().clone();
            assert_eq!(r1.content, "port 8765");
            assert_eq!(r1.content_hash, "h:port 8765");
            assert_eq!(
                (r1.invalid_at, r1.superseded_by.as_deref(), r1.seq),
                (Some(1_790_000_000), Some("mem_2"), i)
            );
            assert!(!r1.deleted && r1.deleted_at.is_none());
            // Final: a repeat (with any values) changes nothing and takes no seq.
            assert_eq!(
                s.invalidate_memory(A, ALL, "mem_1", 1_800_000_000, Some("mem_3")).await.unwrap(),
                0
            );
            assert_eq!(s.invalidate_memory(A, ALL, "mem_1", 1_800_000_000, None).await.unwrap(), 0);
            let again = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            assert_eq!(again.iter().find(|r| r.id == "mem_1").unwrap(), &r1);
            // A cursor past mem_2's add sees exactly the invalidation.
            let after = s.pull_memories(A, ALL, b.seq, 100).await.unwrap();
            assert_eq!(after.len(), 1);
            assert_eq!(after[0].id, "mem_1");
            // Without a successor.
            let j = s.invalidate_memory(A, ALL, "mem_2", 1_790_000_100, None).await.unwrap();
            assert!(j > i);
            let r2 = s.pull_memories(A, ALL, i, 100).await.unwrap();
            assert_eq!((r2[0].invalid_at, r2[0].superseded_by.clone()), (Some(1_790_000_100), None));
        }

        pub async fn invalidate_unknown_deleted_or_foreign_is_a_noop(s: &dyn KnowledgeStore) {
            s.add_memory(A, mem("mem_1", "a")).await.unwrap();
            s.add_memory(A, mem("mem_2", "b")).await.unwrap();
            let d = s.delete_memory(A, ALL, "mem_2").await.unwrap();
            assert_eq!(s.invalidate_memory(A, ALL, "mem_nope", 5, None).await.unwrap(), 0);
            assert_eq!(s.invalidate_memory(A, ALL, "mem_2", 5, None).await.unwrap(), 0);
            assert_eq!(s.invalidate_memory(B, ALL, "mem_1", 5, None).await.unwrap(), 0);
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            assert!(rows.iter().all(|r| r.invalid_at.is_none()));
            assert_eq!(rows.iter().map(|r| r.seq).max().unwrap(), d);
            assert!(s.pull_memories(B, ALL, 0, 100).await.unwrap().is_empty());
        }

        pub async fn dedup_ignores_invalid_rows(s: &dyn KnowledgeStore) {
            let o1 = s.add_memory(A, mem("mem_1", "port 8765")).await.unwrap();
            s.invalidate_memory(A, ALL, "mem_1", 10, None).await.unwrap();
            // The fact became true again: a new memory, not a dedup onto the invalid one.
            let o2 = s.add_memory(A, mem("mem_2", "port 8765")).await.unwrap();
            assert_eq!(o2.canonical_id, None);
            assert!(o2.seq > o1.seq);
            // Now the valid mem_2 is the dedup target.
            let o3 = s.add_memory(A, mem("mem_3", "port 8765")).await.unwrap();
            assert_eq!(o3.canonical_id.as_deref(), Some("mem_2"));
            // Idempotent by id still holds for an invalid row.
            let again = s.add_memory(A, mem("mem_1", "port 8765")).await.unwrap();
            assert_eq!((again.id.as_str(), again.canonical_id), ("mem_1", None));
        }

        pub async fn add_keeps_valid_at_and_ignores_client_state(s: &dyn KnowledgeStore) {
            let mut m = mem("mem_1", "port 8765");
            m.valid_at = Some(1_700_000_500);
            m.deleted = true;
            m.deleted_at = Some(9);
            m.invalid_at = Some(9);
            m.superseded_by = Some("mem_x".into());
            s.add_memory(A, m).await.unwrap();
            let r = s.pull_memories(A, ALL, 0, 100).await.unwrap().remove(0);
            assert_eq!(r.valid_at, Some(1_700_000_500));
            assert!(!r.deleted);
            assert_eq!((r.deleted_at, r.invalid_at, r.superseded_by), (None, None, None));
        }

        pub async fn skill_versions_list_newest_first_without_files(s: &dyn KnowledgeStore) {
            for v in 1..=3 {
                s.push_skill(A, skill_at("x", &format!("v{v}"), v), v - 1).await.unwrap();
            }
            s.delete_skill(A, &Scope::global(), "x").await.unwrap(); // v4: delete marker
            s.purge_skill(A, &Scope::global(), "x", Some(vec![1])).await.unwrap();
            s.push_skill(B, skill("x", "b"), 0).await.unwrap();
            let vs = s.skill_versions(A, &Scope::global(), "x").await.unwrap();
            let got: Vec<(i64, i64, bool, bool)> =
                vs.iter().map(|v| (v.version, v.file_count, v.deleted, v.purged)).collect();
            assert_eq!(
                got,
                vec![(4, 0, true, false), (3, 1, false, false), (2, 1, false, false), (1, 0, true, true)]
            );
            assert_eq!(
                (vs[1].source_agent.as_str(), vs[1].source_machine.as_str(), vs[1].created_at),
                ("claude", "m1", 1_700_000_000)
            );
            assert!(s.skill_versions(A, &Scope::global(), "nope").await.unwrap().is_empty());
            assert!(s.skill_versions(A, &Scope::host("m1"), "x").await.unwrap().is_empty());
            assert_eq!(s.skill_versions(B, &Scope::global(), "x").await.unwrap().len(), 1);
        }

        pub async fn skill_version_returns_one_version(s: &dyn KnowledgeStore) {
            s.push_skill(A, skill("x", "v1"), 0).await.unwrap();
            s.push_skill(A, skill_at("x", "v2", 2), 1).await.unwrap();
            s.delete_skill(A, &Scope::global(), "x").await.unwrap(); // v3
            s.purge_skill(A, &Scope::global(), "x", Some(vec![1])).await.unwrap();
            let v2 = s.skill_version(A, &Scope::global(), "x", 2).await.unwrap().unwrap();
            assert_eq!((v2.version, v2.deleted, v2.purged), (2, false, false));
            assert_eq!(v2.files, skill_files("v2"));
            let v1 = s.skill_version(A, &Scope::global(), "x", 1).await.unwrap().unwrap();
            assert!(v1.purged && v1.deleted && v1.files == json!({}));
            let v3 = s.skill_version(A, &Scope::global(), "x", 3).await.unwrap().unwrap();
            assert!(v3.deleted && !v3.purged && v3.files == json!({}));
            assert!(s.skill_version(A, &Scope::global(), "x", 9).await.unwrap().is_none());
            assert!(s.skill_version(B, &Scope::global(), "x", 2).await.unwrap().is_none());
        }

        pub async fn delete_records_deleted_at(s: &dyn KnowledgeStore) {
            s.add_memory(A, mem("mem_1", "x")).await.unwrap();
            let before = chrono::Utc::now().timestamp();
            s.delete_memory(A, ALL, "mem_1").await.unwrap();
            let r = s.pull_memories(A, ALL, 0, 100).await.unwrap().remove(0);
            let at = r.deleted_at.expect("deleted_at set");
            assert!(r.deleted && at >= before && at <= before + 5);
            // A repeat delete keeps the first deletion time.
            s.delete_memory(A, ALL, "mem_1").await.unwrap();
            assert_eq!(s.pull_memories(A, ALL, 0, 100).await.unwrap()[0].deleted_at, Some(at));
            // Deleting an invalidated fact clears its text too.
            s.add_memory(A, mem("mem_2", "y")).await.unwrap();
            s.invalidate_memory(A, ALL, "mem_2", 7, None).await.unwrap();
            s.delete_memory(A, ALL, "mem_2").await.unwrap();
            let r2 = s
                .pull_memories(A, ALL, 0, 100)
                .await
                .unwrap()
                .into_iter()
                .find(|r| r.id == "mem_2")
                .unwrap();
            assert!(r2.deleted && r2.content.is_empty() && r2.deleted_at.is_some());
        }

        pub async fn concurrent_dedup_adds_converge(s: Arc<dyn KnowledgeStore>) {
            let mut handles = Vec::new();
            for i in 0..10 {
                let s = s.clone();
                handles.push(tokio::spawn(async move {
                    s.add_memory(A, mem(&format!("mem_{i}"), "same content"))
                        .await
                        .unwrap()
                }));
            }
            let mut outs = Vec::new();
            for h in handles {
                outs.push(h.await.unwrap());
            }
            let winners: Vec<&MemoryAddOutcome> =
                outs.iter().filter(|o| o.canonical_id.is_none()).collect();
            assert_eq!(winners.len(), 1, "{outs:?}");
            let winner = winners[0].id.clone();
            for o in &outs {
                if o.canonical_id.is_some() {
                    assert_eq!(o.canonical_id.as_deref(), Some(winner.as_str()));
                    assert_eq!(o.seq, winners[0].seq);
                }
            }
            let rows = s.pull_memories(A, ALL, 0, 100).await.unwrap();
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0].id, winner);

            // Concurrent adds of the same id all see one row.
            let mut handles = Vec::new();
            for _ in 0..10 {
                let s = s.clone();
                handles.push(tokio::spawn(async move {
                    s.add_memory(A, mem("mem_same", "other content"))
                        .await
                        .unwrap()
                }));
            }
            let mut outs = Vec::new();
            for h in handles {
                outs.push(h.await.unwrap());
            }
            assert!(
                outs.iter()
                    .all(|o| o == &outs[0] && o.canonical_id.is_none()),
                "{outs:?}"
            );
            assert_eq!(s.pull_memories(A, ALL, 0, 100).await.unwrap().len(), 2);
        }
    }

    // ───────────── in-memory ─────────────

    macro_rules! in_memory_tests {
        ($($name:ident),* $(,)?) => {
            $(
                #[tokio::test]
                async fn $name() {
                    let s = InMemoryKnowledgeStore::new();
                    scenarios::$name(&s).await;
                }
            )*
        };
    }

    in_memory_tests!(
        add_is_idempotent_by_id,
        add_dedups_to_canonical_id,
        add_after_delete_of_same_content_inserts,
        id_owned_by_other_account_is_rejected,
        delete_blanks_and_is_idempotent,
        pull_is_account_scoped_and_ordered,
        pull_respects_since_and_limit_cap,
        push_skill_preserves_sealed_version_with_atomic_cas,
        delete_skill_appends_tombstone,
        purge_selected_and_all_versions,
        seq_is_global_and_monotonic,
        invalidate_is_final_and_keeps_content,
        invalidate_unknown_deleted_or_foreign_is_a_noop,
        dedup_ignores_invalid_rows,
        add_keeps_valid_at_and_ignores_client_state,
        delete_records_deleted_at,
        skill_versions_list_newest_first_without_files,
        skill_version_returns_one_version,
    );

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn concurrent_skill_pushes_have_one_cas_winner() {
        scenarios::concurrent_skill_pushes_have_one_cas_winner(Arc::new(
            InMemoryKnowledgeStore::new(),
        ))
        .await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn cursor_pull_never_skips_rows() {
        scenarios::cursor_pull_never_skips_rows(Arc::new(InMemoryKnowledgeStore::new())).await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn concurrent_dedup_adds_converge() {
        scenarios::concurrent_dedup_adds_converge(Arc::new(InMemoryKnowledgeStore::new())).await;
    }

    #[tokio::test]
    async fn a_fact_added_again_under_the_new_key_replaces_the_old_one() {
        scenarios::a_fact_added_again_under_the_new_key_replaces_the_old_one(&InMemoryKnowledgeStore::new(), None).await;
    }

    #[tokio::test]
    async fn a_skill_version_the_new_key_already_has_stays() {
        scenarios::a_skill_version_the_new_key_already_has_stays(&InMemoryKnowledgeStore::new(), None).await;
    }

    #[tokio::test]
    async fn a_row_deleted_since_it_was_read_stays_deleted() {
        scenarios::a_row_deleted_since_it_was_read_stays_deleted(&InMemoryKnowledgeStore::new(), None).await;
    }

    // ───────────── Postgres (ignored; needs KNOWLEDGE_TEST_DATABASE_URL) ─────────────
    //
    // docker run --rm -d --name ks-test-pg -e POSTGRES_PASSWORD=pw -p 55432:5432 postgres:16
    // KNOWLEDGE_TEST_DATABASE_URL=postgres://postgres:pw@localhost:55432/postgres \
    //   cargo test knowledge_store -- --ignored

    use crate::test_database::TestDatabase;

    async fn fresh_pg() -> (TestDatabase, PgKnowledgeStore) {
        let database = TestDatabase::migrated("KNOWLEDGE_TEST_DATABASE_URL", 12).await;
        let store = PgKnowledgeStore::new(database.pool.clone());
        (database, store)
    }

    macro_rules! pg_tests {
        ($($name:ident),* $(,)?) => {
            mod postgres {
                use super::*;
                $(
                    #[tokio::test]
                    #[ignore]
                    async fn $name() {
                        let (database, s) = fresh_pg().await;
                        scenarios::$name(&s).await;
                        database.cleanup().await;
                    }
                )*

                #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
                #[ignore]
                async fn concurrent_skill_pushes_have_one_cas_winner() {
                    let (database, s) = fresh_pg().await;
                    scenarios::concurrent_skill_pushes_have_one_cas_winner(Arc::new(s)).await;
                    database.cleanup().await;
                }

                #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
                #[ignore]
                async fn cursor_pull_never_skips_rows() {
                    let (database, s) = fresh_pg().await;
                    scenarios::cursor_pull_never_skips_rows(Arc::new(s)).await;
                    database.cleanup().await;
                }

                #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
                #[ignore]
                async fn concurrent_dedup_adds_converge() {
                    let (database, s) = fresh_pg().await;
                    scenarios::concurrent_dedup_adds_converge(Arc::new(s)).await;
                    database.cleanup().await;
                }

                #[tokio::test]
                #[ignore]
                async fn a_fact_added_again_under_the_new_key_replaces_the_old_one() {
                    let (database, s) = fresh_pg().await;
                    scenarios::a_fact_added_again_under_the_new_key_replaces_the_old_one(&s, Some(&database.pool)).await;
                    database.cleanup().await;
                }

                #[tokio::test]
                #[ignore]
                async fn a_skill_version_the_new_key_already_has_stays() {
                    let (database, s) = fresh_pg().await;
                    scenarios::a_skill_version_the_new_key_already_has_stays(&s, Some(&database.pool)).await;
                    database.cleanup().await;
                }

                #[tokio::test]
                #[ignore]
                async fn a_row_deleted_since_it_was_read_stays_deleted() {
                    let (database, s) = fresh_pg().await;
                    scenarios::a_row_deleted_since_it_was_read_stays_deleted(&s, Some(&database.pool)).await;
                    database.cleanup().await;
                }

                #[tokio::test]
                #[ignore]
                async fn pg_backend_name_and_health() {
                    let (database, s) = fresh_pg().await;
                    assert_eq!(s.backend_name(), "postgres");
                    assert!(s.health_check().await.is_ok());
                    database.cleanup().await;
                }
            }
        };
    }

    pg_tests!(
        add_is_idempotent_by_id,
        add_dedups_to_canonical_id,
        add_after_delete_of_same_content_inserts,
        id_owned_by_other_account_is_rejected,
        delete_blanks_and_is_idempotent,
        pull_is_account_scoped_and_ordered,
        pull_respects_since_and_limit_cap,
        push_skill_preserves_sealed_version_with_atomic_cas,
        delete_skill_appends_tombstone,
        purge_selected_and_all_versions,
        seq_is_global_and_monotonic,
        invalidate_is_final_and_keeps_content,
        invalidate_unknown_deleted_or_foreign_is_a_noop,
        dedup_ignores_invalid_rows,
        add_keeps_valid_at_and_ignores_client_state,
        delete_records_deleted_at,
        skill_versions_list_newest_first_without_files,
        skill_version_returns_one_version,
    );

    /// 0004 on pre-1.1 data: deleted rows get `deleted_at` (the migration
    /// time), live rows stay NULL, `deleted` is gone, and the dedup index
    /// only covers valid, undeleted rows.
    #[tokio::test]
    #[ignore]
    async fn postgres_migration_0004_backfills_deleted_at_and_drops_deleted() {
        use sqlx::Executor;
        let database = TestDatabase::new("KNOWLEDGE_TEST_DATABASE_URL", 2).await;
        let pool = database.pool.clone();
        pool.execute(include_str!("../migrations/0002_knowledge.sql")).await.unwrap();
        pool.execute(
            "INSERT INTO memories (id, account_id, scope, content, content_hash, source_agent, \
             source_machine, created_at, deleted) VALUES \
             ('m_live', 'acct', 'global', 'x', 'hx', 'cli', 'm', 1, false), \
             ('m_gone', 'acct', 'global', '', '', 'cli', 'm', 1, true)",
        )
        .await
        .unwrap();
        let before = chrono::Utc::now().timestamp();
        pool.execute(include_str!("../migrations/0004_memory_validity.sql")).await.unwrap();
        let rows: Vec<(String, Option<i64>, Option<i64>, Option<i64>, Option<String>)> =
            sqlx::query_as(
                "SELECT id, deleted_at, valid_at, invalid_at, superseded_by FROM memories ORDER BY id",
            )
            .fetch_all(&pool)
            .await
            .unwrap();
        assert_eq!(rows[0].0, "m_gone");
        assert!(rows[0].1.unwrap() >= before - 5, "{:?}", rows[0]);
        assert_eq!(rows[1], ("m_live".to_string(), None, None, None, None));
        let has_deleted: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM information_schema.columns \
             WHERE table_schema = current_schema() AND table_name = 'memories' AND column_name = 'deleted')",
        )
        .fetch_one(&pool)
        .await
        .unwrap();
        assert!(!has_deleted);
        let pred: String = sqlx::query_scalar(
            "SELECT pg_get_expr(indpred, indrelid) FROM pg_index \
             WHERE indexrelid = 'memories_dedup'::regclass",
        )
        .fetch_one(&pool)
        .await
        .unwrap();
        assert!(
            pred.contains("deleted_at IS NULL") && pred.contains("invalid_at IS NULL"),
            "{pred}"
        );
        database.cleanup().await;
    }

    #[tokio::test]
    async fn in_memory_backend_name_and_health() {
        let s = InMemoryKnowledgeStore::new();
        assert_eq!(s.backend_name(), "memory");
        assert!(s.health_check().await.is_ok());
    }

    #[test]
    fn wire_rows_match_client_json() {
        // Client-shaped JSON with the optional fields omitted.
        let m: MemoryRow = serde_json::from_value(json!({
            "id": "mem_1", "scope": "global", "content": "use pnpm",
            "content_hash": "abc", "confidence": "high", "source_agent": "claude",
            "source_machine": "m1", "created_at": 1700000000
        }))
        .unwrap();
        assert_eq!(
            (&m.scope, m.deleted, m.seq),
            (&Scope::global(), false, 0)
        );
        assert_eq!(
            (m.deleted_at, m.valid_at, m.invalid_at, m.superseded_by.clone()),
            (None, None, None, None)
        );
        let v = serde_json::to_value(&m).unwrap();
        let mut keys: Vec<&String> = v.as_object().unwrap().keys().collect();
        keys.sort();
        assert_eq!(
            keys,
            vec![
                "confidence",
                "content",
                "content_hash",
                "created_at",
                "deleted",
                "deleted_at",
                "host",
                "id",
                "invalid_at",
                "project",
                "repo",
                "scope",
                "seq",
                "source_agent",
                "source_machine",
                "superseded_by",
                "valid_at"
            ]
        );

        let s: SkillRow = serde_json::from_value(json!({
            "scope": "global", "name": "x", "version": 3,
            "files": {"SKILL.md": "aGk=", "a/b.sh": ""}, "content_hash": "h",
            "source_agent": "claude", "source_machine": "m1", "created_at": 1700000000
        }))
        .unwrap();
        assert_eq!(
            (&s.scope, s.deleted, s.seq, s.version),
            (&Scope::global(), false, 0, 3)
        );
        assert!(!s.purged, "purged is never read from the wire");
        assert_eq!(s.files, json!({"SKILL.md": "aGk=", "a/b.sh": ""}));
        let v = serde_json::to_value(&s).unwrap();
        let mut keys: Vec<&String> = v.as_object().unwrap().keys().collect();
        keys.sort();
        assert_eq!(
            keys,
            vec![
                "content_hash",
                "created_at",
                "deleted",
                "files",
                "host",
                "name",
                "project",
                "repo",
                "scope",
                "seq",
                "source_agent",
                "source_machine",
                "version"
            ]
        );
    }
}
