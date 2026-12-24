//! Account registration and explicit Astation data grouping.
//!
//! Device identity remains in `identity_store`; this layer only maps a
//! verified Astation id to the data account used by memory, skills and vaults.

use async_trait::async_trait;
use serde::Serialize;
use std::collections::HashMap;
use std::sync::Arc;
use tokio::sync::Mutex;
use uuid::Uuid;

use crate::identity_store::REVOKED_PUBLIC_KEY;
use crate::remote_api::recovery::manager_accounts;
use crate::account_identity::{configured_verifier, VerifiedIdentity, LEGACY_ISSUER};
use crate::encryption::{finish, transition, EncryptionState, Refused, Step};
use atem_client::account_key::KeyMode;
use crate::knowledge_store::{
    postgres_encryption_counts as postgres_knowledge_counts, KnowledgeStore, PgKnowledgeStore,
};
use crate::vault_store::{
    postgres_encryption_counts as postgres_vault_counts, PgVaultStore, VaultStore,
};

pub const ONLINE_WINDOW_SECS: i64 = 10 * 60;
pub const ONLINE_REQUEST_TTL_SECS: i64 = 10 * 60;
pub const DELAYED_MERGE_WAIT_SECS: i64 = 24 * 60 * 60;
pub const DELAYED_MERGE_EXPIRY_SECS: i64 = 48 * 60 * 60;
pub const FRESH_SIGN_IN_SECS: i64 = 5 * 60;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedAccount {
    /// Durable login principal, not a bare OIDC subject. Legacy values are retained.
    pub subject: String,
    pub authenticated_at: Option<i64>,
}

#[derive(Debug)]
pub enum VerifyError {
    Unavailable(String),
    Rejected,
    InvalidResponse,
    InsufficientScope,
    MissingBearer,
    MalformedBearer,
}

impl std::fmt::Display for VerifyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Unavailable(message) => write!(f, "Account identity verification unavailable: {message}"),
            Self::Rejected => write!(f, "Account access token was rejected"),
            Self::InvalidResponse => write!(f, "Account identity response is invalid"),
            Self::InsufficientScope => write!(f, "The access token lacks the required scope"),
            Self::MissingBearer => write!(f, "A Bearer access token is required"),
            Self::MalformedBearer => write!(f, "The Authorization header is malformed"),
        }
    }
}

#[async_trait]
pub trait AccountIdentityVerifier: Send + Sync {
    async fn verify(&self, access_token: &str) -> Result<VerifiedIdentity, VerifyError>;
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct AccountDevice {
    pub astation_id: String,
    pub label: String,
    pub data_account: String,
    pub registered_at: i64,
    pub last_seen_at: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MergeMode {
    Online,
    Delayed,
}

impl MergeMode {
    fn as_str(self) -> &'static str {
        match self {
            Self::Online => "online",
            Self::Delayed => "delayed",
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct MergeRequest {
    pub request_id: String,
    pub requester_astation_id: String,
    pub target_astation_id: String,
    pub mode: String,
    pub created_at: i64,
    pub ready_at: Option<i64>,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct MergeOutcome {
    pub request_id: String,
    pub data_account: String,
    pub astation_ids: Vec<String>,
}

#[derive(Debug)]
pub enum AccountError {
    Db(String),
    NotRegistered,
    NotSameUser,
    AlreadyGrouped,
    WouldOrphanGroup,
    InvalidRequest,
    IdentityChangeRequiresMigration,
    RequestExpired,
    EncryptionMismatch,
}

impl std::fmt::Display for AccountError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Db(message) => write!(f, "database error: {message}"),
            Self::NotRegistered => write!(f, "Astation is not registered to an account"),
            Self::IdentityChangeRequiresMigration => write!(f, "This Astation has an existing account binding. An explicit verified account migration is required; its data and keys were retained."),
            Self::NotSameUser => write!(f, "Astations are not registered to the same account"),
            Self::AlreadyGrouped => write!(f, "Astations already share a data account"),
            Self::WouldOrphanGroup => write!(
                f,
                "the last Astation in a shared group cannot leave or be removed"
            ),
            Self::InvalidRequest => write!(f, "merge request is not pending for this Astation"),
            Self::RequestExpired => write!(f, "merge request expired"),
            Self::EncryptionMismatch => write!(
                f,
                "data accounts use different encryption modes or keys; reconcile them before merging"
            ),
        }
    }
}

#[async_trait]
pub trait AccountStore: Send + Sync {
    fn backend_name(&self) -> &'static str;

    async fn verify_access_token(
        &self,
        access_token: &str,
    ) -> Result<VerifiedAccount, VerifyError>;

    /// Read an existing issuer-scoped binding after the caller authenticates
    /// that identity. This lookup never enrolls an identity or aliases a subject.
    async fn principal_for_identity(
        &self,
        issuer: &str,
        subject: &str,
    ) -> Result<Option<String>, AccountError>;

    async fn resolve_data_account(&self, astation_id: &str) -> Result<String, AccountError>;

    async fn subject_for_astation(
        &self,
        astation_id: &str,
    ) -> Result<Option<String>, AccountError>;

    async fn register(
        &self,
        astation_id: &str,
        agora_user: &str,
        label: &str,
        now: i64,
    ) -> Result<(), AccountError>;

    async fn touch(&self, astation_id: &str, now: i64) -> Result<(), AccountError>;

    async fn list_for_astation(
        &self,
        astation_id: &str,
    ) -> Result<(Vec<AccountDevice>, Vec<MergeRequest>), AccountError>;

    async fn start_merge(
        &self,
        requester: &str,
        target: &str,
        mode: MergeMode,
        now: i64,
    ) -> Result<MergeRequest, AccountError>;

    async fn approve_merge(
        &self,
        approver: &str,
        request_id: &str,
        now: i64,
    ) -> Result<MergeOutcome, AccountError>;

    async fn cancel_merge(
        &self,
        astation_id: &str,
        request_id: &str,
    ) -> Result<(), AccountError>;

    async fn complete_due_merges(&self, now: i64) -> Result<Vec<MergeOutcome>, AccountError>;

    async fn leave_group(&self, astation_id: &str) -> Result<(), AccountError>;

    async fn remove_astation(
        &self,
        requester: &str,
        target: &str,
        now: i64,
    ) -> Result<(), AccountError>;

    /// The replica only moves with a verified `atem-account-state-v2`
    /// (`apply_key_state`, in the device list's transaction).
    async fn encryption_state(
        &self,
        data_account: &str,
    ) -> Result<EncryptionState, AccountError>;
}

#[derive(Clone)]
struct AccountRec {
    agora_user: String,
    label: String,
    data_account: String,
    registered_at: i64,
    last_seen_at: i64,
}

#[derive(Clone)]
struct RequestRec {
    request: MergeRequest,
    agora_user: String,
    status: &'static str,
}

#[derive(Default)]
struct InMemoryState {
    accounts: HashMap<String, AccountRec>,
    requests: HashMap<String, RequestRec>,
    encryption: HashMap<String, EncryptionState>,
    identities: HashMap<(String, String), String>,
}

pub struct InMemoryAccountStore {
    state: Mutex<InMemoryState>,
    knowledge: Arc<dyn KnowledgeStore>,
    vault: Arc<dyn VaultStore>,
    verifier: Arc<dyn AccountIdentityVerifier>,
}

impl InMemoryAccountStore {
    pub fn new(knowledge: Arc<dyn KnowledgeStore>, vault: Arc<dyn VaultStore>) -> Self {
        Self::with_verifier(knowledge, vault, configured_verifier())
    }

    pub fn with_verifier(
        knowledge: Arc<dyn KnowledgeStore>,
        vault: Arc<dyn VaultStore>,
        verifier: Arc<dyn AccountIdentityVerifier>,
    ) -> Self {
        Self {
            state: Mutex::new(InMemoryState::default()),
            knowledge,
            vault,
            verifier,
        }
    }

    async fn complete_request(
        &self,
        request_id: &str,
        approver: Option<&str>,
        now: i64,
    ) -> Result<MergeOutcome, AccountError> {
        let (sources, target_account, preferred_source, user) = {
            let state = self.state.lock().await;
            let stored = state.requests.get(request_id).ok_or(AccountError::InvalidRequest)?;
            if stored.status != "pending" {
                return Err(AccountError::InvalidRequest);
            }
            if now >= stored.request.expires_at {
                return Err(AccountError::RequestExpired);
            }
            let requester = state
                .accounts
                .get(&stored.request.requester_astation_id)
                .ok_or(AccountError::NotRegistered)?;
            let target = state
                .accounts
                .get(&stored.request.target_astation_id)
                .ok_or(AccountError::NotRegistered)?;
            if requester.agora_user != target.agora_user || requester.agora_user != stored.agora_user {
                return Err(AccountError::NotSameUser);
            }
            if let Some(approver) = approver {
                let approving = state.accounts.get(approver).ok_or(AccountError::NotRegistered)?;
                if stored.request.mode != "online"
                    || approving.agora_user != stored.agora_user
                    || approving.data_account != target.data_account
                {
                    return Err(AccountError::InvalidRequest);
                }
            } else if stored.request.mode != "delayed"
                || stored.request.ready_at.is_none_or(|ready| now < ready)
            {
                return Err(AccountError::InvalidRequest);
            }
            let destination = choose_group(&target.data_account, &requester.data_account);
            ensure_encryption_compatible(&state.encryption, &[
                requester.data_account.clone(),
                target.data_account.clone(),
            ])?;
            (
                dedup_strings(vec![requester.data_account.clone(), target.data_account.clone()]),
                destination,
                target.data_account.clone(),
                stored.agora_user.clone(),
            )
        };

        self.knowledge
            .merge_accounts(&sources, &target_account, &preferred_source)
            .await
            .map_err(|error| AccountError::Db(error.to_string()))?;
        self.vault
            .merge_accounts(&sources, &target_account)
            .await
            .map_err(|error| AccountError::Db(error.to_string()))?;

        let mut state = self.state.lock().await;
        let encryption = compatible_encryption_state(&state.encryption, &sources)?;
        for source in &sources {
            state.encryption.remove(source);
        }
        if let Some(mut encryption) = encryption {
            encryption.data_account = target_account.clone();
            state.encryption.insert(target_account.clone(), encryption);
        }
        for account in state.accounts.values_mut() {
            if account.agora_user == user && sources.contains(&account.data_account) {
                account.data_account = target_account.clone();
            }
        }
        let stored = state.requests.get_mut(request_id).ok_or(AccountError::InvalidRequest)?;
        stored.status = "completed";
        let mut astation_ids: Vec<String> = state
            .accounts
            .iter()
            .filter(|(_, account)| account.agora_user == user && account.data_account == target_account)
            .map(|(id, _)| id.clone())
            .collect();
        astation_ids.sort();
        Ok(MergeOutcome {
            request_id: request_id.to_string(),
            data_account: target_account,
            astation_ids,
        })
    }

    async fn complete_available_requests(
        &self,
        request_ids: Vec<String>,
        now: i64,
    ) -> Result<Vec<MergeOutcome>, AccountError> {
        let mut outcomes = Vec::new();
        for id in request_ids {
            match self.complete_request(&id, None, now).await {
                Ok(outcome) => outcomes.push(outcome),
                // Another task may cancel or expire a request after the due
                // list is captured. Keep processing the independent entries.
                Err(AccountError::InvalidRequest | AccountError::RequestExpired) => {}
                Err(error) => return Err(error),
            }
        }
        Ok(outcomes)
    }
}

impl Default for InMemoryAccountStore {
    fn default() -> Self {
        Self::new(
            Arc::new(crate::knowledge_store::InMemoryKnowledgeStore::new()),
            Arc::new(crate::vault_store::InMemoryVaultStore::new()),
        )
    }
}

fn choose_group(target: &str, requester: &str) -> String {
    if target.starts_with("group-") {
        target.to_string()
    } else if requester.starts_with("group-") {
        requester.to_string()
    } else {
        format!("group-{}", Uuid::new_v4())
    }
}

fn dedup_strings(mut values: Vec<String>) -> Vec<String> {
    values.sort();
    values.dedup();
    values
}

fn compatible_encryption_state(
    encryption: &HashMap<String, EncryptionState>,
    sources: &[String],
) -> Result<Option<EncryptionState>, AccountError> {
    let mut expected: Option<(String, Option<String>)> = None;
    let mut encrypted = None;
    for source in sources {
        let state = encryption
            .get(source)
            .cloned()
            .unwrap_or_else(|| EncryptionState::off(source));
        let identity = (state.mode.clone(), state.kid.clone());
        if expected.as_ref().is_some_and(|value| value != &identity) {
            return Err(AccountError::EncryptionMismatch);
        }
        expected = Some(identity);
        if state.mode != "off" {
            encrypted = Some(state);
        }
    }
    Ok(encrypted)
}

fn ensure_encryption_compatible(
    encryption: &HashMap<String, EncryptionState>,
    sources: &[String],
) -> Result<(), AccountError> {
    compatible_encryption_state(encryption, sources).map(|_| ())
}

fn new_request(
    requester: &str,
    target: &str,
    mode: MergeMode,
    now: i64,
) -> MergeRequest {
    let (ready_at, expires_at) = match mode {
        MergeMode::Online => (None, now + ONLINE_REQUEST_TTL_SECS),
        MergeMode::Delayed => (
            Some(now + DELAYED_MERGE_WAIT_SECS),
            now + DELAYED_MERGE_EXPIRY_SECS,
        ),
    };
    MergeRequest {
        request_id: Uuid::new_v4().to_string(),
        requester_astation_id: requester.to_string(),
        target_astation_id: target.to_string(),
        mode: mode.as_str().to_string(),
        created_at: now,
        ready_at,
        expires_at,
    }
}

#[async_trait]
impl AccountStore for InMemoryAccountStore {
    fn backend_name(&self) -> &'static str {
        "memory"
    }

    async fn verify_access_token(
        &self,
        access_token: &str,
    ) -> Result<VerifiedAccount, VerifyError> {
        let identity = self.verifier.verify(access_token).await?;
        let candidate = if identity.issuer == LEGACY_ISSUER { identity.subject.clone() }
            else { format!("principal-{}", Uuid::new_v4()) };
        let subject = self.state.lock().await.identities.entry((identity.issuer, identity.subject))
            .or_insert(candidate).clone();
        Ok(VerifiedAccount { subject, authenticated_at: identity.authenticated_at })
    }

    async fn principal_for_identity(
        &self,
        issuer: &str,
        subject: &str,
    ) -> Result<Option<String>, AccountError> {
        Ok(self.state.lock().await.identities.get(&(issuer.into(), subject.into())).cloned())
    }

    async fn resolve_data_account(&self, astation_id: &str) -> Result<String, AccountError> {
        let state = self.state.lock().await;
        Ok(state
            .accounts
            .get(astation_id)
            .map(|account| account.data_account.clone())
            .unwrap_or_else(|| astation_id.to_string()))
    }

    async fn subject_for_astation(
        &self,
        astation_id: &str,
    ) -> Result<Option<String>, AccountError> {
        Ok(self
            .state
            .lock()
            .await
            .accounts
            .get(astation_id)
            .map(|account| account.agora_user.clone()))
    }

    async fn register(
        &self,
        astation_id: &str,
        agora_user: &str,
        label: &str,
        now: i64,
    ) -> Result<(), AccountError> {
        let mut state = self.state.lock().await;
        if let Some(existing) = state.accounts.get(astation_id) {
            if existing.agora_user != agora_user {
                return Err(AccountError::IdentityChangeRequiresMigration);
            }
            let account = state.accounts.get_mut(astation_id).expect("account checked above");
            account.agora_user = agora_user.to_string();
            account.label = label.to_string();
            account.last_seen_at = now;
        } else {
            state.accounts.insert(
                astation_id.to_string(),
                AccountRec {
                    agora_user: agora_user.to_string(),
                    label: label.to_string(),
                    data_account: astation_id.to_string(),
                    registered_at: now,
                    last_seen_at: now,
                },
            );
        }
        Ok(())
    }

    async fn touch(&self, astation_id: &str, now: i64) -> Result<(), AccountError> {
        if let Some(account) = self.state.lock().await.accounts.get_mut(astation_id) {
            account.last_seen_at = now;
        }
        Ok(())
    }

    async fn list_for_astation(
        &self,
        astation_id: &str,
    ) -> Result<(Vec<AccountDevice>, Vec<MergeRequest>), AccountError> {
        let state = self.state.lock().await;
        let user = &state
            .accounts
            .get(astation_id)
            .ok_or(AccountError::NotRegistered)?
            .agora_user;
        let mut devices: Vec<AccountDevice> = state
            .accounts
            .iter()
            .filter(|(_, account)| &account.agora_user == user)
            .map(|(id, account)| AccountDevice {
                astation_id: id.clone(),
                label: account.label.clone(),
                data_account: account.data_account.clone(),
                registered_at: account.registered_at,
                last_seen_at: account.last_seen_at,
            })
            .collect();
        devices.sort_by_key(|device| (device.registered_at, device.astation_id.clone()));
        let mut requests: Vec<MergeRequest> = state
            .requests
            .values()
            .filter(|request| request.agora_user == *user && request.status == "pending")
            .map(|request| request.request.clone())
            .collect();
        requests.sort_by_key(|request| request.created_at);
        Ok((devices, requests))
    }

    async fn start_merge(
        &self,
        requester: &str,
        target: &str,
        mode: MergeMode,
        now: i64,
    ) -> Result<MergeRequest, AccountError> {
        let mut state = self.state.lock().await;
        let requester_account = state.accounts.get(requester).ok_or(AccountError::NotRegistered)?;
        let target_account = state.accounts.get(target).ok_or(AccountError::NotRegistered)?;
        if requester_account.agora_user != target_account.agora_user {
            return Err(AccountError::NotSameUser);
        }
        if requester_account.data_account == target_account.data_account {
            return Err(AccountError::AlreadyGrouped);
        }
        let user = requester_account.agora_user.clone();
        let request = new_request(requester, target, mode, now);
        state.requests.insert(
            request.request_id.clone(),
            RequestRec {
                request: request.clone(),
                agora_user: user,
                status: "pending",
            },
        );
        Ok(request)
    }

    async fn approve_merge(
        &self,
        approver: &str,
        request_id: &str,
        now: i64,
    ) -> Result<MergeOutcome, AccountError> {
        self.complete_request(request_id, Some(approver), now).await
    }

    async fn cancel_merge(
        &self,
        astation_id: &str,
        request_id: &str,
    ) -> Result<(), AccountError> {
        let mut state = self.state.lock().await;
        let user = state
            .accounts
            .get(astation_id)
            .ok_or(AccountError::NotRegistered)?
            .agora_user
            .clone();
        let request = state.requests.get_mut(request_id).ok_or(AccountError::InvalidRequest)?;
        if request.agora_user != user || request.status != "pending" {
            return Err(AccountError::InvalidRequest);
        }
        request.status = "cancelled";
        Ok(())
    }

    async fn complete_due_merges(&self, now: i64) -> Result<Vec<MergeOutcome>, AccountError> {
        let mut ids: Vec<String> = {
            let mut state = self.state.lock().await;
            for request in state.requests.values_mut() {
                if request.status == "pending" && now >= request.request.expires_at {
                    request.status = "expired";
                }
            }
            state
                .requests
                .values()
                .filter(|request| {
                    request.status == "pending"
                        && request.request.mode == "delayed"
                        && request.request.ready_at.is_some_and(|ready| now >= ready)
                })
                .map(|request| request.request.request_id.clone())
                .collect()
        };
        ids.sort();
        self.complete_available_requests(ids, now).await
    }

    async fn leave_group(&self, astation_id: &str) -> Result<(), AccountError> {
        let mut state = self.state.lock().await;
        let data_account = state
            .accounts
            .get(astation_id)
            .ok_or(AccountError::NotRegistered)?
            .data_account
            .clone();
        if data_account.starts_with("group-")
            && state
                .accounts
                .values()
                .filter(|account| account.data_account == data_account)
                .count()
                == 1
        {
            return Err(AccountError::WouldOrphanGroup);
        }
        let account = state.accounts.get_mut(astation_id).expect("account checked above");
        account.data_account = astation_id.to_string();
        Ok(())
    }

    async fn remove_astation(
        &self,
        requester: &str,
        target: &str,
        _now: i64,
    ) -> Result<(), AccountError> {
        if requester == target {
            return Err(AccountError::InvalidRequest);
        }
        let mut state = self.state.lock().await;
        let requester_user = state
            .accounts
            .get(requester)
            .ok_or(AccountError::NotRegistered)?
            .agora_user
            .clone();
        let target_user = state
            .accounts
            .get(target)
            .ok_or(AccountError::NotRegistered)?
            .agora_user
            .clone();
        if requester_user != target_user {
            return Err(AccountError::NotSameUser);
        }
        let target_data_account = &state
            .accounts
            .get(target)
            .expect("target checked above")
            .data_account;
        if target_data_account.starts_with("group-")
            && state
                .accounts
                .values()
                .filter(|account| &account.data_account == target_data_account)
                .count()
                == 1
        {
            return Err(AccountError::WouldOrphanGroup);
        }
        state.accounts.remove(target);
        state.requests.retain(|_, request| {
            request.request.requester_astation_id != target
                && request.request.target_astation_id != target
        });
        Ok(())
    }

    async fn encryption_state(
        &self,
        data_account: &str,
    ) -> Result<EncryptionState, AccountError> {
        let mut encryption = self
            .state
            .lock()
            .await
            .encryption
            .get(data_account)
            .cloned()
            .unwrap_or_else(|| EncryptionState::off(data_account));
        let mut counts = self
            .knowledge
            .encryption_counts(data_account, encryption.kid.as_deref())
            .await
            .map_err(|error| AccountError::Db(error.to_string()))?;
        counts.add(
            self.vault
                .encryption_counts(data_account, encryption.kid.as_deref())
                .await
                .map_err(|error| AccountError::Db(error.to_string()))?,
        );
        encryption.plaintext_fields = counts.plaintext;
        encryption.ciphertext_fields = counts.ciphertext;
        encryption.obsolete_fields = counts.obsolete;
        Ok(encryption)
    }

}

/// Device lists are PostgreSQL only, so in memory only tests move the replica.
#[cfg(test)]
impl InMemoryAccountStore {
    pub(crate) async fn set_key_state(
        &self,
        data_account: &str,
        mode: KeyMode,
        kid: &str,
        listed: usize,
        now: i64,
    ) -> Result<Result<EncryptionState, Refused>, AccountError> {
        let current = self.encryption_state(data_account).await?;
        let next = match transition(&current, mode, kid, listed, now) {
            Err(refused) => return Ok(Err(refused)),
            Ok(Step::Keep) => return Ok(Ok(current)),
            Ok(Step::Set(next)) => next,
            Ok(Step::Finish(next)) => {
                let mut counts = self.knowledge.encryption_counts(data_account, Some(kid)).await
                    .map_err(|error| AccountError::Db(error.to_string()))?;
                counts.add(self.vault.encryption_counts(data_account, Some(kid)).await
                    .map_err(|error| AccountError::Db(error.to_string()))?);
                // No device list in memory: every kid with fields counts as listed.
                let every: Vec<String> = counts.obsolete_kids.keys().cloned().collect();
                match finish(next, counts, &every, false) {
                    Ok(next) => next,
                    Err(refused) => return Ok(Err(refused)),
                }
            }
        };
        self.state.lock().await.encryption.insert(data_account.to_string(), next.clone());
        Ok(Ok(next))
    }
}

pub struct PgAccountStore {
    room_ownership: Option<(String, String)>,
    pool: sqlx::PgPool,
    verifier: Arc<dyn AccountIdentityVerifier>,
}

impl PgAccountStore {
    #[cfg(test)]
    pub(crate) fn with_verifier(pool: sqlx::PgPool, verifier: Arc<dyn AccountIdentityVerifier>) -> Self {
        Self { room_ownership: None, pool, verifier }
    }

    pub fn new(pool: sqlx::PgPool) -> Self {
        Self::for_station(pool, None)
    }

    pub(crate) fn for_station(pool: sqlx::PgPool, room_ownership: Option<(String, String)>) -> Self {
        Self {
            room_ownership,
            pool,
            verifier: configured_verifier(),
        }
    }

    async fn complete_request(
        &self,
        request_id: &str,
        approver: Option<&str>,
        now: i64,
    ) -> Result<MergeOutcome, AccountError> {
        let mut tx = self.pool.begin().await.map_err(db_err)?;
        let request: PgMergeRequest = sqlx::query_as(
            "SELECT request_id, agora_user, requester_astation_id, target_astation_id, mode, \
             status, created_at, ready_at, expires_at FROM account_merge_requests \
             WHERE request_id = $1 FOR UPDATE",
        )
        .bind(request_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?
        .ok_or(AccountError::InvalidRequest)?;
        if request.status != "pending" {
            return Err(AccountError::InvalidRequest);
        }
        if now >= request.expires_at {
            sqlx::query("UPDATE account_merge_requests SET status = 'expired' WHERE request_id = $1")
                .bind(request_id)
                .execute(&mut *tx)
                .await
                .map_err(db_err)?;
            tx.commit().await.map_err(db_err)?;
            return Err(AccountError::RequestExpired);
        }
        if approver.is_none()
            && (request.mode != "delayed" || request.ready_at.is_none_or(|ready| now < ready))
        {
            return Err(AccountError::InvalidRequest);
        }

        // Every mapping mutation for one Agora user takes this lock before
        // row locks. This prevents reverse-order merge/remove requests from
        // deadlocking while they touch overlapping Astation rows.
        lock_agora_user(&mut tx, &request.agora_user).await?;
        let requester: PgAccount = load_account(&mut tx, &request.requester_astation_id).await?;
        let target: PgAccount = load_account(&mut tx, &request.target_astation_id).await?;
        if requester.agora_user != target.agora_user || requester.agora_user != request.agora_user {
            return Err(AccountError::NotSameUser);
        }
        if let Some(approver) = approver {
            let approving = load_account(&mut tx, approver).await?;
            if request.mode != "online"
                || approving.agora_user != request.agora_user
                || approving.data_account != target.data_account
            {
                return Err(AccountError::InvalidRequest);
            }
        }

        let destination = choose_group(&target.data_account, &requester.data_account);
        let preferred_source = target.data_account.clone();
        let sources = dedup_strings(vec![requester.data_account, target.data_account]);
        for source in &sources {
            lock_data_account(&mut tx, source).await?;
        }
        merge_postgres_encryption(&mut tx, &sources, &destination).await?;
        merge_postgres_data(
            &mut tx,
            &sources,
            &destination,
            &preferred_source,
            now,
        )
        .await?;
        sqlx::query(
            "UPDATE astation_accounts SET data_account = $1 \
             WHERE agora_user = $2 AND data_account = ANY($3)",
        )
        .bind(&destination)
        .bind(&request.agora_user)
        .bind(&sources)
        .execute(&mut *tx)
        .await
        .map_err(db_err)?;
        sqlx::query(
            "UPDATE account_merge_requests SET status = 'completed', completed_at = $2 \
             WHERE request_id = $1",
        )
        .bind(request_id)
        .bind(now)
        .execute(&mut *tx)
        .await
        .map_err(db_err)?;
        let mut astation_ids: Vec<String> = sqlx::query_scalar(
            "SELECT astation_id FROM astation_accounts WHERE agora_user = $1 AND data_account = $2 \
             ORDER BY astation_id",
        )
        .bind(&request.agora_user)
        .bind(&destination)
        .fetch_all(&mut *tx)
        .await
        .map_err(db_err)?;
        astation_ids.sort();
        tx.commit().await.map_err(db_err)?;
        Ok(MergeOutcome {
            request_id: request_id.to_string(),
            data_account: destination,
            astation_ids,
        })
    }
}

fn db_err(error: sqlx::Error) -> AccountError {
    AccountError::Db(error.to_string())
}

#[derive(sqlx::FromRow)]
struct PgAccount {
    agora_user: String,
    data_account: String,
}

#[derive(sqlx::FromRow)]
struct PgMergeRequest {
    request_id: String,
    agora_user: String,
    requester_astation_id: String,
    target_astation_id: String,
    mode: String,
    status: String,
    created_at: i64,
    ready_at: Option<i64>,
    expires_at: i64,
}

#[derive(sqlx::FromRow)]
struct PgEncryptionState {
    data_account: String,
    mode: String,
    kid: String,
    enabled_at: Option<i64>,
    updated_at: i64,
}

impl From<PgEncryptionState> for EncryptionState {
    fn from(state: PgEncryptionState) -> Self {
        Self {
            data_account: state.data_account,
            mode: state.mode,
            kid: Some(state.kid),
            enabled_at: state.enabled_at,
            updated_at: state.updated_at,
            plaintext_fields: 0,
            ciphertext_fields: 0,
            obsolete_fields: 0,
        }
    }
}

impl PgMergeRequest {
    fn public(&self) -> MergeRequest {
        MergeRequest {
            request_id: self.request_id.clone(),
            requester_astation_id: self.requester_astation_id.clone(),
            target_astation_id: self.target_astation_id.clone(),
            mode: self.mode.clone(),
            created_at: self.created_at,
            ready_at: self.ready_at,
            expires_at: self.expires_at,
        }
    }
}

#[derive(sqlx::FromRow)]
struct PgSkillMergeRow {
    account_id: String,
    #[sqlx(flatten)]
    scope: crate::scopes::Scope,
    name: String,
    files: String,
    content_hash: String,
    source_agent: String,
    source_machine: String,
    created_at: i64,
    deleted: bool,
    purged: bool,
}

async fn load_account(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    astation_id: &str,
) -> Result<PgAccount, AccountError> {
    sqlx::query_as(
        "SELECT agora_user, data_account FROM astation_accounts \
         WHERE astation_id = $1 FOR UPDATE",
    )
    .bind(astation_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(db_err)?
    .ok_or(AccountError::NotRegistered)
}

async fn read_account(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    astation_id: &str,
) -> Result<PgAccount, AccountError> {
    sqlx::query_as(
        "SELECT agora_user, data_account FROM astation_accounts WHERE astation_id = $1",
    )
    .bind(astation_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(db_err)?
    .ok_or(AccountError::NotRegistered)
}

async fn lock_agora_user(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    agora_user: &str,
) -> Result<(), AccountError> {
    let key = serde_json::to_string(&["agora-user", agora_user])
        .map_err(|error| AccountError::Db(error.to_string()))?;
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
        .bind(key)
        .execute(&mut **tx)
        .await
        .map_err(db_err)?;
    Ok(())
}

async fn lock_account_registration(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    astation_id: &str,
) -> Result<(), AccountError> {
    let key = serde_json::to_string(&["account-registration", astation_id])
        .map_err(|error| AccountError::Db(error.to_string()))?;
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
        .bind(key)
        .execute(&mut **tx)
        .await
        .map_err(db_err)?;
    Ok(())
}

async fn lock_astation_bindings(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    astation_id: &str,
) -> Result<(), AccountError> {
    let key = serde_json::to_string(&["astation-bindings", astation_id])
        .map_err(|error| AccountError::Db(error.to_string()))?;
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
        .bind(key)
        .execute(&mut **tx)
        .await
        .map_err(db_err)?;
    Ok(())
}

async fn ensure_group_will_remain(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    data_account: &str,
) -> Result<(), AccountError> {
    if !data_account.starts_with("group-") {
        return Ok(());
    }
    let members: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM astation_accounts WHERE data_account = $1",
    )
    .bind(data_account)
    .fetch_one(&mut **tx)
    .await
    .map_err(db_err)?;
    if members <= 1 {
        return Err(AccountError::WouldOrphanGroup);
    }
    Ok(())
}

async fn lock_data_account(
    conn: &mut sqlx::PgConnection,
    account: &str,
) -> Result<(), AccountError> {
    let key = serde_json::to_string(&["acct", account])
        .map_err(|error| AccountError::Db(error.to_string()))?;
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
        .bind(key)
        .execute(&mut *conn)
        .await
        .map_err(db_err)?;
    Ok(())
}

async fn merge_postgres_encryption(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    sources: &[String],
    destination: &str,
) -> Result<(), AccountError> {
    let rows: Vec<PgEncryptionState> = sqlx::query_as(
        "SELECT data_account, mode, kid, enabled_at, updated_at \
         FROM data_account_encryption WHERE data_account = ANY($1) FOR UPDATE",
    )
    .bind(sources)
    .fetch_all(&mut **tx)
    .await
    .map_err(db_err)?;
    let by_account: HashMap<String, EncryptionState> = rows
        .into_iter()
        .map(|row| {
            let state = EncryptionState::from(row);
            (state.data_account.clone(), state)
        })
        .collect();
    let state = compatible_encryption_state(&by_account, sources)?;

    sqlx::query("DELETE FROM data_account_encryption WHERE data_account = ANY($1)")
        .bind(sources)
        .execute(&mut **tx)
        .await
        .map_err(db_err)?;
    if let Some(state) = state {
        sqlx::query(
            "INSERT INTO data_account_encryption \
               (data_account, mode, kid, enabled_at, updated_at) \
             VALUES ($1, $2, $3, $4, $5)",
        )
        .bind(destination)
        .bind(state.mode)
        .bind(state.kid.unwrap_or_default())
        .bind(state.enabled_at)
        .bind(state.updated_at)
        .execute(&mut **tx)
        .await
        .map_err(db_err)?;
    }
    Ok(())
}

async fn merge_postgres_data(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    sources: &[String],
    destination: &str,
    preferred_source: &str,
    now: i64,
) -> Result<(), AccountError> {
    // Tombstone duplicate live facts before changing account_id, preserving
    // old ids while satisfying the live-fact uniqueness constraint.
    sqlx::query(
        "WITH ranked AS ( \
           SELECT id, row_number() OVER ( \
             PARTITION BY scope, host, project, repo, content_hash \
             ORDER BY created_at, id \
           ) AS duplicate_rank \
           FROM memories \
           WHERE account_id = ANY($1) AND deleted_at IS NULL AND invalid_at IS NULL \
         ) \
         UPDATE memories SET content = '', content_hash = '', deleted_at = $2, \
           seq = nextval('knowledge_seq') \
         WHERE id IN (SELECT id FROM ranked WHERE duplicate_rank > 1)",
    )
    .bind(sources)
    .bind(now)
    .execute(&mut **tx)
    .await
    .map_err(db_err)?;
    sqlx::query(
        "UPDATE memories SET account_id = $1, seq = nextval('knowledge_seq') \
         WHERE account_id = ANY($2)",
    )
    .bind(destination)
    .bind(sources)
    .execute(&mut **tx)
    .await
    .map_err(db_err)?;

    let skills: Vec<PgSkillMergeRow> = sqlx::query_as(
        "SELECT account_id, scope, host, project, repo, name, files::text AS files, content_hash, \
           source_agent, source_machine, created_at, deleted, purged \
         FROM skill_versions WHERE account_id = ANY($1) \
         ORDER BY scope, host, project, repo, name, \
           CASE WHEN account_id = $2 THEN 0 ELSE 1 END, version, created_at, account_id",
    )
    .bind(sources)
    .bind(preferred_source)
    .fetch_all(&mut **tx)
    .await
    .map_err(db_err)?;
    sqlx::query("DELETE FROM skill_versions WHERE account_id = ANY($1)")
        .bind(sources)
        .execute(&mut **tx)
        .await
        .map_err(db_err)?;
    let mut versions: HashMap<(crate::scopes::Scope, String), i64> = HashMap::new();
    for skill in skills {
        let _old_account = skill.account_id;
        let key = (skill.scope.clone(), skill.name.clone());
        let version = versions.entry(key).or_insert(0);
        *version += 1;
        sqlx::query(
            "INSERT INTO skill_versions (account_id, scope, host, project, repo, name, version, \
               files, content_hash, source_agent, source_machine, created_at, deleted, purged, seq) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8::jsonb, $9, $10, $11, $12, $13, $14, \
               nextval('knowledge_seq'))",
        )
        .bind(destination)
        .bind(skill.scope.scope)
        .bind(skill.scope.host)
        .bind(skill.scope.project)
        .bind(skill.scope.repo)
        .bind(skill.name)
        .bind(*version)
        .bind(skill.files)
        .bind(skill.content_hash)
        .bind(skill.source_agent)
        .bind(skill.source_machine)
        .bind(skill.created_at)
        .bind(skill.deleted)
        .bind(skill.purged)
        .execute(&mut **tx)
        .await
        .map_err(db_err)?;
    }

    sqlx::query("UPDATE vaults SET work_session_id = $1 WHERE work_session_id = ANY($2)")
        .bind(destination)
        .bind(sources)
        .execute(&mut **tx)
        .await
        .map_err(db_err)?;
    merge_project_repos(tx, sources, destination).await
}

/// Moves the sources' sealed repos documents. One copy per account and digest:
/// a digest both sides hold names the same document, so the destination's stays.
pub(crate) async fn merge_project_repos(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    sources: &[String],
    destination: &str,
) -> Result<(), AccountError> {
    sqlx::query(
        "INSERT INTO project_repos (account_id, repos_hash, sealed, updated_at) \
         SELECT $1, repos_hash, sealed, updated_at FROM project_repos \
         WHERE account_id = ANY($2) AND account_id <> $1 \
         ON CONFLICT (account_id, repos_hash) DO NOTHING",
    )
    .bind(destination)
    .bind(sources)
    .execute(&mut **tx)
    .await
    .map_err(db_err)?;
    sqlx::query("DELETE FROM project_repos WHERE account_id = ANY($2) AND account_id <> $1")
        .bind(destination)
        .bind(sources)
        .execute(&mut **tx)
        .await
        .map_err(db_err)?;
    Ok(())
}

#[async_trait]
impl AccountStore for PgAccountStore {
    fn backend_name(&self) -> &'static str {
        "postgres"
    }

    async fn verify_access_token(
        &self,
        access_token: &str,
    ) -> Result<VerifiedAccount, VerifyError> {
        let identity = self.verifier.verify(access_token).await?;
        let stored: Option<String> = sqlx::query_scalar(
            "SELECT principal FROM account_identities WHERE issuer = $1 AND subject = $2")
            .bind(&identity.issuer).bind(&identity.subject).fetch_optional(&self.pool).await
            .map_err(|_| VerifyError::Unavailable("account identity storage unavailable".into()))?;
        if let Some(subject) = stored {
            return Ok(VerifiedAccount { subject, authenticated_at: identity.authenticated_at });
        }
        let candidate = if identity.issuer == LEGACY_ISSUER { identity.subject.clone() }
            else { format!("principal-{}", Uuid::new_v4()) };
        let subject: String = sqlx::query_scalar(
            "INSERT INTO account_identities (issuer, subject, principal) VALUES ($1,$2,$3) \
             ON CONFLICT (issuer, subject) DO UPDATE SET subject = EXCLUDED.subject RETURNING principal")
            .bind(&identity.issuer).bind(&identity.subject).bind(candidate)
            .fetch_one(&self.pool).await
            .map_err(|_| VerifyError::Unavailable("account identity storage unavailable".into()))?;
        Ok(VerifiedAccount { subject, authenticated_at: identity.authenticated_at })
    }

    async fn principal_for_identity(
        &self,
        issuer: &str,
        subject: &str,
    ) -> Result<Option<String>, AccountError> {
        sqlx::query_scalar("SELECT principal FROM account_identities WHERE issuer = $1 AND subject = $2")
            .bind(issuer)
            .bind(subject)
            .fetch_optional(&self.pool)
            .await
            .map_err(db_err)
    }

    async fn resolve_data_account(&self, astation_id: &str) -> Result<String, AccountError> {
        let mapped: Option<String> = sqlx::query_scalar(
            "SELECT data_account FROM astation_accounts WHERE astation_id = $1",
        )
        .bind(astation_id)
        .fetch_optional(&self.pool)
        .await
        .map_err(db_err)?;
        Ok(mapped.unwrap_or_else(|| astation_id.to_string()))
    }

    async fn subject_for_astation(
        &self,
        astation_id: &str,
    ) -> Result<Option<String>, AccountError> {
        sqlx::query_scalar("SELECT agora_user FROM astation_accounts WHERE astation_id = $1")
            .bind(astation_id)
            .fetch_optional(&self.pool)
            .await
            .map_err(db_err)
    }

    async fn register(
        &self,
        astation_id: &str,
        agora_user: &str,
        label: &str,
        now: i64,
    ) -> Result<(), AccountError> {
        let mut tx = self.pool.begin().await.map_err(db_err)?;
        lock_account_registration(&mut tx, astation_id).await?;
        let lists = manager_accounts::lock(&mut tx, agora_user, astation_id).await.map_err(db_err)?;
        let existing: Option<PgAccount> = sqlx::query_as(
            "SELECT agora_user, data_account FROM astation_accounts WHERE astation_id = $1",
        )
        .bind(astation_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(db_err)?;
        if let Some(snapshot) = existing {
            lock_agora_user(&mut tx, &snapshot.agora_user).await?;
            let current = load_account(&mut tx, astation_id).await?;
            if current.agora_user != agora_user {
                return Err(AccountError::IdentityChangeRequiresMigration);
            } else {
                sqlx::query(
                    "UPDATE astation_accounts SET label = $2, last_seen_at = $3 \
                     WHERE astation_id = $1",
                )
                .bind(astation_id)
                .bind(label)
                .bind(now)
                .execute(&mut *tx)
                .await
                .map_err(db_err)?;
            }
        } else {
            sqlx::query(
                "INSERT INTO astation_accounts \
                   (astation_id, agora_user, label, data_account, registered_at, last_seen_at) \
                 VALUES ($1, $2, $3, $1, $4, $4)",
            )
            .bind(astation_id)
            .bind(agora_user)
            .bind(label)
            .bind(now)
            .execute(&mut *tx)
            .await
            .map_err(db_err)?;
        }
        manager_accounts::follow(&mut tx, astation_id, &lists).await.map_err(db_err)?;
        if let Some((origin, issuer)) = &self.room_ownership {
            lock_astation_bindings(&mut tx, astation_id).await?;
            crate::remote_api::recovery::delegated_recovery::observe_registration(
                &mut tx, origin, issuer, astation_id,
            ).await.map_err(db_err)?;
        }
        tx.commit().await.map_err(db_err)?;
        Ok(())
    }

    async fn touch(&self, astation_id: &str, now: i64) -> Result<(), AccountError> {
        sqlx::query("UPDATE astation_accounts SET last_seen_at = $2 WHERE astation_id = $1")
            .bind(astation_id)
            .bind(now)
            .execute(&self.pool)
            .await
            .map_err(db_err)?;
        Ok(())
    }

    async fn list_for_astation(
        &self,
        astation_id: &str,
    ) -> Result<(Vec<AccountDevice>, Vec<MergeRequest>), AccountError> {
        let user: String = sqlx::query_scalar(
            "SELECT agora_user FROM astation_accounts WHERE astation_id = $1",
        )
        .bind(astation_id)
        .fetch_optional(&self.pool)
        .await
        .map_err(db_err)?
        .ok_or(AccountError::NotRegistered)?;
        let devices = sqlx::query_as::<_, PgAccountDevice>(
            "SELECT astation_id, label, data_account, registered_at, last_seen_at \
             FROM astation_accounts WHERE agora_user = $1 ORDER BY registered_at, astation_id",
        )
        .bind(&user)
        .fetch_all(&self.pool)
        .await
        .map_err(db_err)?
        .into_iter()
        .map(Into::into)
        .collect();
        let requests = sqlx::query_as::<_, PgMergeRequest>(
            "SELECT request_id, agora_user, requester_astation_id, target_astation_id, mode, \
               status, created_at, ready_at, expires_at FROM account_merge_requests \
             WHERE agora_user = $1 AND status = 'pending' ORDER BY created_at",
        )
        .bind(user)
        .fetch_all(&self.pool)
        .await
        .map_err(db_err)?
        .into_iter()
        .map(|request| request.public())
        .collect();
        Ok((devices, requests))
    }

    async fn start_merge(
        &self,
        requester: &str,
        target: &str,
        mode: MergeMode,
        now: i64,
    ) -> Result<MergeRequest, AccountError> {
        let mut tx = self.pool.begin().await.map_err(db_err)?;
        let snapshot = read_account(&mut tx, requester).await?;
        lock_agora_user(&mut tx, &snapshot.agora_user).await?;
        let requester_account = load_account(&mut tx, requester).await?;
        let target_account = load_account(&mut tx, target).await?;
        if requester_account.agora_user != target_account.agora_user {
            return Err(AccountError::NotSameUser);
        }
        if requester_account.data_account == target_account.data_account {
            return Err(AccountError::AlreadyGrouped);
        }
        let request = new_request(requester, target, mode, now);
        sqlx::query(
            "INSERT INTO account_merge_requests \
               (request_id, agora_user, requester_astation_id, target_astation_id, mode, status, \
                created_at, ready_at, expires_at) \
             VALUES ($1, $2, $3, $4, $5, 'pending', $6, $7, $8)",
        )
        .bind(&request.request_id)
        .bind(requester_account.agora_user)
        .bind(requester)
        .bind(target)
        .bind(request.mode.as_str())
        .bind(request.created_at)
        .bind(request.ready_at)
        .bind(request.expires_at)
        .execute(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(request)
    }

    async fn approve_merge(
        &self,
        approver: &str,
        request_id: &str,
        now: i64,
    ) -> Result<MergeOutcome, AccountError> {
        self.complete_request(request_id, Some(approver), now).await
    }

    async fn cancel_merge(
        &self,
        astation_id: &str,
        request_id: &str,
    ) -> Result<(), AccountError> {
        let result = sqlx::query(
            "UPDATE account_merge_requests SET status = 'cancelled' \
             WHERE request_id = $1 AND status = 'pending' AND agora_user = \
               (SELECT agora_user FROM astation_accounts WHERE astation_id = $2)",
        )
        .bind(request_id)
        .bind(astation_id)
        .execute(&self.pool)
        .await
        .map_err(db_err)?;
        if result.rows_affected() == 0 {
            return Err(AccountError::InvalidRequest);
        }
        Ok(())
    }

    async fn complete_due_merges(&self, now: i64) -> Result<Vec<MergeOutcome>, AccountError> {
        sqlx::query(
            "UPDATE account_merge_requests SET status = 'expired' \
             WHERE status = 'pending' AND expires_at <= $1",
        )
        .bind(now)
        .execute(&self.pool)
        .await
        .map_err(db_err)?;
        let ids: Vec<String> = sqlx::query_scalar(
            "SELECT request_id FROM account_merge_requests \
             WHERE status = 'pending' AND mode = 'delayed' AND ready_at <= $1 \
             ORDER BY ready_at, request_id",
        )
        .bind(now)
        .fetch_all(&self.pool)
        .await
        .map_err(db_err)?;
        let mut outcomes = Vec::new();
        for id in ids {
            match self.complete_request(&id, None, now).await {
                Ok(outcome) => outcomes.push(outcome),
                Err(AccountError::InvalidRequest | AccountError::RequestExpired) => {}
                Err(error) => return Err(error),
            }
        }
        Ok(outcomes)
    }

    async fn leave_group(&self, astation_id: &str) -> Result<(), AccountError> {
        let mut tx = self.pool.begin().await.map_err(db_err)?;
        let snapshot = read_account(&mut tx, astation_id).await?;
        lock_agora_user(&mut tx, &snapshot.agora_user).await?;
        let account = load_account(&mut tx, astation_id).await?;
        ensure_group_will_remain(&mut tx, &account.data_account).await?;
        sqlx::query(
            "UPDATE astation_accounts SET data_account = astation_id WHERE astation_id = $1",
        )
        .bind(astation_id)
        .execute(&mut *tx)
        .await
        .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(())
    }

    async fn remove_astation(
        &self,
        requester: &str,
        target: &str,
        now: i64,
    ) -> Result<(), AccountError> {
        if requester == target {
            return Err(AccountError::InvalidRequest);
        }
        let mut tx = self.pool.begin().await.map_err(db_err)?;
        let snapshot = read_account(&mut tx, requester).await?;
        lock_agora_user(&mut tx, &snapshot.agora_user).await?;
        let requester_account = load_account(&mut tx, requester).await?;
        let target_account = load_account(&mut tx, target).await?;
        if requester_account.agora_user != target_account.agora_user {
            return Err(AccountError::NotSameUser);
        }
        ensure_group_will_remain(&mut tx, &target_account.data_account).await?;
        lock_astation_bindings(&mut tx, target).await?;
        sqlx::query(
            "DELETE FROM account_merge_requests \
             WHERE requester_astation_id = $1 OR target_astation_id = $1",
        )
        .bind(target)
        .execute(&mut *tx)
        .await
        .map_err(db_err)?;
        sqlx::query("DELETE FROM session_bindings WHERE astation_id = $1")
            .bind(target)
            .execute(&mut *tx)
            .await
            .map_err(db_err)?;
        sqlx::query("DELETE FROM astation_accounts WHERE astation_id = $1")
            .bind(target)
            .execute(&mut *tx)
            .await
            .map_err(db_err)?;
        sqlx::query(
            "INSERT INTO astation_keys \
               (astation_id, public_key, registered_at, last_verified_at) \
             VALUES ($1, $2, $3, $3) \
             ON CONFLICT (astation_id) DO UPDATE SET \
               public_key = EXCLUDED.public_key, last_verified_at = EXCLUDED.last_verified_at",
        )
            .bind(target)
            .bind(REVOKED_PUBLIC_KEY)
            .bind(now)
            .execute(&mut *tx)
            .await
            .map_err(db_err)?;
        tx.commit().await.map_err(db_err)?;
        Ok(())
    }

    async fn encryption_state(
        &self,
        data_account: &str,
    ) -> Result<EncryptionState, AccountError> {
        let state: Option<PgEncryptionState> = sqlx::query_as(
            "SELECT data_account, mode, kid, enabled_at, updated_at \
             FROM data_account_encryption WHERE data_account = $1",
        )
        .bind(data_account)
        .fetch_optional(&self.pool)
        .await
        .map_err(db_err)?;
        let mut encryption = state
            .map(EncryptionState::from)
            .unwrap_or_else(|| EncryptionState::off(data_account));
        let knowledge = PgKnowledgeStore::new(self.pool.clone());
        let vault = PgVaultStore::new(self.pool.clone());
        let mut counts = knowledge
            .encryption_counts(data_account, encryption.kid.as_deref())
            .await
            .map_err(|error| AccountError::Db(error.to_string()))?;
        counts.add(
            vault
                .encryption_counts(data_account, encryption.kid.as_deref())
                .await
                .map_err(|error| AccountError::Db(error.to_string()))?,
        );
        encryption.plaintext_fields = counts.plaintext;
        encryption.ciphertext_fields = counts.ciphertext;
        encryption.obsolete_fields = counts.obsolete;
        Ok(encryption)
    }

}

/// Moves `data_account`'s replica for a verified `atem-account-state-v2`, in
/// the caller's transaction (the device list's). It takes the same account
/// lock as every content write first, so finishing a migration and an upload
/// are atomic. `listed`: the kids of the list's newest `k_backup`. `None`: the
/// replica is already there. `leave_obsolete`: an `on` finishes even with
/// fields left under other listed kids (the owner's choice).
pub(crate) async fn apply_key_state(
    conn: &mut sqlx::PgConnection,
    data_account: &str,
    mode: KeyMode,
    kid: &str,
    listed: &[String],
    now: i64,
    leave_obsolete: bool,
) -> Result<Result<Option<EncryptionState>, Refused>, AccountError> {
    lock_data_account(conn, data_account).await?;
    let locked: Option<PgEncryptionState> = sqlx::query_as(
        "SELECT data_account, mode, kid, enabled_at, updated_at \
         FROM data_account_encryption WHERE data_account = $1 FOR UPDATE",
    )
    .bind(data_account)
    .fetch_optional(&mut *conn)
    .await
    .map_err(db_err)?;
    let current = locked
        .map(EncryptionState::from)
        .unwrap_or_else(|| EncryptionState::off(data_account));
    let next = match transition(&current, mode, kid, listed.len(), now) {
        Err(refused) => return Ok(Err(refused)),
        Ok(Step::Keep) => return Ok(Ok(None)),
        Ok(Step::Set(next)) => next,
        Ok(Step::Finish(next)) => {
            let mut counts = postgres_knowledge_counts(conn, data_account, Some(kid))
                .await
                .map_err(|error| AccountError::Db(error.to_string()))?;
            counts.add(
                postgres_vault_counts(conn, data_account, Some(kid))
                    .await
                    .map_err(|error| AccountError::Db(error.to_string()))?,
            );
            match finish(next, counts, listed, leave_obsolete) {
                Ok(next) => next,
                Err(refused) => return Ok(Err(refused)),
            }
        }
    };
    sqlx::query(
        "INSERT INTO data_account_encryption \
           (data_account, mode, kid, enabled_at, updated_at) \
         VALUES ($1, $2, $3, $4, $5) \
         ON CONFLICT (data_account) DO UPDATE SET mode = EXCLUDED.mode, \
           kid = EXCLUDED.kid, enabled_at = EXCLUDED.enabled_at, \
           updated_at = EXCLUDED.updated_at",
    )
    .bind(data_account)
    .bind(&next.mode)
    .bind(kid)
    .bind(next.enabled_at)
    .bind(next.updated_at)
    .execute(&mut *conn)
    .await
    .map_err(db_err)?;
    Ok(Ok(Some(next)))
}

#[cfg(test)]
impl PgAccountStore {
    pub(crate) async fn set_key_state(
        &self,
        data_account: &str,
        mode: KeyMode,
        kid: &str,
        listed: &[&str],
        now: i64,
    ) -> Result<Result<EncryptionState, Refused>, AccountError> {
        let listed: Vec<String> = listed.iter().map(|kid| kid.to_string()).collect();
        let mut tx = self.pool.begin().await.map_err(db_err)?;
        let moved = apply_key_state(&mut tx, data_account, mode, kid, &listed, now, false).await?;
        tx.commit().await.map_err(db_err)?;
        match moved {
            Ok(None) => self.encryption_state(data_account).await.map(Ok),
            other => Ok(other.map(Option::unwrap)),
        }
    }
}

#[derive(sqlx::FromRow)]
struct PgAccountDevice {
    astation_id: String,
    label: String,
    data_account: String,
    registered_at: i64,
    last_seen_at: i64,
}

impl From<PgAccountDevice> for AccountDevice {
    fn from(device: PgAccountDevice) -> Self {
        Self {
            astation_id: device.astation_id,
            label: device.label,
            data_account: device.data_account,
            registered_at: device.registered_at,
            last_seen_at: device.last_seen_at,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::knowledge_store::{
        InMemoryKnowledgeStore, KnowledgeError, KnowledgeStore, MemoryRow, SkillRow,
    };
    use crate::vault_store::{
        InMemoryVaultStore, VaultError, VaultRewriteEntry, VaultStore,
    };

    fn stores() -> (
        Arc<InMemoryKnowledgeStore>,
        Arc<InMemoryVaultStore>,
        InMemoryAccountStore,
    ) {
        let knowledge = Arc::new(InMemoryKnowledgeStore::new());
        let vault = Arc::new(InMemoryVaultStore::new());
        let accounts = InMemoryAccountStore::new(knowledge.clone(), vault.clone());
        (knowledge, vault, accounts)
    }

    fn memory(id: &str, content: &str) -> MemoryRow {
        MemoryRow {
            id: id.to_string(),
            scope: crate::scopes::Scope::global(),
            content: content.to_string(),
            content_hash: format!("hash:{content}"),
            confidence: "medium".to_string(),
            source_agent: "test".to_string(),
            source_machine: "mac".to_string(),
            created_at: 1,
            deleted: false,
            deleted_at: None,
            valid_at: None,
            invalid_at: None,
            superseded_by: None,
            seq: 0,
        }
    }

    #[tokio::test]
    async fn unregistered_astation_resolves_to_itself() {
        let (_, _, store) = stores();
        assert_eq!(
            store.resolve_data_account("astation-a").await.unwrap(),
            "astation-a"
        );
    }

    #[tokio::test]
    async fn online_merge_needs_a_member_of_the_target_group() {
        let (_, _, store) = stores();
        store.register("a", "user-1", "A", 1).await.unwrap();
        store.register("b", "user-1", "B", 1).await.unwrap();
        store.register("c", "user-1", "C", 1).await.unwrap();
        let request = store.start_merge("a", "b", MergeMode::Online, 2).await.unwrap();
        assert!(matches!(
            store.approve_merge("c", &request.request_id, 3).await,
            Err(AccountError::InvalidRequest)
        ));
        let outcome = store.approve_merge("b", &request.request_id, 3).await.unwrap();
        assert!(outcome.data_account.starts_with("group-"));
        assert_eq!(outcome.astation_ids, vec!["a", "b"]);
    }

    #[tokio::test]
    async fn merge_moves_data_and_assigns_fresh_sequences() {
        let (knowledge, vault, store) = stores();
        store.register("a", "user-1", "A", 1).await.unwrap();
        store.register("b", "user-1", "B", 1).await.unwrap();
        knowledge.add_memory("a", memory("m-a", "same")).await.unwrap();
        knowledge.add_memory("b", memory("m-b", "same")).await.unwrap();
        let vault_id = vault.create_vault("b", "writer", &crate::scopes::Scope::global(), "summary").await.unwrap();
        let request = store.start_merge("a", "b", MergeMode::Online, 2).await.unwrap();
        let outcome = store.approve_merge("b", &request.request_id, 3).await.unwrap();
        let rows = knowledge.pull_memories(&outcome.data_account, &crate::scopes::Reach::Manager, 0, 100).await.unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows.iter().filter(|row| row.deleted_at.is_none()).count(), 1);
        assert!(rows.iter().all(|row| row.seq > 2));
        assert_eq!(vault.list_readable(&outcome.data_account, &crate::scopes::Reach::Manager).await.unwrap()[0].vault_id, vault_id);
    }

    #[tokio::test]
    async fn delayed_merge_waits_and_any_member_can_cancel() {
        let (_, _, store) = stores();
        store.register("a", "user-1", "A", 1).await.unwrap();
        store.register("b", "user-1", "B", 1).await.unwrap();
        let request = store.start_merge("a", "b", MergeMode::Delayed, 10).await.unwrap();
        assert!(store.complete_due_merges(10 + DELAYED_MERGE_WAIT_SECS - 1).await.unwrap().is_empty());
        store.cancel_merge("b", &request.request_id).await.unwrap();
        assert!(store.complete_due_merges(10 + DELAYED_MERGE_WAIT_SECS).await.unwrap().is_empty());
    }

    #[tokio::test]
    async fn an_invalid_due_request_does_not_block_the_rest_of_the_batch() {
        let (_, _, store) = stores();
        store.register("a", "user-1", "A", 1).await.unwrap();
        store.register("b", "user-1", "B", 1).await.unwrap();
        let request = store.start_merge("a", "b", MergeMode::Delayed, 10).await.unwrap();
        let outcomes = store
            .complete_available_requests(
                vec!["cancelled-between-list-and-run".to_string(), request.request_id],
                10 + DELAYED_MERGE_WAIT_SECS,
            )
            .await
            .unwrap();
        assert_eq!(outcomes.len(), 1);
        assert_eq!(outcomes[0].astation_ids, vec!["a", "b"]);
    }

    #[tokio::test]
    async fn account_change_never_carries_a_group_to_another_user() {
        let (_, _, store) = stores();
        store.register("a", "user-1", "A", 1).await.unwrap();
        store.register("b", "user-1", "B", 1).await.unwrap();
        let request = store.start_merge("a", "b", MergeMode::Online, 2).await.unwrap();
        let group = store.approve_merge("b", &request.request_id, 3).await.unwrap().data_account;
        assert!(matches!(store.register("a", "user-2", "A", 4).await,
            Err(AccountError::IdentityChangeRequiresMigration)));
        assert_eq!(store.resolve_data_account("a").await.unwrap(), group);
        assert_eq!(store.subject_for_astation("a").await.unwrap().as_deref(), Some("user-1"));
        assert_eq!(store.list_for_astation("a").await.unwrap().0.len(), 2);
    }

    #[tokio::test]
    async fn a_shared_group_always_keeps_at_least_one_registered_member() {
        let (_, _, store) = stores();
        store.register("a", "user-1", "A", 1).await.unwrap();
        store.register("b", "user-1", "B", 1).await.unwrap();
        let request = store.start_merge("a", "b", MergeMode::Online, 2).await.unwrap();
        let group = store.approve_merge("b", &request.request_id, 3).await.unwrap().data_account;

        store.leave_group("a").await.unwrap();
        assert_eq!(store.resolve_data_account("a").await.unwrap(), "a");
        assert_eq!(store.resolve_data_account("b").await.unwrap(), group);
        assert!(matches!(
            store.leave_group("b").await,
            Err(AccountError::WouldOrphanGroup)
        ));
        assert!(matches!(
            store.remove_astation("a", "b", 4).await,
            Err(AccountError::WouldOrphanGroup)
        ));
        assert!(matches!(
            store.register("b", "user-2", "B", 4).await,
            Err(AccountError::IdentityChangeRequiresMigration)
        ));

        let request = store.start_merge("a", "b", MergeMode::Online, 5).await.unwrap();
        store.approve_merge("b", &request.request_id, 6).await.unwrap();
        store.remove_astation("a", "b", 7).await.unwrap();
        assert_eq!(store.resolve_data_account("a").await.unwrap(), group);
        assert!(matches!(
            store.list_for_astation("a").await.unwrap().0.as_slice(),
            [AccountDevice { astation_id, .. }] if astation_id == "a"
        ));
    }

    #[tokio::test]
    async fn finishing_a_migration_waits_for_every_store_but_never_for_plain_rows() {
        use base64::Engine;

        let (knowledge, vault, store) = stores();
        knowledge.add_memory("a", memory("m-a", "plain")).await.unwrap();
        let vault_id = vault.create_vault("a", "writer", &crate::scopes::Scope::global(), "plain summary").await.unwrap();
        // A binary file can't be sealed: it is plain text too.
        let binary = SkillRow {
            scope: crate::scopes::Scope::global(),
            name: "binary".into(),
            version: 1,
            files: serde_json::json!({"asset.bin": base64::engine::general_purpose::STANDARD.encode([0xff_u8, 0xfe])}),
            content_hash: "skill-hash".into(),
            source_agent: "test".into(),
            source_machine: "mac".into(),
            created_at: 1,
            deleted: false,
            purged: false,
            seq: 0,
        };
        knowledge.push_skill("a", binary, 0).await.unwrap();
        let counts = |state: EncryptionState| (state.mode, state.plaintext_fields, state.ciphertext_fields, state.obsolete_fields);
        let envelope = |kid: &str| {
            format!(
                "e1.{kid}.{}",
                base64::engine::general_purpose::STANDARD.encode([0_u8; 40])
            )
        };
        let hash = |kid: &str| format!("h1.{kid}.{}", "a".repeat(64));
        let (kid1, kid2) = ("0123abcd", "89abcdef");
        store.set_key_state("a", KeyMode::On, kid1, 1, 1).await.unwrap().unwrap();
        assert_eq!(counts(store.encryption_state("a").await.unwrap()), ("on".into(), 6, 0, 0));
        knowledge
            .rewrite_memory_fields("a", &crate::scopes::Reach::Manager, "m-a", "", &envelope(kid1), &hash(kid1))
            .await
            .unwrap();
        vault
            .rewrite_encrypted_fields("a", &vault_id, Some(&envelope(kid1)), None, &[])
            .await
            .unwrap();

        store.set_key_state("a", KeyMode::Enabling, kid2, 2, 2).await.unwrap().unwrap();
        assert_eq!(
            store.set_key_state("a", KeyMode::On, kid2, 2, 3).await.unwrap(),
            Err(Refused::MigrationIncomplete { obsolete: 3 })
        );
        knowledge
            .rewrite_memory_fields("a", &crate::scopes::Reach::Manager, "m-a", "", &envelope(kid2), &hash(kid2))
            .await
            .unwrap();
        assert_eq!(
            store.set_key_state("a", KeyMode::On, kid2, 2, 4).await.unwrap(),
            Err(Refused::MigrationIncomplete { obsolete: 1 })
        );
        vault
            .rewrite_encrypted_fields("a", &vault_id, Some(&envelope(kid2)), None, &[])
            .await
            .unwrap();
        let on2 = store.set_key_state("a", KeyMode::On, kid2, 2, 5).await.unwrap().unwrap();
        assert_eq!((on2.kid.as_deref(), on2.enabled_at), (Some(kid2), Some(1)));
        assert_eq!(counts(store.encryption_state("a").await.unwrap()), ("on".into(), 3, 3, 0));
    }

    use crate::test_database::TestDatabase;

    struct NamespacedVerifier;
    #[async_trait]
    impl AccountIdentityVerifier for NamespacedVerifier {
        async fn verify(&self, token: &str) -> Result<VerifiedIdentity, VerifyError> {
            Ok(VerifiedIdentity { issuer: if token == "legacy" { LEGACY_ISSUER.into() } else { format!("https://{token}.example") },
                subject: "same-subject".into(), authenticated_at: None })
        }
    }

    #[tokio::test]
    async fn equal_subjects_from_different_issuers_never_share_an_account() {
        let store = InMemoryAccountStore::with_verifier(Arc::new(InMemoryKnowledgeStore::new()),
            Arc::new(InMemoryVaultStore::new()), Arc::new(NamespacedVerifier));
        assert_eq!(store.principal_for_identity("https://one.example", "same-subject").await.unwrap(), None);
        let one = store.verify_access_token("one").await.unwrap().subject;
        let two = store.verify_access_token("two").await.unwrap().subject;
        let legacy = store.verify_access_token("legacy").await.unwrap().subject;
        assert_ne!(one,two); assert_ne!(one,legacy); assert_eq!(legacy,"same-subject");
        assert_eq!(store.verify_access_token("one").await.unwrap().subject,one);
        assert_eq!(store.principal_for_identity("https://one.example", "same-subject").await.unwrap(), Some(one.clone()));
        assert_eq!(store.principal_for_identity("https://two.example", "same-subject").await.unwrap(), Some(two));
        assert_eq!(store.principal_for_identity("https://missing.example", "same-subject").await.unwrap(), None);
        assert_eq!(store.principal_for_identity("https://one.example", &one).await.unwrap(), None);
        store.register("device",&legacy,"Mac",1).await.unwrap();
        assert!(matches!(store.register("device",&one,"Mac",2).await,Err(AccountError::IdentityChangeRequiresMigration)));
        assert_eq!(store.subject_for_astation("device").await.unwrap().as_deref(),Some("same-subject"));
        assert_eq!(store.resolve_data_account("device").await.unwrap(),"device");
    }

    #[tokio::test]
    #[ignore]
    async fn postgres_identity_bindings_survive_restart_and_preserve_existing_data() {
        let database = TestDatabase::migrated("ACCOUNT_TEST_DATABASE_URL",4).await;
        let pool = database.pool.clone();
        let store = PgAccountStore { room_ownership:None, pool:pool.clone(), verifier:Arc::new(NamespacedVerifier) };
        store.register("old","same-subject","Old Mac",1).await.unwrap();
        let principal = store.verify_access_token("one").await.unwrap().subject;
        store.register("new",&principal,"New Mac",1).await.unwrap();
        let restart = PgAccountStore { room_ownership:None, pool:pool.clone(), verifier:Arc::new(NamespacedVerifier) };
        assert_eq!(restart.principal_for_identity("https://one.example", "same-subject").await.unwrap(), Some(principal.clone()));
        assert_eq!(restart.principal_for_identity("https://missing.example", "same-subject").await.unwrap(), None);
        assert_eq!(restart.principal_for_identity("https://one.example", &principal).await.unwrap(), None);
        assert_eq!(restart.verify_access_token("one").await.unwrap().subject,principal);
        assert_ne!(restart.verify_access_token("two").await.unwrap().subject,principal);
        assert_eq!(restart.verify_access_token("legacy").await.unwrap().subject,"same-subject");
        assert!(matches!(restart.register("old",&principal,"Old Mac",2).await,Err(AccountError::IdentityChangeRequiresMigration)));
        assert_eq!(restart.subject_for_astation("old").await.unwrap().as_deref(),Some("same-subject"));
        assert_eq!(restart.resolve_data_account("old").await.unwrap(),"old");
        assert_eq!(restart.resolve_data_account("new").await.unwrap(),"new");
        database.cleanup().await;
    }

    #[tokio::test]
    #[ignore]
    async fn postgres_identity_migration_preserves_legacy_subjects_groups_and_recovery_records() {
        let database = TestDatabase::new("ACCOUNT_TEST_DATABASE_URL",4).await;
        let migrations = sqlx::migrate!("./migrations");
        // The merge below moves rows in today's shape, so the old schema also gets the
        // repos documents and the scope columns; neither touches what 0010 converts.
        for migration in migrations.iter().filter(|m| m.version < 10 || [65, 66].contains(&m.version)) {
            sqlx::raw_sql(&migration.sql).execute(&database.pool).await.unwrap();
        }
        let store = PgAccountStore::new(database.pool.clone());
        store.register("old-a","legacy-subject","Mac A",1).await.unwrap();
        store.register("old-b","legacy-subject","Mac B",1).await.unwrap();
        let merge = store.start_merge("old-a","old-b",MergeMode::Online,2).await.unwrap();
        let group = store.approve_merge("old-b",&merge.request_id,3).await.unwrap().data_account;
        let checkpoint = serde_json::json!({"protected":"existing sealed backup and exact signed entries"});
        sqlx::query("INSERT INTO remote_recovery_roots (genesis_hash, account_subject, state) VALUES ($1,$2,$3)")
            .bind("a".repeat(64)).bind("legacy-subject").bind(&checkpoint).execute(&database.pool).await.unwrap();
        sqlx::raw_sql(include_str!("../migrations/0010_account_identities.sql")).execute(&database.pool).await.unwrap();
        let bindings: Vec<(String,String,String)> = sqlx::query_as("SELECT issuer,subject,principal FROM account_identities")
            .fetch_all(&database.pool).await.unwrap();
        assert_eq!(bindings,vec![(LEGACY_ISSUER.into(),"legacy-subject".into(),"legacy-subject".into())]);
        assert_eq!(store.resolve_data_account("old-a").await.unwrap(),group);
        assert_eq!(store.resolve_data_account("old-b").await.unwrap(),group);
        let saved: (String,serde_json::Value) = sqlx::query_as("SELECT account_subject,state FROM remote_recovery_roots")
            .fetch_one(&database.pool).await.unwrap();
        assert_eq!(saved,("legacy-subject".into(),checkpoint));
        database.cleanup().await;
    }

    /// Exercises the transactional path that cannot be represented by the
    /// separate in-memory knowledge and vault stores.
    #[tokio::test]
    #[ignore]
    async fn postgres_merge_moves_all_data_atomically() {
        let database = TestDatabase::migrated("ACCOUNT_TEST_DATABASE_URL", 4).await;
        let pool = database.pool.clone();

        let store = PgAccountStore::new(pool.clone());
        store.register("a", "user-1", "Mac A", 1).await.unwrap();
        store.register("b", "user-1", "Mac B", 1).await.unwrap();

        // Reverse requests used to take requester/target row locks in the
        // opposite order. The per-user advisory lock serializes them before
        // either transaction locks account rows.
        store.register("c", "user-deadlock", "Mac C", 1).await.unwrap();
        store.register("d", "user-deadlock", "Mac D", 1).await.unwrap();
        let cd = store.start_merge("c", "d", MergeMode::Online, 2).await.unwrap();
        let dc = store.start_merge("d", "c", MergeMode::Online, 2).await.unwrap();
        let left = PgAccountStore::new(pool.clone());
        let right = PgAccountStore::new(pool.clone());
        let (left_result, right_result) = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            async {
                tokio::join!(
                    left.approve_merge("d", &cd.request_id, 3),
                    right.approve_merge("c", &dc.request_id, 3),
                )
            },
        )
        .await
        .expect("reverse merge requests deadlocked");
        left_result.unwrap();
        right_result.unwrap();

        for (id, account, content) in [("m-a", "a", "first"), ("m-b", "b", "second")] {
            sqlx::query(
                "INSERT INTO memories (id, account_id, scope, repo, content, \
                   content_hash, confidence, source_agent, source_machine, created_at) \
                 VALUES ($1, $2, 'repo', 'repo', $3, 'same-hash', 'medium', 'test', 'mac', 2)",
            )
            .bind(id)
            .bind(account)
            .bind(content)
            .execute(&pool)
            .await
            .unwrap();
        }
        for (account, version, content_hash, created_at) in
            [("a", 1_i64, "ha1", 1_i64), ("a", 2, "ha2", 2), ("b", 1, "hb1", 3)]
        {
            sqlx::query(
                "INSERT INTO skill_versions (account_id, scope, repo, name, version, files, \
                   content_hash, source_agent, source_machine, created_at) \
                 VALUES ($1, 'repo', 'repo', 'review', $2, '{}'::jsonb, $3, 'test', 'mac', $4)",
            )
            .bind(account)
            .bind(version)
            .bind(content_hash)
            .bind(created_at)
            .execute(&pool)
            .await
            .unwrap();
        }
        sqlx::query(
            "INSERT INTO vaults (vault_id, summary, work_session_id, created_by) \
             VALUES ('v-test', 'summary', 'b', 'atem')",
        )
        .execute(&pool)
        .await
        .unwrap();
        let pre_merge_seq: i64 = sqlx::query_scalar(
            "SELECT greatest( \
               COALESCE((SELECT max(seq) FROM memories), 0), \
               COALESCE((SELECT max(seq) FROM skill_versions), 0))",
        )
        .fetch_one(&pool)
        .await
        .unwrap();

        let request = store.start_merge("a", "b", MergeMode::Online, 10).await.unwrap();
        let outcome = store.approve_merge("b", &request.request_id, 11).await.unwrap();

        let memories: Vec<(String, String, Option<i64>, i64)> = sqlx::query_as(
            "SELECT account_id, content, deleted_at, seq FROM memories ORDER BY id",
        )
        .fetch_all(&pool)
        .await
        .unwrap();
        assert_eq!(memories.len(), 2);
        assert!(memories.iter().all(|row| row.0 == outcome.data_account));
        assert_eq!(memories.iter().filter(|row| row.2.is_none()).count(), 1);
        assert!(memories.iter().all(|row| row.3 > pre_merge_seq));

        let skills: Vec<(String, i64, String, i64)> = sqlx::query_as(
            "SELECT account_id, version, content_hash, seq FROM skill_versions ORDER BY version",
        )
        .fetch_all(&pool)
        .await
        .unwrap();
        assert_eq!(skills.iter().map(|row| row.1).collect::<Vec<_>>(), vec![1, 2, 3]);
        assert!(skills.iter().all(|row| row.0 == outcome.data_account));
        assert_eq!(
            skills.iter().map(|row| row.2.as_str()).collect::<Vec<_>>(),
            vec!["hb1", "ha1", "ha2"]
        );
        assert!(skills.iter().all(|row| row.3 > pre_merge_seq));

        let vault_account: String =
            sqlx::query_scalar("SELECT work_session_id FROM vaults WHERE vault_id = 'v-test'")
                .fetch_one(&pool)
                .await
                .unwrap();
        assert_eq!(vault_account, outcome.data_account);
        let mappings: Vec<String> = sqlx::query_scalar(
            "SELECT data_account FROM astation_accounts \
             WHERE agora_user = 'user-1' ORDER BY astation_id",
        )
        .fetch_all(&pool)
        .await
        .unwrap();
        assert_eq!(
            mappings,
            vec![outcome.data_account.clone(), outcome.data_account.clone()]
        );
        let status: String = sqlx::query_scalar(
            "SELECT status FROM account_merge_requests WHERE request_id = $1",
        )
        .bind(request.request_id)
        .fetch_one(&pool)
        .await
        .unwrap();
        assert_eq!(status, "completed");

        // A client that had already synced either source sees the complete,
        // renumbered skill history because every moved row has a fresh seq.
        let changed_skill_hashes: Vec<String> = sqlx::query_scalar(
            "SELECT content_hash FROM skill_versions \
             WHERE account_id = $1 AND seq > $2 ORDER BY version",
        )
        .bind(&outcome.data_account)
        .bind(pre_merge_seq)
        .fetch_all(&pool)
        .await
        .unwrap();
        assert_eq!(changed_skill_hashes, vec!["hb1", "ha1", "ha2"]);

        // Leaving/removal may reduce a group to one member, but that final
        // member cannot orphan the group's data. Rejoining restores the
        // normal removal path.
        store.leave_group("a").await.unwrap();
        assert!(matches!(
            store.leave_group("b").await,
            Err(AccountError::WouldOrphanGroup)
        ));
        assert!(matches!(
            store.remove_astation("a", "b", 20).await,
            Err(AccountError::WouldOrphanGroup)
        ));
        assert!(matches!(
            store.register("b", "user-2", "Mac B", 20).await,
            Err(AccountError::IdentityChangeRequiresMigration)
        ));
        let regroup = store.start_merge("a", "b", MergeMode::Online, 21).await.unwrap();
        store.approve_merge("b", &regroup.request_id, 22).await.unwrap();

        sqlx::query(
            "INSERT INTO astation_keys \
               (astation_id, public_key, registered_at, last_verified_at) \
             VALUES ('b', '04bb', 1, 1)",
        )
        .execute(&pool)
        .await
        .unwrap();
        sqlx::query(
            "INSERT INTO session_bindings (session_id, astation_id, created_at, last_used_at, host, genesis) \
             VALUES ('session-b', 'b', 1, 1, 'host-b', 'ab')",
        )
        .execute(&pool)
        .await
        .unwrap();
        store.remove_astation("a", "b", 23).await.unwrap();
        let binding_count: i64 =
            sqlx::query_scalar("SELECT count(*) FROM session_bindings WHERE astation_id = 'b'")
                .fetch_one(&pool)
                .await
                .unwrap();
        assert_eq!(binding_count, 0);
        let stored_key: String =
            sqlx::query_scalar("SELECT public_key FROM astation_keys WHERE astation_id = 'b'")
                .fetch_one(&pool)
                .await
                .unwrap();
        assert_eq!(stored_key, REVOKED_PUBLIC_KEY);
        assert_eq!(store.resolve_data_account("a").await.unwrap(), outcome.data_account);
        database.cleanup().await;
    }

    /// Covers the durable state machine and its shared advisory-lock barrier.
    /// Each run owns an isolated schema on the configured local database.
    #[tokio::test]
    #[ignore]
    async fn postgres_encryption_transitions_and_write_barrier() {
        use base64::Engine;
        use tokio::time::{timeout, Duration};

        let database = TestDatabase::migrated("ACCOUNT_TEST_DATABASE_URL", 6).await;
        let pool = database.pool.clone();

        let accounts = PgAccountStore::new(pool.clone());
        let knowledge = PgKnowledgeStore::new(pool.clone());
        let vault = PgVaultStore::new(pool.clone());
        let vault_id = vault.create_vault("a", "atem", &crate::scopes::Scope::global(), "plain summary").await.unwrap();
        vault.append("a", &vault_id, "atem", "plain entry").await.unwrap();
        knowledge.add_memory("a", memory("m-a", "plain memory")).await.unwrap();

        let envelope = |kid: &str| {
            format!(
                "e1.{kid}.{}",
                base64::engine::general_purpose::STANDARD.encode([0_u8; 40])
            )
        };
        let (kid0, kid1, kid2) = ("fedcba98", "0123abcd", "89abcdef");

        // More than one listed kid: an on needs its enabling first.
        assert_eq!(
            accounts.set_key_state("a", KeyMode::On, kid1, &[kid1, kid0], 1).await.unwrap(),
            Err(Refused::MigrationNotStarted)
        );
        accounts.set_key_state("a", KeyMode::Enabling, kid1, &[kid1, kid0], 1).await.unwrap().unwrap();
        assert!(matches!(
            knowledge.add_memory("a", memory("m-plain", "late plaintext")).await,
            Err(KnowledgeError::EncryptionConflict)
        ));
        // The plain rows from before stay, and don't hold the on.
        let on1 = accounts.set_key_state("a", KeyMode::On, kid1, &[kid1, kid0], 2).await.unwrap().unwrap();
        assert_eq!((on1.mode.as_str(), on1.plaintext_fields, on1.obsolete_fields), ("on", 4, 0));
        assert!(matches!(
            vault.append("a", &vault_id, "atem", "late plaintext").await,
            Err(VaultError::EncryptionConflict)
        ));
        let sealed = vault.append("a", &vault_id, "atem", &envelope(kid1)).await.unwrap();

        accounts.set_key_state("a", KeyMode::Enabling, kid2, &[kid2, kid1], 3).await.unwrap().unwrap();
        assert!(matches!(
            vault.append("a", &vault_id, "atem", &envelope(kid1)).await,
            Err(VaultError::EncryptionConflict)
        ));
        assert_eq!(
            accounts.set_key_state("a", KeyMode::On, kid2, &[kid2, kid1], 4).await.unwrap(),
            Err(Refused::MigrationIncomplete { obsolete: 1 })
        );
        vault
            .rewrite_encrypted_fields(
                "a",
                &vault_id,
                // A host empties a plain summary when it migrates.
                Some(""),
                None,
                &[VaultRewriteEntry { entry_no: sealed.entry_no, version: sealed.version, content: envelope(kid2) }],
            )
            .await
            .unwrap();

        // Hold the same account lock as a content write, commit a field sealed
        // under the old kid, then prove finishing waits and observes it.
        let mut writer = pool.begin().await.unwrap();
        let lock_key = serde_json::to_string(&["acct", "a"]).unwrap();
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(lock_key)
            .execute(&mut *writer)
            .await
            .unwrap();
        sqlx::query(
            "INSERT INTO vault_entries (vault_id, entry_no, version, kind, writer_id, content) \
             VALUES ($1, 999, 1, 'content', 'atem-racing', $2)",
        )
        .bind(&vault_id)
        .bind(envelope(kid1))
        .execute(&mut *writer)
        .await
        .unwrap();

        let finalizer_pool = pool.clone();
        let mut finalizer = tokio::spawn(async move {
            PgAccountStore::new(finalizer_pool)
                .set_key_state("a", KeyMode::On, kid2, &[kid2, kid1], 5)
                .await
        });
        assert!(timeout(Duration::from_millis(100), &mut finalizer).await.is_err());
        writer.commit().await.unwrap();
        assert_eq!(finalizer.await.unwrap().unwrap(), Err(Refused::MigrationIncomplete { obsolete: 1 }));
        let unchanged = accounts.encryption_state("a").await.unwrap();
        assert_eq!((unchanged.mode.as_str(), unchanged.kid.as_deref()), ("enabling", Some(kid2)));

        vault
            .rewrite_encrypted_fields(
                "a",
                &vault_id,
                None,
                None,
                &[VaultRewriteEntry { entry_no: 999, version: 1, content: envelope(kid2) }],
            )
            .await
            .unwrap();
        let on2 = accounts.set_key_state("a", KeyMode::On, kid2, &[kid2, kid1], 6).await.unwrap().unwrap();
        assert_eq!((on2.mode.as_str(), on2.kid.as_deref(), on2.enabled_at), ("on", Some(kid2), Some(2)));
        assert_eq!(accounts.set_key_state("a", KeyMode::Enabling, kid2, &[kid2, kid1], 7).await.unwrap(), Err(Refused::Superseded));
        assert!(matches!(
            vault.append("a", &vault_id, "atem", &envelope(kid1)).await,
            Err(VaultError::EncryptionConflict)
        ));
        database.cleanup().await;
    }
}
