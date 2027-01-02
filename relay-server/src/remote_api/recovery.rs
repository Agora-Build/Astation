//! Account login gates storage visibility; the signed log and native pins own trust.
use std::{
    collections::{BTreeMap, HashMap},
    sync::{Arc, OnceLock},
    time::Instant,
};

use atem_client::{
    backup::KBackupEnvelope,
    canonical::{jcs, StrictValue},
    membership::{Action, Check, Entry, Head, HostNow, MemberStatus, Membership},
    Hash32,
    host_route::{verify_host_route_message, HostRouteRefusal, RelayReply},
};
use axum::{
    body::{to_bytes, Body},
    extract::{Path, Query, State},
    http::{HeaderMap, StatusCode},
    Json,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sqlx::PgPool;
use tokio::sync::Mutex;

use crate::{account_store::VerifyError, integration_feed::{PolicyCheckpoint, PolicyStore}, AppState};

const MAX_PAGE: usize = 262_144;
const MAX_STATE: usize = 16 * 1024 * 1024;
const MAX_INTEGER: u64 = 9_007_199_254_740_991;
type Reply = (StatusCode, Json<Value>);

#[path = "device_enrollment.rs"]
pub(super) mod device_enrollment;

#[path = "manager_requests.rs"]
pub(super) mod manager_requests;

#[path = "manager_handoffs.rs"]
pub(super) mod manager_handoffs;

#[path = "manager_offers.rs"]
pub(super) mod manager_offers;

#[path = "manager_states.rs"]
pub(super) mod manager_states;

#[path = "manager_accounts.rs"]
pub(crate) mod manager_accounts;

#[path = "delegated.rs"]
pub(crate) mod delegated;

#[path = "custody.rs"]
pub(crate) mod custody;

#[path = "host_presence.rs"]
pub(crate) mod host_presence;

#[path = "host_lock.rs"]
pub(crate) mod host_lock;

#[path = "host_link.rs"]
pub(crate) mod host_link;

#[path = "host_mailbox.rs"]
pub(crate) mod host_mailbox;

#[path = "removed_host.rs"]
pub(crate) mod removed_host;

#[path = "delegated_http.rs"]
pub(crate) mod delegated_http;

#[path = "delegated_recovery.rs"]
pub(crate) mod delegated_recovery;

#[path = "verifier_replicas.rs"]
pub(crate) mod verifier_replicas;

#[path = "verifier_reports.rs"]
pub(super) mod verifier_reports;
pub(crate) use verifier_reports::external::ExternalVerifierRequest;

fn error(status: StatusCode, code: &'static str) -> Reply {
    (status, Json(json!({"error":{"code":code}})))
}
fn invalid() -> Reply {
    error(StatusCode::BAD_REQUEST, "invalid_recovery_record")
}
fn unavailable() -> Reply {
    error(
        StatusCode::SERVICE_UNAVAILABLE,
        "recovery_storage_unavailable",
    )
}

/// An account has one device list: its login or its data account already has another.
const ANOTHER_LIST: &str = "account_has_device_list";
/// The list is in `ended_device_lists`: migration 0068 or an operator ended it.
const LIST_ENDED: &str = "device_list_ended";

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Blob {
    bytes: String,
    uploaded_at: u64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Root {
    account: String,
    membership: Value,
    blobs: BTreeMap<u64, Blob>,
    #[serde(default)]
    push: super::push_ingress::PushState,
    #[serde(default)]
    routes: BTreeMap<String, HostBinding>,
    #[serde(default)]
    enrollments: BTreeMap<String, device_enrollment::Record>,
    #[serde(skip)]
    manager_requests: BTreeMap<String, manager_requests::Record>,
    #[serde(skip)]
    manager_presence: BTreeMap<String, manager_requests::Desk>,
    #[serde(skip)]
    manager_handoffs: BTreeMap<String, manager_handoffs::Handoff>,
    #[serde(skip)]
    manager_offers: BTreeMap<String, manager_offers::Record>,
    #[serde(skip)]
    manager_states: BTreeMap<String, manager_states::Kept>,
    #[serde(default)]
    verifier_reports: BTreeMap<String, verifier_reports::Record>,
    #[serde(default)]
    delegated: BTreeMap<String, delegated::Stored>,
    /// Memory stores only; Postgres keeps slots in `station_custody_slots`.
    #[serde(skip)]
    custody: atem_client::custody::ReferenceStore,
}

/// A fresh connection is the generation fence. Presence never substitutes for it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct HostBinding {
    pub genesis: String,
    pub host: String,
    pub(crate) host_trust_gen: u64,
    pub connection: crate::cluster::ConnRef,
    pub room: String,
    pub atem_id: String,
    nonce: [u8; 32],
    proof: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    delegated_feed: Option<delegated::ProvedFeed>,
}

impl Root {
    fn route(&self, binding: &HostBinding) -> Option<&HostBinding> {
        self.routes.get(&binding.host)
    }

    fn current(&self, binding: &HostBinding) -> bool {
        self.route(binding) == Some(binding)
    }
}

#[derive(Debug)]
pub(crate) enum HostRouteError {
    Refused(Value),
    /// Refused as well; what the removed host may still read on that link.
    Removed(Value, removed_host::Removal),
    Suspended(Value),
    Unavailable,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RouteService {
    Allowed,
    LegacyRoomOwner,
    Unavailable,
    Disabled,
    NoOwner,
}

impl RouteService {
    fn allows_relay(self) -> bool {
        matches!(self, Self::Allowed | Self::LegacyRoomOwner)
    }

    fn suspension_text(self) -> Option<&'static str> {
        match self {
            Self::Disabled => Some("service suspended: account disabled at Agora.Build"),
            Self::NoOwner => Some("service suspended: no Agora.Build owner at this Station"),
            Self::Allowed | Self::LegacyRoomOwner | Self::Unavailable => None,
        }
    }
}

/// Carrier A has no route proof; it is usable only while this exact room owner
/// and host connection remain present. A proved replacement still fences it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct OwnerRoute {
    pub genesis: String,
    pub host: String,
    pub room: String,
    pub connection: crate::cluster::ConnRef,
    pub host_trust_gen: u64,
}

impl HostBinding {
    fn valid(&self, log: &Membership) -> bool {
        verify_host_route_message(
            log,
            self.proof.as_bytes(),
            &self.nonce,
            &self.room,
            &self.atem_id,
        )
        .is_ok_and(|route| {
            route.host_id == self.host && log.genesis_hash().to_hex() == self.genesis
                && log.host(&self.host).is_some_and(|host| host.host_trust_gen == self.host_trust_gen)
        })
    }
}

/// Verification transport authority, never a replacement for a host route proof.
#[derive(Clone)]
pub(crate) struct VerificationAuthority {
    manager_key: atem_client::PublicKey,
    original_host: atem_client::membership::entry::HostRecord,
    head_seq: u64,
    generation: u64,
}

/// One root is the transaction/lock unit, including envelope retention and CAS.
pub struct RecoveryStore {
    pool: Option<PgPool>,
    memory: Option<Mutex<HashMap<String, (String, Root)>>>,
    room_ownership: Option<(String, String)>,
    manager_request_origin: Option<String>,
    verifier_portal: OnceLock<crate::integration_feed::FeedBinding>,
    delegated_origin: OnceLock<String>,
    delegated_recovery: OnceLock<delegated_recovery::Binding>,
    recovery_review_only: OnceLock<()>,
    verifier_replicas: OnceLock<verifier_replicas::ReplicaRegistry>,
    pub(crate) signing_ceilings: OnceLock<crate::service_signing_ceilings::SigningCeilings>,
    delegated_changes: tokio::sync::watch::Sender<u64>,
    #[cfg(test)]
    directories: std::sync::Mutex<HashMap<String, (String, crate::scopes::Directory)>>,
}

impl RecoveryStore {
    pub(crate) fn pool(&self) -> Option<PgPool> { self.pool.clone() }

    pub(crate) fn set_verifier_portal(&self, portal: &crate::integration_feed::FeedBinding) -> Result<(), ()> {
        if self.verifier_portal.get_or_init(|| portal.clone()) != portal { return Err(()); }
        Ok(())
    }

    pub(crate) async fn configure_delegated(&self, origin: &str, generation: i64) -> Result<(), &'static str> {
        if self.recovery_review_only.get().is_some() {
            return Err("recovery review mode cannot enable delegated work");
        }
        let binding = delegated_recovery::Binding::new(origin, generation)?;
        // Retain even a failed attempt, so this store cannot silently become an
        // unfenced ordinary host route if initialization fails or is cancelled.
        if self.delegated_recovery.get_or_init(|| binding.clone()) != &binding {
            return Err("delegated recovery binding cannot change in a running store");
        }
        if let Some(pool) = &self.pool {
            let status = binding.initialize_with_signing_store(pool, false, self.signing_ceilings.get()).await
                .map_err(|_| "cannot establish durable delegated recovery fence")?;
            if !status.ready || status.generation != generation {
                return Err("delegated recovery is fenced; complete snapshot recovery is required");
            }
        } else if self.memory.is_none() {
            return Err("delegated host work requires durable recovery storage");
        }
        if self.delegated_origin.get_or_init(|| origin.into()) != origin {
            return Err("delegated origin already configured");
        }
        Ok(())
    }

    pub(crate) fn delegated_enabled(&self) -> bool { self.delegated_origin.get().is_some() }

    pub(crate) fn active_delegated_binding(&self) -> Option<&delegated_recovery::Binding> {
        self.delegated_origin.get().and(self.delegated_recovery.get())
    }

    pub(crate) fn closed_review_binding(&self) -> Option<&delegated_recovery::Binding> {
        self.recovery_review_only.get().and(self.delegated_recovery.get())
    }

    pub(crate) fn collects_portal_checkpoint(&self, origin: &str) -> bool {
        (self.delegated_enabled() || self.recovery_review_only.get().is_some())
            && self.delegated_recovery.get().is_some_and(|binding| binding.origin == origin)
    }

    pub(crate) async fn configure_recovery_review(&self, origin: &str, generation: i64) -> Result<(), &'static str> {
        if self.delegated_enabled() {
            return Err("recovery review requires disabled delegated work");
        }
        let binding = delegated_recovery::Binding::new(origin, generation)?;
        let pool = self.pool.as_ref().ok_or("recovery review requires durable storage")?;
        self.recovery_review_only.get_or_init(|| ());
        if self.delegated_recovery.get_or_init(|| binding.clone()) != &binding {
            return Err("recovery review binding cannot change in a running store");
        }
        let status = delegated_recovery::inspect(pool, origin).await
            .map_err(|_| "cannot inspect the recovery fence")?;
        if !status.is_some_and(|status| !status.ready && status.generation == generation) {
            return Err("recovery review requires an existing closed fence at the exact generation");
        }
        Ok(())
    }

    pub(crate) async fn recovery_plan_outcome(&self, genesis: &str, plan: &str, owner: &str) -> Reply {
        let (Some(pool), Some(binding)) = (&self.pool, self.delegated_recovery.get()) else { return unavailable() };
        match tokio::time::timeout(std::time::Duration::from_secs(10),
            delegated_recovery::plan::outcome::for_owner(pool, binding, genesis, plan, owner)).await {
            Ok(Ok(outcome)) => (StatusCode::OK, Json(outcome)),
            Ok(Err(sqlx::Error::RowNotFound)) => error(StatusCode::NOT_FOUND, "recovery_record_not_found"),
            _ => error(StatusCode::SERVICE_UNAVAILABLE, "recovery_review_unavailable"),
        }
    }

    pub(crate) async fn control_recovery_review(&self, genesis: &str, owner: &str) -> Reply {
        let (Some(pool), Some(binding)) = (&self.pool, self.delegated_recovery.get()) else {
            return unavailable();
        };
        match tokio::time::timeout(std::time::Duration::from_secs(10),
            delegated_recovery::plan::review_for_owner(pool, binding, genesis, owner)).await {
            Ok(Ok(review)) => (StatusCode::OK, Json(review)),
            Ok(Err(sqlx::Error::RowNotFound)) => error(StatusCode::NOT_FOUND, "recovery_record_not_found"),
            _ => error(StatusCode::SERVICE_UNAVAILABLE, "recovery_review_unavailable"),
        }
    }

    pub(crate) async fn control_recovery_originals(&self, genesis: &str, plan: &str, review: &str,
        offset: usize, owner: &str) -> Reply {
        let (Some(pool), Some(binding)) = (&self.pool, self.delegated_recovery.get()) else { return unavailable() };
        match tokio::time::timeout(std::time::Duration::from_secs(10),
            delegated_recovery::plan::originals_for_owner(pool, binding, genesis, owner, plan, review, offset)).await {
            Ok(Ok(Some(page))) => (StatusCode::OK, Json(page)),
            Ok(Ok(None)) => error(StatusCode::CONFLICT, "recovery_plan_changed"),
            Ok(Err(sqlx::Error::RowNotFound)) => error(StatusCode::NOT_FOUND, "recovery_record_not_found"),
            _ => error(StatusCode::SERVICE_UNAVAILABLE, "recovery_review_unavailable"),
        }
    }

    pub(crate) async fn reserve_control_copy(&self, genesis: &str, owner: &str, request: delegated_recovery::plan::copy_reservations::Request) -> Reply {
        use delegated_recovery::plan::copy_reservations::{reserve, Error};
        let (Some(pool), Some(binding)) = (&self.pool, self.delegated_recovery.get()) else { return unavailable() };
        match tokio::time::timeout(std::time::Duration::from_secs(10), reserve(pool, binding, genesis, owner, request)).await {
            Ok(Ok(receipt)) => (StatusCode::OK, Json(receipt)),
            Ok(Err(Error::Changed)) => error(StatusCode::CONFLICT, "recovery_plan_changed"),
            Ok(Err(Error::Clock)) => error(StatusCode::SERVICE_UNAVAILABLE, "recovery_clock_wait"),
            Ok(Err(Error::Limit)) => error(StatusCode::TOO_MANY_REQUESTS, "recovery_copy_limit"),
            Ok(Err(Error::Storage(sqlx::Error::RowNotFound))) => error(StatusCode::NOT_FOUND, "recovery_record_not_found"),
            _ => error(StatusCode::SERVICE_UNAVAILABLE, "recovery_review_unavailable"),
        }
    }

    pub(crate) async fn mint_signer_challenge(&self, genesis: &str, owner: &str, request: delegated_recovery::plan::signer_challenges::Request) -> Reply {
        use delegated_recovery::plan::signer_challenges::MintError;
        let (Some(pool), Some(binding)) = (&self.pool, self.delegated_recovery.get()) else { return unavailable() };
        match tokio::time::timeout(std::time::Duration::from_secs(10),
            delegated_recovery::plan::signer_challenges::mint(pool, binding, genesis, owner, request)).await {
            Ok(Ok(challenge)) => (StatusCode::OK, Json(challenge)),
            Ok(Err(MintError::ContextChanged)) => error(StatusCode::CONFLICT, "recovery_plan_changed"),
            Ok(Err(MintError::Limit)) => error(StatusCode::TOO_MANY_REQUESTS, "signer_challenge_limit"),
            Ok(Err(MintError::Storage(sqlx::Error::RowNotFound))) => error(StatusCode::NOT_FOUND, "recovery_record_not_found"),
            _ => error(StatusCode::SERVICE_UNAVAILABLE, "recovery_review_unavailable"),
        }
    }

    pub(crate) async fn submit_signer_report(&self, genesis: &str, owner: &str, input: &Value) -> Reply {
        use delegated_recovery::plan::signer_reports::{submit, SubmitError};
        let (Some(pool), Some(binding)) = (&self.pool, self.delegated_recovery.get()) else { return unavailable() };
        match tokio::time::timeout(std::time::Duration::from_secs(10), submit(pool, binding, genesis, owner, input)).await {
            Ok(Ok(receipt)) => (StatusCode::OK, Json(receipt)),
            Ok(Err(SubmitError::Invalid)) => invalid(),
            Ok(Err(SubmitError::Changed)) => error(StatusCode::CONFLICT, "recovery_plan_changed"),
            Ok(Err(SubmitError::Limit)) => error(StatusCode::TOO_MANY_REQUESTS, "signer_report_limit"),
            Ok(Err(SubmitError::Storage(sqlx::Error::RowNotFound))) => error(StatusCode::NOT_FOUND, "recovery_record_not_found"),
            _ => error(StatusCode::SERVICE_UNAVAILABLE, "recovery_review_unavailable"),
        }
    }

    pub(crate) async fn retain_control_recovery_copies(&self, genesis: &str, plan: &str, owner: &str, bytes: &[u8]) -> Reply {
        let (Some(pool), Some(binding)) = (&self.pool, self.delegated_recovery.get()) else {
            return unavailable();
        };
        match tokio::time::timeout(std::time::Duration::from_secs(10),
            delegated_recovery::plan::signatures::retain_for_owner(pool, binding, genesis, plan, bytes, owner)).await {
            Ok(Ok(receipt)) => (StatusCode::OK, Json(receipt)),
            Ok(Err(sqlx::Error::RowNotFound)) => error(StatusCode::NOT_FOUND, "recovery_record_not_found"),
            _ => error(StatusCode::SERVICE_UNAVAILABLE, "recovery_review_unavailable"),
        }
    }

    pub(crate) async fn configure_verifier_replicas(&self, raw: &str) -> Result<(), &'static str> {
        let configuration = verifier_replicas::Configuration::parse(raw)?;
        if !self.delegated_enabled() || self.verifier_replicas.get().is_some() {
            return Err("verifier reports require an initialized delegated deployment and configure only once");
        }
        let pool = self.pool.clone().ok_or("verifier reports require durable storage")?;
        let binding = self.delegated_recovery.get().cloned().ok_or("recovery generation is not configured")?;
        let registry = verifier_replicas::ReplicaRegistry::register(pool, binding, configuration).await
            .map_err(|_| "cannot acquire the verifier replica slot; drain its previous process first")?;
        self.verifier_replicas.set(registry).map_err(|_| "verifier reports already configured")
    }

    pub(crate) fn verifier_replicas(&self) -> Option<&verifier_replicas::ReplicaRegistry> {
        self.verifier_replicas.get()
    }

    pub(crate) async fn delegated_operation(&self, genesis: &str, owner: &str, command: delegated::Command) -> Reply {
        let Some(origin) = self.delegated_origin.get() else { return unavailable() };
        self.perform(genesis, owner, Operation::Delegated {
            origin: origin.clone(), binding: None, command,
        }).await
    }

    /// Bounded internal scan for report delivery, never exposed to callers.
    pub(crate) async fn delegated_accounts(&self, after: &str) -> Option<Vec<(String, String)>> {
        let origin = self.delegated_origin.get()?;
        if let Some(memory) = &self.memory {
            let roots = memory.lock().await;
            let mut page: Vec<_> = roots.iter().filter(|(genesis, (_, root))|
                genesis.as_str() > after && root.delegated.contains_key(origin))
                .map(|(genesis, (owner, _))| (genesis.clone(), owner.clone())).collect();
            page.sort();
            page.truncate(32);
            return Some(page);
        }
        sqlx::query_as("SELECT genesis_hash,account_subject FROM remote_recovery_roots WHERE genesis_hash>$1 AND state->'delegated' ? $2 ORDER BY genesis_hash LIMIT 32")
            .bind(after).bind(origin).fetch_all(self.pool.as_ref()?).await.ok()
    }

    pub(crate) fn notify_delegated_change(&self) {
        self.delegated_changes.send_modify(|version| *version = version.wrapping_add(1));
    }

    pub(crate) fn delegated_changes(&self) -> tokio::sync::watch::Receiver<u64> {
        self.delegated_changes.subscribe()
    }

    #[cfg(test)]
    pub(crate) async fn prepare_delegated(&self, binding: &HostBinding) -> bool {
        self.with_delegated_route(binding, || std::future::ready(())).await.is_some()
    }

    pub(crate) async fn with_delegated_route<T, F, Fut>(&self, binding: &HostBinding, action: F) -> Option<T>
    where F: FnOnce() -> Fut, Fut: std::future::Future<Output = T> {
        let origin = self.delegated_origin.get()?;
        self.with_root(&binding.genesis, &binding.room, |root, log| delegated::current_link(root, log, origin, binding),
            |_, _| action()).await
    }

    pub(crate) async fn with_mailbox_route<T, F, Fut>(&self, binding: &HostBinding, action: F) -> Option<T>
    where F: FnOnce() -> Fut, Fut: std::future::Future<Output = T> {
        let origin = self.delegated_origin.get()?;
        self.with_root_service(&binding.genesis, &binding.room,
            |root, log| delegated::current_link(root, log, origin, binding),
            |_, _, service| async move {
                if service == RouteService::Allowed { Some(action().await) } else { None }
            }).await?
    }

    /// Snapshot and queue admission share the membership/route lock. A delayed
    /// result cannot cross a trust-generation change or a replacement socket.
    pub(crate) async fn with_delegated_response<T, F, Fut>(&self, binding: &HostBinding,
        call: Option<&atem_client::control::ToStation>, action: F) -> Option<T>
    where F: FnOnce(Result<Option<Value>, delegated::Fault>) -> Fut,
        Fut: std::future::Future<Output = T>,
    {
        let origin = self.delegated_origin.get()?;
        self.with_root(&binding.genesis, &binding.room,
            |root, log| delegated::current_link(root, log, origin, binding),
            |root, log| {
                let response = match call {
                    Some(call) => delegated::response(root, origin, log, call, now().wall_ms),
                    None => delegated::heads(root, origin, log, now().wall_ms).map(Some),
                };
                action(response)
            }).await
    }

    pub(crate) async fn acknowledge_delegated(&self, binding: &HostBinding,
        ack: atem_client::control::ControlAck) -> Reply
    {
        let Some(origin) = self.delegated_origin.get() else { return unavailable() };
        self.perform_scoped(&binding.genesis, None, Operation::Delegated {
            origin: origin.clone(), binding: Some(binding.clone()), command: delegated::Command::Ack(ack),
        }).await
    }

    pub(crate) async fn integration_log(&self, genesis: &str, owner: &str) -> Option<Membership> {
        let reply = self.perform(genesis, owner, Operation::IntegrationSnapshot).await;
        if reply.0 != StatusCode::OK { return None; }
        let account = reply.1.0["account"].as_str()?;
        Membership::from_stored(account, &Hash32::from_hex(genesis).ok()?, &reply.1.0["membership"]).ok()
    }
    /// The device list at the Station's head and the login that owns it, as the scope
    /// routes read it. A plain read: the list's lock isn't taken.
    pub(crate) async fn directory(&self, genesis: &str) -> Result<Option<(String, crate::scopes::Directory)>, sqlx::Error> {
        #[cfg(test)]
        if let Some(listed) = self.directories.lock().unwrap().get(genesis) {
            return Ok(Some(listed.clone()));
        }
        let Ok(hash) = Hash32::from_hex(genesis) else { return Ok(None) };
        let stored: Option<(String, String, Value)> = if let Some(memory) = &self.memory {
            memory.lock().await.get(genesis).map(|(owner, root)| (owner.clone(), root.account.clone(), root.membership.clone()))
        } else if let Some(pool) = &self.pool {
            sqlx::query_as("SELECT account_subject, state->>'account', state->'membership' FROM remote_recovery_roots WHERE genesis_hash = $1")
                .bind(genesis).fetch_optional(pool).await?
        } else {
            None
        };
        stored.map(|(owner, account, membership)| Ok((owner, head_directory(&account, &hash, &membership)?))).transpose()
    }

    /// Whether a write can lock `genesis`'s list and read it again: it is read from Postgres.
    pub(crate) fn locks(&self, genesis: &str) -> bool {
        #[cfg(test)]
        if self.directories.lock().unwrap().contains_key(genesis) {
            return false;
        }
        let _ = genesis;
        self.pool.is_some()
    }

    /// The list at its head, read under the lock an append holds (`locked_root`)
    /// for the rest of `connection`'s transaction.
    pub(crate) async fn locked_directory(connection: &mut sqlx::PgConnection, genesis: &str) -> Result<Option<crate::scopes::Directory>, sqlx::Error> {
        let Ok(hash) = Hash32::from_hex(genesis) else { return Ok(None) };
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))").bind(genesis).execute(&mut *connection).await?;
        let stored: Option<(String, Value)> =
            sqlx::query_as("SELECT state->>'account', state->'membership' FROM remote_recovery_roots WHERE genesis_hash = $1")
                .bind(genesis).fetch_optional(&mut *connection).await?;
        stored.map(|(account, membership)| head_directory(&account, &hash, &membership)).transpose()
    }

    /// The test seam: a list as the scope routes read it, without signed entries.
    #[cfg(test)]
    pub(crate) fn set_directory(&self, genesis: &str, owner: &str, directory: crate::scopes::Directory) {
        self.directories.lock().unwrap().insert(genesis.to_owned(), (owner.to_owned(), directory));
    }

    pub(crate) async fn admit_host(
        &self,
        text: &str,
        nonce: [u8; 32],
        room: &str,
        atem_id: &str,
        connection: crate::cluster::ConnRef,
    ) -> Result<(HostBinding, Value), HostRouteError> {
        // This untrusted selector only locates the anchored log. The shared verifier
        // validates the exact message and its account, head, key and challenge.
        let malformed = || {
            HostRouteError::Refused(
                RelayReply::refused(&HostRouteRefusal::Malformed("message")).to_json(),
            )
        };
        let value = StrictValue::parse(text.as_bytes(), 16_384).map_err(|_| malformed())?;
        let genesis = value.value()["proof"]["body"]["genesis_hash"]
            .as_str()
            .ok_or_else(malformed)?;
        let reply = self
            .perform_scoped(
                genesis,
                None,
                Operation::HostRoute {
                    text: text.into(),
                    nonce,
                    room: room.into(),
                    atem_id: atem_id.into(),
                    connection,
                    delegated_origin: self.delegated_origin.get().cloned(),
                },
            )
            .await;
        if reply.0 != StatusCode::OK {
            return Err(if reply.0 == StatusCode::FORBIDDEN && reply.1.0["code"] == "service_suspended" {
                HostRouteError::Suspended(reply.1.0)
            } else if reply.0 == StatusCode::GONE {
                match removed_host::Removal::from_json(&reply.1.0["entries"]) {
                    Some(removal) => HostRouteError::Removed(reply.1.0["refusal"].clone(), removal),
                    None => HostRouteError::Unavailable,
                }
            } else if reply.0 == StatusCode::SERVICE_UNAVAILABLE {
                HostRouteError::Unavailable
            } else {
                HostRouteError::Refused(if reply.1 .0["type"] == "relay" {
                    reply.1 .0
                } else {
                    RelayReply::refused(&HostRouteRefusal::UnknownHost).to_json()
                })
            });
        }
        Ok((
            serde_json::from_value(reply.1 .0["binding"].clone()).map_err(|_| malformed())?,
            reply.1 .0,
        ))
    }

    /// Keep the membership/binding lock until queue admission or presence publication.
    /// The action must not recursively enter this store or wait for a peer's ACK.
    pub(crate) async fn with_host_route<T, F, Fut>(
        &self,
        binding: &HostBinding,
        action: F,
    ) -> Option<T>
    where
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = T>,
    {
        self.with_root(
            &binding.genesis, &binding.room,
            |root, log| root.current(binding) && binding.valid(log),
            |_, _| action(),
        )
        .await
    }

    /// A channel may close because its association changed or because the
    /// account lost service. Only the same still-proved link can learn the latter.
    pub(crate) async fn with_host_suspension<T, F, Fut>(&self, binding: &HostBinding, action: F) -> Option<T>
    where F: FnOnce(&'static str) -> Fut, Fut: std::future::Future<Output = T> {
        self.with_root_service(&binding.genesis, &binding.room,
            |root, log| root.current(binding) && binding.valid(log),
            |_, _, service| async move { Some(action(service.suspension_text()?).await) }).await?
    }

    pub(crate) async fn with_owner_route<T, F, Fut>(
        &self,
        route: &OwnerRoute,
        proved: Option<&HostBinding>,
        action: F,
    ) -> Option<T>
    where
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = T>,
    {
        self.with_root(
            &route.genesis, &route.room,
            |root, log| {
                // A socket that once proved its identity cannot become an
                // unproved owner-present route when that proof is invalidated.
                proved.is_none_or(|binding| {
                    binding.genesis == route.genesis && binding.host == route.host
                        && binding.room == route.room && binding.connection == route.connection
                        && root.current(binding) && binding.valid(log)
                }) && log.host(&route.host)
                    .is_some_and(|host| host.host_trust_gen == route.host_trust_gen)
                    && root
                        .routes
                        .get(&route.host)
                        .filter(|binding| binding.valid(log))
                        .is_none_or(|binding| binding.connection == route.connection)
            },
            |_, _| action(),
        )
        .await
    }

    pub(crate) async fn start_verification(
        &self,
        binding: &HostBinding,
        generation: u64,
    ) -> Option<VerificationAuthority> {
        self.with_root(
            &binding.genesis, &binding.room,
            |root, log| {
                root.current(binding)
                    && binding.valid(log)
                    && log.frozen().is_none()
                    && log
                        .host(&binding.host)
                        .is_some_and(|h| generation > h.host_trust_gen)
                    && log
                        .member(&binding.room)
                        .is_some_and(|m| m.status == MemberStatus::Active && m.member.is_manager())
            },
            |_, log| {
                let authority = VerificationAuthority {
                    manager_key: log.member(&binding.room).unwrap().member.auth_key.clone(),
                    original_host: log.host(&binding.host).unwrap().clone(),
                    head_seq: log.head().seq,
                    generation,
                };
                async move { authority }
            },
        )
        .await
    }

    /// Serialize completion queue admission with membership changes. The old proof
    /// stays invalid: this admits only a separately bounded verification transport.
    pub(crate) async fn with_verification<T, F, Fut>(
        &self,
        binding: &HostBinding,
        authority: &VerificationAuthority,
        completion: bool,
        action: F,
    ) -> Option<T>
    where
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = T>,
    {
        self.with_root(
            &binding.genesis, &binding.room,
            |root, log| {
                let manager_current = log.member(&binding.room).is_some_and(|m| {
                    m.status == MemberStatus::Active
                        && m.member.is_manager()
                        && m.member.auth_key == authority.manager_key
                });
                let replaced = root.route(binding).is_some_and(|route| route != binding);
                let removed = log.entries().iter().any(|entry| {
                    entry.seq > authority.head_seq
                        && matches!(&entry.action, Action::RemoveHost { host_id } if host_id == &binding.host)
                });
                if log.frozen().is_some() || !manager_current || replaced || removed {
                    return false;
                }
                let original = !completion
                    && log.host(&binding.host) == Some(&authority.original_host)
                    && root.current(binding)
                    && binding.valid(log);
                let published = log.host(&binding.host).is_some_and(|host| {
                    let latest = log.entries().iter().rev().find(|entry| {
                        matches!(&entry.action, Action::AddHost { host } if host.host_id == binding.host)
                    });
                    host.host_trust_gen == authority.generation
                        && latest.is_some_and(|entry| {
                            entry.seq > authority.head_seq && entry.signer == binding.room
                        })
                });
                original || published
            },
            |_, _| action(),
        ).await
    }

    async fn with_root<T, P, F, Fut>(&self, genesis: &str, room: &str, predicate: P, action: F) -> Option<T>
    where
        P: FnOnce(&Root, &Membership) -> bool,
        F: FnOnce(&Root, &Membership) -> Fut,
        Fut: std::future::Future<Output = T>,
    {
        self.with_root_service(genesis, room, predicate, |root, log, service| {
            let action = service.allows_relay().then(|| action(root, log));
            async move { Some(action?.await) }
        }).await?
    }

    async fn with_root_service<T, P, F, Fut>(&self, genesis: &str, room: &str, predicate: P, action: F)
        -> Option<T>
    where
        P: FnOnce(&Root, &Membership) -> bool,
        F: FnOnce(&Root, &Membership, RouteService) -> Fut,
        Fut: std::future::Future<Output = T>,
    {
        tokio::time::timeout(
            std::time::Duration::from_secs(3),
            self.with_root_inner(genesis, room, predicate, action),
        )
        .await
        .ok()
        .flatten()
    }

    async fn with_root_inner<T, P, F, Fut>(
        &self,
        genesis: &str,
        room: &str,
        predicate: P,
        action: F,
    ) -> Option<T>
    where
        P: FnOnce(&Root, &Membership) -> bool,
        F: FnOnce(&Root, &Membership, RouteService) -> Fut,
        Fut: std::future::Future<Output = T>,
    {
        let valid = |root: &Root| {
            let Ok(hash) = Hash32::from_hex(genesis) else {
                return None;
            };
            let Ok(mut log) = Membership::from_stored(&root.account, &hash, &root.membership)
            else {
                return None;
            };
            log.advance(&now());
            predicate(root, &log).then_some(log)
        };
        if let Some(memory) = &self.memory {
            let roots = memory.lock().await;
            let (_, root) = roots.get(genesis)?;
            let log = valid(root)?;
            return Some(action(root, &log, RouteService::Allowed).await);
        }
        let pool = self.pool.as_ref()?;
        let mut tx = pool.begin().await.ok()?;
        self.lock_delegated_recovery(&mut tx).await.ok()?;
        let policy = self.lock_route_policy(&mut tx).await.ok()?;
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(genesis)
            .execute(&mut *tx)
            .await
            .ok()?;
        let saved: Option<(String,Value)> = sqlx::query_as(
            "SELECT account_subject,state FROM remote_recovery_roots WHERE genesis_hash = $1 FOR UPDATE",
        )
        .bind(genesis)
        .fetch_optional(&mut *tx)
        .await
        .ok()?;
        let (principal,state) = saved?;
        let root: Root = serde_json::from_value(state).ok()?;
        let log = valid(&root)?;
        let service = Self::route_service(&mut tx, policy.as_ref(), &principal, &root.account, genesis, room).await.ok()?;
        if service == RouteService::Unavailable {
            tracing::info!("The stored Agora.Build policy can't confirm a live host route now: code={}", crate::relay::mask_code(room));
        }
        // No state changes: dropping the read transaction releases its locks.
        Some(action(&root, &log, service).await)
    }

    // A Portal refresh can hold the policy row while reconciling this same root.
    // Wait for committed policy before taking any room or root lock.
    pub(super) async fn lock_route_policy(
        &self, db: &mut sqlx::PgConnection,
    ) -> Result<Option<PolicyCheckpoint>, sqlx::Error> {
        let Some(station) = self.route_policy_station()? else {
            return Ok(None);
        };
        let policy = tokio::time::timeout(PolicyStore::ROUTE_POLICY_WAIT,
            PolicyStore::lock_before_route(db, station)).await
            .map_err(|_| sqlx::Error::Protocol("Station route policy wait timed out".into()))?
            .map_err(|_| sqlx::Error::Protocol("invalid Station route policy".into()))?;
        Ok(Some(policy))
    }

    /// Only the built-in Station applies Portal route policy.
    fn route_policy_station(&self) -> Result<Option<&crate::integration_feed::FeedBinding>, sqlx::Error> {
        let Some(origin) = self
            .delegated_origin
            .get()
            .filter(|s| crate::account_identity::built_in_station(s))
        else {
            return Ok(None);
        };
        self.verifier_portal.get().filter(|s| &s.station_origin == origin).map(Some)
            .ok_or_else(|| sqlx::Error::Protocol("missing built-in Station route policy".into()))
    }

    async fn route_service(
        db: &mut sqlx::PgConnection, policy: Option<&PolicyCheckpoint>,
        principal: &str, account: &str, genesis: &str, room: &str,
    ) -> Result<RouteService, sqlx::Error> {
        let Some(policy) = policy else { return Ok(RouteService::Allowed) };
        delegated_recovery::route_ownership::route_service(
            db, policy, principal, account, genesis, room,
        )
        .await
    }

    pub fn disabled() -> Arc<Self> {
        Arc::new(Self {
            pool: None,
            memory: None,
            room_ownership: None,
            manager_request_origin: None,
            verifier_portal: OnceLock::new(),
            delegated_origin: OnceLock::new(),
            delegated_recovery: OnceLock::new(),
            recovery_review_only: OnceLock::new(),
            verifier_replicas: OnceLock::new(),
            signing_ceilings: OnceLock::new(),
            delegated_changes: tokio::sync::watch::channel(0).0,
            #[cfg(test)]
            directories: Default::default(),
        })
    }
    pub fn postgres(pool: PgPool) -> Arc<Self> {
        Self::postgres_for_station(pool, None, None, None)
    }

    pub(crate) fn postgres_for_station(pool: PgPool, public_origin: Option<&str>, audience: Option<&str>, issuer: Option<&str>) -> Arc<Self> {
        let room_ownership = crate::account_identity::room_ownership_scope(public_origin, audience, issuer);
        Arc::new(Self {
            pool: Some(pool),
            memory: None,
            room_ownership,
            manager_request_origin: audience.filter(|origin| crate::account_identity::station_origin(origin)
                && public_origin.is_none_or(|public| public == *origin)).map(str::to_owned),
            verifier_portal: OnceLock::new(),
            delegated_origin: OnceLock::new(),
            delegated_recovery: OnceLock::new(),
            recovery_review_only: OnceLock::new(),
            verifier_replicas: OnceLock::new(),
            signing_ceilings: OnceLock::new(),
            delegated_changes: tokio::sync::watch::channel(0).0,
            #[cfg(test)]
            directories: Default::default(),
        })
    }
    pub fn is_durable(&self) -> bool {
        self.pool.is_some()
    }

    pub(crate) fn route_storage_enabled(&self) -> bool {
        self.pool.is_some() || self.memory.is_some()
    }

    pub async fn collect_expired(&self) -> Result<(), sqlx::Error> {
        let Some(pool) = &self.pool else {
            return Ok(());
        };
        sqlx::query("DELETE FROM station_manager_requests WHERE retain_until_ms <= $1")
            .bind(now().wall_ms as i64).execute(pool).await?;
        sqlx::query("DELETE FROM station_manager_presence WHERE retain_until_ms <= $1")
            .bind(now().wall_ms as i64).execute(pool).await?;
        sqlx::query("DELETE FROM station_manager_offers WHERE retain_until_ms <= $1")
            .bind(now().wall_ms as i64).execute(pool).await?;
        crate::credentials::collect_fetch_log(pool, now().wall_ms as i64).await?;
        if self.active_delegated_binding().is_some() {
            sqlx::query("DELETE FROM station_host_mail WHERE expires_at <= $1")
                .bind(now().wall_ms as i64).execute(pool).await?;
        }
        let mut cursor = String::new();
        loop {
            let roots: Vec<(String, String)> = sqlx::query_as(
                "SELECT genesis_hash, account_subject FROM remote_recovery_roots WHERE genesis_hash > $1 ORDER BY genesis_hash LIMIT 64")
                .bind(&cursor).fetch_all(pool).await?;
            if roots.is_empty() {
                break;
            }
            for (genesis, owner) in &roots {
                let hash = Hash32::from_hex(genesis)
                    .map_err(|_| sqlx::Error::Protocol("invalid recovery root".into()))?;
                let _ = self
                    .database(pool, genesis, Some(owner), hash, Operation::Collect)
                    .await?;
            }
            cursor = roots.last().unwrap().0.clone();
        }
        Ok(())
    }
    #[cfg(test)]
    pub fn memory() -> Arc<Self> {
        Arc::new(Self {
            pool: None,
            memory: Some(Mutex::new(HashMap::new())),
            room_ownership: None,
            manager_request_origin: Some("https://station.test".into()),
            verifier_portal: OnceLock::new(),
            delegated_origin: OnceLock::new(),
            delegated_recovery: OnceLock::new(),
            recovery_review_only: OnceLock::new(),
            verifier_replicas: OnceLock::new(),
            signing_ceilings: OnceLock::new(),
            delegated_changes: tokio::sync::watch::channel(0).0,
            #[cfg(test)]
            directories: Default::default(),
        })
    }

    #[cfg(test)]
    pub(crate) async fn append_test_entry(&self, genesis: &str, subject: &str, entry: Entry, expected: Head) -> StatusCode {
        self.perform(genesis, subject, Operation::Append { entry, expected }).await.0
    }

    pub(super) async fn perform(&self, genesis: &str, subject: &str, operation: Operation) -> Reply {
        self.perform_scoped(genesis, Some(subject), operation).await
    }

    pub(super) async fn push(&self, ingress: super::push_ingress::Ingress) -> Option<Value> {
        let genesis = ingress.object.body()["genesis_hash"].as_str()?.to_owned();
        let reply = self.perform_scoped(&genesis, None, Operation::Push(ingress)).await;
        (reply.0 == StatusCode::OK).then_some(reply.1.0)
    }

    async fn perform_scoped(&self, genesis: &str, subject: Option<&str>, operation: Operation) -> Reply {
        let changed = matches!(&operation, Operation::Append { .. }
            | Operation::Delegated { command: delegated::Command::Publish { .. }
                | delegated::Command::Owner(delegated::OwnerCommand::Publish { .. }), .. });
        let hash = match Hash32::from_hex(genesis) {
            Ok(h) => h,
            Err(_) => return invalid(),
        };
        let reply = if let Some(memory) = &self.memory {
            let mut roots = memory.lock().await;
            if roots
                .get(genesis)
                .is_some_and(|(owner, _)| subject.is_some_and(|subject| owner != subject))
            {
                return error(StatusCode::NOT_FOUND, "recovery_record_not_found");
            }
            let owner = roots.get(genesis).map(|(owner, _)| owner.as_str()).or(subject).map(str::to_owned);
            let Some(owner) = owner else { return error(StatusCode::NOT_FOUND, "recovery_record_not_found") };
            match apply(
                roots.get(genesis).map(|(_, root)| root.clone()),
                hash,
                operation,
                now(),
            ) {
                Ok((root, _)) if !roots.contains_key(genesis)
                    && roots.values().any(|(login, other)| *login == owner || other.account == root.account) =>
                {
                    error(StatusCode::CONFLICT, ANOTHER_LIST)
                }
                Ok((root, reply)) => {
                    roots.insert(genesis.to_owned(), (owner, root));
                    reply
                }
                Err(reply) => reply,
            }
        } else if let Some(pool) = &self.pool {
            match self.database(pool, genesis, subject, hash, operation).await {
                Ok(reply) => reply,
                Err(e) => {
                    tracing::error!("recovery store transaction failed: {}", e);
                    unavailable()
                }
            }
        } else {
            unavailable()
        };
        if changed && reply.0 == StatusCode::OK {
            self.notify_delegated_change();
        }
        reply
    }

    async fn database(
        &self,
        pool: &PgPool,
        genesis: &str,
        subject: Option<&str>,
        hash: Hash32,
        operation: Operation,
    ) -> Result<Reply, sqlx::Error> {
        let mut tx = pool.begin().await?;
        if matches!(&operation, Operation::VerifierReport { .. }) {
            sqlx::query("SET LOCAL statement_timeout='5s'").execute(&mut *tx).await?;
        }
        if self.verifier_replicas.get().is_some()
            || matches!(&operation, Operation::Delegated { .. } | Operation::HostRoute { .. } | Operation::VerifierReport { .. }) {
            self.lock_delegated_recovery(&mut tx).await?;
        }
        if matches!(&operation, Operation::Push(_) | Operation::Collect) {
            // These operations change pending seens. An eviction may touch another
            // root, so take the account lock before any one root's row lock.
            sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended(account_subject, tableoid::bigint)) \
                         FROM remote_recovery_roots WHERE genesis_hash = $1")
                .bind(genesis).execute(&mut *tx).await?;
        }
        let reply = self.database_apply(&mut tx, genesis, subject, hash, operation).await?;
        tx.commit().await?;
        Ok(reply)
    }

    /// Reporting holds the recovery fence in its existing transaction through
    /// HTTP delivery and ledger settlement; no second connection/lock is nested.
    pub(crate) async fn delegated_operation_in(&self, connection: &mut sqlx::PgConnection,
        genesis: &str, subject: &str, command: delegated::Command) -> Result<Reply, sqlx::Error>
    {
        let Some(origin) = self.delegated_origin.get() else { return Ok(unavailable()) };
        self.lock_delegated_recovery(connection).await?;
        let Ok(hash) = Hash32::from_hex(genesis) else { return Ok(invalid()) };
        self.database_apply(connection, genesis, Some(subject), hash, Operation::Delegated {
            origin: origin.clone(), binding: None, command,
        }).await
    }

    async fn database_apply(&self, connection: &mut sqlx::PgConnection, genesis: &str,
        subject: Option<&str>, hash: Hash32, operation: Operation) -> Result<Reply, sqlx::Error>
    {
        let admitted_room = match &operation {
            Operation::HostRoute { room, .. } => Some(room.clone()),
            Operation::Delegated { binding: Some(binding), .. } => Some(binding.room.clone()),
            _ => None,
        };
        let policy = if admitted_room.is_some() { self.lock_route_policy(connection).await? } else { None };
        if let (Operation::HostRoute { room, .. }, Some(_)) = (&operation, &self.room_ownership) {
            delegated_recovery::route_ownership::lock_rooms(connection, &[room]).await?;
        }
        let saved = Self::locked_root(connection, genesis).await?;
        if saved.as_ref().is_some_and(|(owner, _)| subject.is_some_and(|subject| owner != subject)) {
            return Ok(error(StatusCode::NOT_FOUND, "recovery_record_not_found"));
        }
        let owner = saved.as_ref().map(|(owner, _)| owner.as_str()).or(subject).map(str::to_owned);
        let Some(owner) = owner else { return Ok(error(StatusCode::NOT_FOUND, "recovery_record_not_found")) };
        let root: Option<Root> = match saved {
            Some((_, value)) => match serde_json::from_value(value) {
                Ok(r) => Some(r),
                Err(_) => return Ok(unavailable()),
            },
            None => None,
        };
        if let Operation::ManagerRequest { origin, command } = operation {
            let Some(root) = root else { return Ok(error(StatusCode::NOT_FOUND, "recovery_record_not_found")) };
            let clock = now();
            let Ok(mut log) = Membership::from_stored(&root.account, &hash, &root.membership) else { return Ok(unavailable()) };
            log.advance(&clock);
            return manager_requests::database(connection, &log, &origin, command, clock.wall_ms).await;
        }
        if let Operation::ManagerOffer { origin, command } = operation {
            let Some(root) = root else { return Ok(error(StatusCode::NOT_FOUND, "recovery_record_not_found")) };
            let clock = now();
            let Ok(mut log) = Membership::from_stored(&root.account, &hash, &root.membership) else { return Ok(unavailable()) };
            log.advance(&clock);
            return manager_offers::database(connection, &log, &origin, command, clock.wall_ms).await;
        }
        if let Operation::ManagerHandoff(command) = operation {
            let Some(root) = root else { return Ok(error(StatusCode::NOT_FOUND, "recovery_record_not_found")) };
            let clock = now();
            let Ok(mut log) = Membership::from_stored(&root.account, &hash, &root.membership) else { return Ok(unavailable()) };
            log.advance(&clock);
            return manager_handoffs::database(connection, &log, command).await;
        }
        if let Operation::ManagerState(command) = operation {
            let Some(root) = root else { return Ok(error(StatusCode::NOT_FOUND, "recovery_record_not_found")) };
            let clock = now();
            let Ok(mut log) = Membership::from_stored(&root.account, &hash, &root.membership) else { return Ok(unavailable()) };
            log.advance(&clock);
            return manager_states::database(connection, &log, command).await;
        }
        if let Operation::VerifierReport { origin, command } = &operation {
            if let Some(root) = root.as_ref() {
                if !verifier_reports::external::readable(connection, self.verifier_portal.get(), &owner, hash, root, command).await? {
                    return Ok(error(StatusCode::CONFLICT, "verifier_report_context_changed"));
                }
            }
            if self.delegated_enabled() && crate::account_identity::built_in_station(origin) {
                let Some(root) = root.as_ref() else {
                    return Ok(error(StatusCode::NOT_FOUND, "recovery_record_not_found"));
                };
                let Some(portal) = self.verifier_portal.get().filter(|p| &p.station_origin == origin) else {
                    return Ok(unavailable());
                };
                if !verifier_reports::portal_allows(connection, portal, &owner, &root.account, genesis).await? {
                    return Ok(error(StatusCode::SERVICE_UNAVAILABLE, "service_suspended"));
                }
            }
        }
        let new_service_nonce = match (&operation, root.as_ref(), self.verifier_portal.get()) {
            (Operation::VerifierReport { origin, command: verifier_reports::Command::Create { challenge, .. } }, Some(root), Some(portal))
                if self.delegated_enabled() && portal.station_origin == *origin => {
                verifier_reports::external::new_service_challenge(root, challenge)
            }
            _ => None,
        };
        let admitting_proof = matches!(&operation, Operation::HostRoute { .. });
        let proved_room = match (&operation, self.room_ownership.as_ref()) {
            (Operation::HostRoute { room, .. }, Some(scope)) => Some((scope, room.clone())),
            _ => None,
        };
        let members = root.as_ref().map(|r| r.membership.clone());
        let (mut root, reply) = match apply(root, hash, operation, now()) {
            Ok(r) => r,
            Err(reply) => return Ok(reply),
        };
        if members.is_none() {
            if let Some(code) = Self::first_entry_refusal(connection, genesis, &owner, &root.account).await? {
                return Ok(error(StatusCode::CONFLICT, code));
            }
        }
        if let Some(before) = members.filter(|before| *before != root.membership) {
            manager_accounts::release(connection, genesis, &root.account, &before, &root.membership).await?;
            let list = |stored: &Value| {
                let mut log = Membership::from_stored(&root.account, &hash, stored)
                    .map_err(|e| sqlx::Error::Protocol(e.to_string()))?;
                log.advance(&now());
                Ok::<_, sqlx::Error>(log)
            };
            let log = list(&root.membership)?;
            let before = list(&before)?;
            manager_handoffs::sync(connection, &before, &log).await?;
            manager_states::sync(connection, &before, &log).await?;
            crate::scopes::erase(connection, &crate::scopes::Directory::of(&before), &crate::scopes::Directory::of(&log)).await?;
            // Only the delegated store writes slots, and its reads filter by `keeps` too.
            if self.delegated_enabled() {
                custody::sync(connection, genesis, &log).await?;
            }
        }
        if let (Some((nonce, id)), Some(portal)) = (new_service_nonce, self.verifier_portal.get()) {
            verifier_reports::external::bind(connection, portal, &owner, hash, &mut root, &nonce, &id).await?;
        }
        if let Some(room) = admitted_room {
            let service = Self::route_service(connection, policy.as_ref(), &owner, &root.account, genesis, &room).await?;
            if !service.allows_relay() {
                // apply verified the exact route proof before the owner lookup.
                if let Some(text) = service.suspension_text().filter(|_| admitting_proof) {
                    let refusal = RelayReply::suspended(text).map_err(|_| sqlx::Error::Protocol("invalid suspension text".into()))?;
                    return Ok((StatusCode::FORBIDDEN, Json(refusal.to_json())));
                }
                return Ok(unavailable());
            }
        }
        if let Some(((origin, issuer), room)) = proved_room {
            let binding = reply.1.0["binding"]["host"].as_str().and_then(|host| root.routes.get(host))
                .ok_or_else(|| sqlx::Error::Protocol("missing verified host binding".into()))?;
            delegated_recovery::route_ownership::index_proof(connection, origin, issuer, binding).await?;
            delegated_recovery::route_ownership::observe(connection, origin, issuer, genesis, &[&room]).await?;
        }
        Self::save_root(connection, genesis, &owner, root).await?;
        Ok(reply)
    }

    async fn locked_root(
        connection: &mut sqlx::PgConnection,
        genesis: &str,
    ) -> Result<Option<(String, Value)>, sqlx::Error> {
        // Lock absent roots too. A hash collision only serializes unrelated roots.
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(genesis)
            .execute(&mut *connection)
            .await?;
        let saved: Option<(String, Value)> = sqlx::query_as(
            "SELECT account_subject, state FROM remote_recovery_roots WHERE genesis_hash = $1 FOR UPDATE")
            .bind(genesis).fetch_optional(&mut *connection).await?;
        Ok(saved)
    }

    /// Why the first entry of `genesis`, which isn't stored, can't be. Its login and data account
    /// stay locked to the commit, so two first entries of either can't both pass.
    async fn first_entry_refusal(
        connection: &mut sqlx::PgConnection,
        genesis: &str,
        login: &str,
        account: &str,
    ) -> Result<Option<&'static str>, sqlx::Error> {
        sqlx::query(
            "SELECT pg_advisory_xact_lock(hashtextextended(name, 68))
             FROM unnest($1::text[]) AS n(name) ORDER BY name COLLATE \"C\"",
        )
        .bind([login, account])
        .execute(&mut *connection)
        .await?;
        let (ended, another): (bool, bool) = sqlx::query_as(
            "SELECT EXISTS (SELECT 1 FROM ended_device_lists WHERE genesis_hash = $1),
                    EXISTS (SELECT 1 FROM remote_recovery_roots WHERE account_subject = $2 OR state->>'account' = $3)",
        )
        .bind(genesis)
        .bind(login)
        .bind(account)
        .fetch_one(&mut *connection)
        .await?;
        Ok(ended.then_some(LIST_ENDED).or(another.then_some(ANOTHER_LIST)))
    }

    async fn save_root(
        connection: &mut sqlx::PgConnection,
        genesis: &str,
        owner: &str,
        root: Root,
    ) -> Result<(), sqlx::Error> {
        let value = serde_json::to_value(root).map_err(|e| sqlx::Error::Protocol(e.to_string()))?;
        sqlx::query("INSERT INTO remote_recovery_roots (genesis_hash, account_subject, state) VALUES ($1,$2,$3) \
            ON CONFLICT (genesis_hash) DO UPDATE SET state = EXCLUDED.state, updated_at = now()")
            .bind(genesis).bind(owner).bind(value).execute(&mut *connection).await?;
        Ok(())
    }
}

pub(super) enum Operation {
    IntegrationSnapshot,
    HostRoute { text: String, nonce: [u8; 32], room: String, atem_id: String, connection: crate::cluster::ConnRef, delegated_origin: Option<String> },
    Append {
        entry: Entry,
        expected: Head,
    },
    Entries {
        after: u64,
    },
    Put {
        version: u64,
        bytes: String,
        intent: Entry,
    },
    Get {
        version: u64,
    },
    ProbeRoute {
        host: String,
    },
    Collect,
    DeviceEnrollment(device_enrollment::Command),
    ManagerRequest { origin: String, command: manager_requests::Command },
    ManagerHandoff(manager_handoffs::Command),
    ManagerState(manager_states::Command),
    ManagerOffer { origin: String, command: manager_offers::Command },
    VerifierReport { origin: String, command: verifier_reports::Command },
    Push(super::push_ingress::Ingress),
    Delegated { origin: String, binding: Option<HostBinding>, command: delegated::Command },
}

fn head_directory(account: &str, genesis: &Hash32, membership: &Value) -> Result<crate::scopes::Directory, sqlx::Error> {
    let mut log = Membership::from_stored(account, genesis, membership)
        .map_err(|e| sqlx::Error::Protocol(format!("stored device list doesn't load: {e:?}")))?;
    log.advance(&now());
    Ok(crate::scopes::Directory::of(&log))
}

pub(crate) fn now() -> HostNow {
    static CLOCK: OnceLock<(Instant, String)> = OnceLock::new();
    let (start, boot_id) = CLOCK.get_or_init(|| (Instant::now(), uuid::Uuid::new_v4().to_string()));
    let wall_ms = chrono::Utc::now().timestamp_millis().max(0) as u64;
    // This clock is only a relay convenience check, never a host's recovery wait.
    // Hosts and native clients independently evaluate pending entries on their own clocks.
    HostNow {
        wall_ms,
        mono_ms: start.elapsed().as_millis().min(u64::MAX as u128) as u64,
        boot_id: boot_id.clone(),
    }
}

fn apply(
    saved: Option<Root>,
    hash: Hash32,
    operation: Operation,
    clock: HostNow,
) -> Result<(Root, Reply), Reply> {
    let mut root = match saved {
        Some(r) => r,
        None => {
            let Operation::Append { entry, expected } = &operation else {
                return Err(error(StatusCode::NOT_FOUND, "recovery_record_not_found"));
            };
            if expected.seq != 0 || expected.hash != Hash32([0; 32]) || entry.seq != 1 {
                return Err(invalid());
            }
            let log = Membership::from_genesis(&entry.account_id, &hash, entry.clone())
                .map_err(|_| invalid())?;
            Root {
                account: entry.account_id.clone(),
                membership: log.to_stored(),
                blobs: BTreeMap::new(),
                push: Default::default(),
                routes: Default::default(),
                enrollments: Default::default(),
                manager_requests: Default::default(),
                manager_presence: Default::default(),
                manager_handoffs: Default::default(),
                manager_offers: Default::default(),
                manager_states: Default::default(),
                verifier_reports: Default::default(),
                delegated: Default::default(),
                custody: Default::default(),
            }
        }
    };
    let mut log = Membership::from_stored(&root.account, &hash, &root.membership)
        .map_err(|_| unavailable())?;
    log.advance(&clock);
    let reply = match operation {
        Operation::Delegated { origin, binding, command } => {
            match delegated::apply(&mut root, &log, &origin, binding.as_ref(), command, clock.wall_ms) {
                Ok(value) => (StatusCode::OK, Json(value)),
                Err(fault) => return Err(if let Some(refusal) = fault.refusal() {
                    (StatusCode::FORBIDDEN, Json(refusal))
                } else { match fault {
                    delegated::Fault::Unavailable => unavailable(),
                    _ => error(StatusCode::BAD_REQUEST, "invalid_control_record"),
                }}),
            }
        }
        Operation::DeviceEnrollment(command) => device_enrollment::apply(&mut root.enrollments, command, clock.wall_ms)?,
        Operation::ManagerRequest { origin, command } => {
            let offered = manager_offers::open_targets(&root.manager_offers, &log, &origin, clock.wall_ms);
            manager_requests::apply(&mut root.manager_requests, &mut root.manager_presence, &offered, &log, &origin,
                command, clock.wall_ms)?
        }
        Operation::ManagerOffer { origin, command } => {
            let requested = manager_requests::open_targets(&root.manager_requests, &log, &origin, clock.wall_ms);
            manager_offers::apply(&mut root.manager_offers, &requested, &log, &origin, command, clock.wall_ms)?
        }
        Operation::ManagerHandoff(command) => manager_handoffs::apply(&mut root.manager_handoffs, &log, command)?,
        Operation::ManagerState(command) => manager_states::apply(&mut root.manager_states, &log, command)?,
        Operation::VerifierReport { origin, command } =>
            verifier_reports::apply(&mut root.verifier_reports, &log, &origin, command, clock.wall_ms)?,
        Operation::HostRoute { text, nonce, room, atem_id, connection, delegated_origin } => {
            let route = verify_host_route_message(&log, text.as_bytes(), &nonce, &room, &atem_id).map_err(|refusal| {
                let refused = RelayReply::refused(&refusal).to_json();
                // Only a Station that answers `membership_fetch` at all answers a removed host's.
                let removal = (refusal == HostRouteRefusal::UnknownHost && delegated_origin.is_some())
                    .then(|| removed_host::Removal::of(&log, &text, &nonce, &room, &atem_id)).flatten();
                match removal {
                    Some(removal) => (StatusCode::GONE, Json(json!({"refusal":refused,"entries":removal.to_json()}))),
                    None => (StatusCode::BAD_REQUEST, Json(refused)),
                }
            })?;
            let delegated_feed = delegated_origin.as_deref()
                .map(|origin| delegated::proved_feed(&mut root, origin, &log))
                .transpose().map_err(|_| unavailable())?;
            let binding = HostBinding { genesis: hash.to_hex(), host: route.host_id.clone(),
                host_trust_gen: log.host(&route.host_id).ok_or_else(unavailable)?.host_trust_gen,
                connection, room, atem_id, nonce, proof: text, delegated_feed };
            let replaced = root.routes.insert(route.host_id.clone(), binding.clone());
            (StatusCode::OK, Json(json!({"binding":binding,"replaced":replaced,"verdict":RelayReply::ok(&route).to_json()})))
        }
        Operation::IntegrationSnapshot => (StatusCode::OK, Json(json!({"account":root.account,"membership":log.to_stored()}))),
        Operation::Collect => {
            root.push.collect(clock.wall_ms);
            device_enrollment::collect(&mut root.enrollments, clock.wall_ms);
            manager_requests::collect(&mut root.manager_requests, &mut root.manager_presence, clock.wall_ms);
            manager_offers::collect(&mut root.manager_offers, clock.wall_ms);
            verifier_reports::collect(&mut root.verifier_reports, clock.wall_ms);
            (StatusCode::OK, Json(json!({})))
        }
        Operation::Push(ingress) => {
            if root.routes.get(&ingress.context.host).is_some_and(|binding|
                binding.connection.conn != ingress.context.connection || !binding.valid(&log)) {
                return Err(error(StatusCode::BAD_REQUEST, "invalid_push_record"));
            }
            let disposition = root.push.receive(&ingress, &log, clock.wall_ms)
                .map_err(|_| error(StatusCode::BAD_REQUEST, "invalid_push_record"))?;
            (StatusCode::OK, Json(disposition))
        }
        Operation::ProbeRoute { host } => {
            let (room, binding, host_trust_gen) = route_of(&root.routes, &log, &host)?;
            (StatusCode::OK, Json(json!({"room":room,"binding":binding,"host_trust_gen":host_trust_gen})))
        }
        Operation::Append { entry, expected } => {
            if let Some(existing) = log.entry(entry.seq).filter(|e| e.hash() == entry.hash()) {
                (
                    StatusCode::OK,
                    Json(json!({"entry":existing.object().to_json()})),
                )
            } else if expected != log.head() {
                let same = expected.seq == 0
                    || log
                        .entry(expected.seq)
                        .is_some_and(|e| e.hash() == expected.hash);
                page(
                    &log,
                    if same {
                        expected.seq.min(log.head().seq)
                    } else {
                        0
                    },
                    StatusCode::CONFLICT,
                )?
            } else {
                if log.check_next(&entry) != Check::Valid {
                    return Err(invalid());
                }
                let evaluation = log.evaluate_objects(&[entry.object().clone()], &clock);
                if evaluation.appended != 1 || evaluation.stop.is_some() {
                    return Err(invalid());
                }
                log = evaluation.next;
                (
                    StatusCode::OK,
                    Json(json!({"entry":entry.object().to_json()})),
                )
            }
        }
        Operation::Entries { after } => page(&log, after, StatusCode::OK)?,
        Operation::Put {
            version,
            bytes,
            intent,
        } => {
            let blob = KBackupEnvelope::parse(bytes.as_bytes()).map_err(|_| invalid())?;
            let Action::KBackup(record) = &intent.action else {
                return Err(invalid());
            };
            let predecessor = intent.seq.checked_sub(1).ok_or_else(invalid)?;
            let prefix = &log.entries()[..usize::try_from(predecessor)
                .ok()
                .filter(|n| *n <= log.entries().len())
                .ok_or_else(invalid)?];
            let historical = Membership::verify_chain(&root.account, &hash, prefix, &clock)
                .map_err(|_| invalid())?;
            let manager = log
                .member(&intent.signer)
                .filter(|m| m.status == MemberStatus::Active && m.member.is_manager())
                .ok_or_else(invalid)?;
            // Even an intent based on an older head must still have a current manager's signature.
            intent
                .object()
                .verify(&manager.member.auth_key)
                .map_err(|_| invalid())?;
            if historical.membership.check_next(&intent) != Check::Valid
                || blob.jcs() != bytes
                || blob.account_id != root.account
                || blob.genesis_hash != hash
                || blob.blob_version != version
                || record.blob_version != version
                || record.kids != blob.kids
                || record.recovery_key != blob.recovery_key
                || record.backup_hash != blob.backup_hash()
            {
                return Err(invalid());
            }
            if let Some(existing) = root.blobs.get(&version) {
                if existing.bytes == bytes {
                    (StatusCode::OK, Json(json!({"stored":true})))
                } else {
                    (
                        StatusCode::CONFLICT,
                        Json(json!({"max_occupied":root.blobs.keys().next_back()})),
                    )
                }
            } else {
                root.blobs.insert(
                    version,
                    Blob {
                        bytes,
                        uploaded_at: clock.wall_ms,
                    },
                );
                (StatusCode::OK, Json(json!({"stored":true})))
            }
        }
        Operation::Get { version } => {
            let record = log
                .entries()
                .iter()
                .find_map(|e| match &e.action {
                    Action::KBackup(b) if b.blob_version == version => Some(b),
                    _ => None,
                })
                .ok_or_else(|| error(StatusCode::NOT_FOUND, "recovery_record_not_found"))?;
            let blob = root
                .blobs
                .get(&version)
                .ok_or_else(|| error(StatusCode::NOT_FOUND, "recovery_record_not_found"))?;
            let envelope =
                KBackupEnvelope::parse(blob.bytes.as_bytes()).map_err(|_| unavailable())?;
            if envelope.account_id != root.account
                || envelope.genesis_hash != hash
                || envelope.blob_version != version
                || envelope.kids != record.kids
                || envelope.recovery_key != record.recovery_key
                || envelope.backup_hash() != record.backup_hash
            {
                return Err(unavailable());
            }
            (
                StatusCode::OK,
                Json(serde_json::from_str(&blob.bytes).map_err(|_| unavailable())?),
            )
        }
    };
    finish_root(&mut root, &log, clock.wall_ms)?;
    Ok((root, reply))
}

/// A current host's route as `host_target` takes it: the room of the manager
/// that added its current key, its still-valid proved binding, its trust generation.
fn route_of<'a>(
    routes: &'a BTreeMap<String, HostBinding>,
    log: &Membership,
    host: &str,
) -> Result<(String, Option<&'a HostBinding>, u64), Reply> {
    let current = log
        .host(host)
        .ok_or_else(|| error(StatusCode::NOT_FOUND, "recovery_record_not_found"))?;
    let signer = log
        .entries()
        .iter()
        .rev()
        .find_map(|e| match &e.action {
            Action::AddHost { host: record }
                if record.host_id == host
                    && record.host_trust_gen == current.host_trust_gen =>
            {
                Some(e.signer.clone())
            }
            _ => None,
        })
        .ok_or_else(unavailable)?;
    let binding = routes.get(host).filter(|binding| binding.valid(log));
    Ok((signer, binding, current.host_trust_gen))
}

fn finish_root(root: &mut Root, log: &Membership, wall_ms: u64) -> Result<(), Reply> {
    root.routes.retain(|_, binding| binding.valid(log));
    manager_handoffs::prune(&mut root.manager_handoffs, log);
    manager_states::prune_all(&mut root.manager_states, log);
    retain(root, log, wall_ms);
    root.membership = log.to_stored();
    if serde_json::to_vec(&root).map_err(|_| unavailable())?.len() > MAX_STATE {
        return Err(unavailable());
    }
    Ok(())
}

fn retain(root: &mut Root, log: &Membership, now: u64) {
    let mut per_key: HashMap<String, Vec<u64>> = HashMap::new();
    for entry in log.entries().iter().rev() {
        if let Action::KBackup(record) = &entry.action {
            let kept = per_key
                .entry(record.recovery_key.to_json().to_string())
                .or_default();
            if kept.len() < 2 {
                kept.push(record.blob_version);
            }
        }
    }
    let named: Vec<u64> = log
        .entries()
        .iter()
        .filter_map(|e| {
            if let Action::KBackup(b) = &e.action {
                Some(b.blob_version)
            } else {
                None
            }
        })
        .collect();
    root.blobs.retain(|version, blob| {
        per_key.values().any(|keep| keep.contains(version))
            || (!named.contains(version) && now.saturating_sub(blob.uploaded_at) < 3_600_000)
    });
}

fn page(log: &Membership, after: u64, status: StatusCode) -> Result<Reply, Reply> {
    if after > log.head().seq {
        return Err(invalid());
    }
    let mut entries = Vec::new();
    let available = &log.entries()[after as usize..];
    for entry in available.iter().take(64) {
        entries.push(entry.object().to_json());
        let value = json!({"head":log.head().to_json(),"entries":entries,"more":true});
        if serde_json::to_vec(&value).map_err(|_| unavailable())?.len() > MAX_PAGE {
            entries.pop();
            break;
        }
    }
    if entries.is_empty() && !available.is_empty() {
        return Err(unavailable());
    }
    Ok((
        status,
        Json(
            json!({"head":log.head().to_json(),"more":entries.len()<available.len(),"entries":entries}),
        ),
    ))
}

pub(super) async fn subject(state: &AppState, headers: &HeaderMap) -> Result<String, Reply> {
    let token = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .filter(|v| !v.is_empty())
        .ok_or_else(|| error(StatusCode::UNAUTHORIZED, "account_login_required"))?;
    state
        .accounts
        .verify_access_token(token)
        .await
        .map(|a| a.subject)
        .map_err(|e| match e {
            VerifyError::Rejected => error(StatusCode::UNAUTHORIZED, "account_login_required"),
            VerifyError::InsufficientScope => error(StatusCode::FORBIDDEN, "insufficient_scope"),
            _ => unavailable(),
        })
}

pub(crate) async fn host_target(
    state: &AppState,
    genesis: &str,
    subject: &str,
    host: &str,
) -> Result<(String, crate::cluster::ConnRef, Option<HostBinding>, u64), Reply> {
    state.relay.configure_recovery(state.recovery.clone());
    let reply = state
        .recovery
        .perform(
            genesis,
            subject,
            Operation::ProbeRoute { host: host.into() },
        )
        .await;
    if reply.0 != StatusCode::OK {
        return Err(reply);
    }
    let mut room = reply.1 .0["room"]
        .as_str()
        .ok_or_else(unavailable)?
        .to_owned();
    let binding: Option<HostBinding> = serde_json::from_value(reply.1 .0["binding"].clone()).ok();
    if let Some(binding) = &binding { room = binding.room.clone(); }
    let target = if let Some(binding) = &binding {
        Some(binding.connection.clone())
    } else {
        match state.relay.room(&room).await {
            Ok(Some(room)) if room.owner.is_some() => room.atems.get(host).cloned(),
            _ => None,
        }
    };
    Ok((
        room,
        target.ok_or_else(|| error(StatusCode::SERVICE_UNAVAILABLE, "host_unreachable"))?,
        binding,
        reply.1.0["host_trust_gen"].as_u64().ok_or_else(unavailable)?,
    ))
}

async fn read(body: Body) -> Result<StrictValue, Reply> {
    let bytes = to_bytes(body, MAX_PAGE)
        .await
        .map_err(|_| error(StatusCode::PAYLOAD_TOO_LARGE, "recovery_record_too_large"))?;
    StrictValue::parse(&bytes, MAX_PAGE).map_err(|_| invalid())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PageQuery {
    #[serde(default)]
    after: u64,
}

pub async fn entries(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
    Query(query): Query<PageQuery>,
) -> Reply {
    let subject = match subject(&state, &headers).await {
        Ok(s) => s,
        Err(e) => return e,
    };
    if query.after > MAX_INTEGER {
        return invalid();
    }
    state
        .recovery
        .perform(
            &genesis,
            &subject,
            Operation::Entries { after: query.after },
        )
        .await
}

pub async fn append(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    let subject = match subject(&state, &headers).await {
        Ok(s) => s,
        Err(e) => return e,
    };
    let value = match read(body).await {
        Ok(v) => v,
        Err(e) => return e,
    };
    let parsed = (|| {
        if value.value().as_object()?.len() != 2 {
            return None;
        }
        let entry = Entry::from_strict(&value.get("entry")?).ok()?;
        let expected_value = value.get("expected")?;
        // Shared Head intentionally describes existing entries (seq >= 1).
        // Genesis CAS alone uses the empty-chain sentinel.
        let expected = if expected_value.value() == &json!({"seq":0,"hash":"0".repeat(64)})
            && entry.seq == 1
        {
            Head {
                seq: 0,
                hash: Hash32([0; 32]),
            }
        } else {
            Head::from_json(expected_value.value())?
        };
        if expected.seq > MAX_INTEGER {
            return None;
        }
        Some(Operation::Append { entry, expected })
    })();
    match parsed {
        Some(op) => {
            if let Operation::Append { entry, .. } = &op {
                if entry.seq == 1 {
                    // Bind storage ownership to the already registered creator.
                    // This metadata grants no membership or host authorization.
                    let owner = state.accounts.subject_for_astation(&entry.signer).await;
                    let account = state.accounts.resolve_data_account(&entry.signer).await;
                    if !matches!(owner, Ok(Some(ref owner)) if owner == &subject)
                        || !matches!(account, Ok(ref account) if account == &entry.account_id)
                    {
                        return error(StatusCode::FORBIDDEN, "recovery_creator_not_registered");
                    }
                }
            }
            state.recovery.perform(&genesis, &subject, op).await
        }
        None => invalid(),
    }
}

pub async fn upload(
    State(state): State<AppState>,
    Path((genesis, version)): Path<(String, u64)>,
    headers: HeaderMap,
    body: Body,
) -> Reply {
    let subject = match subject(&state, &headers).await {
        Ok(s) => s,
        Err(e) => return e,
    };
    let parsed = (|| {
        if version == 0 || version > MAX_INTEGER {
            return None;
        }
        let text = headers.get("x-astation-backup-entry")?.to_str().ok()?;
        if text.len() > 16_384 {
            return None;
        }
        let bytes = URL_SAFE_NO_PAD.decode(text).ok()?;
        if URL_SAFE_NO_PAD.encode(&bytes) != text {
            return None;
        }
        Entry::parse_bytes(&bytes).ok()
    })();
    let Some(intent) = parsed else {
        return invalid();
    };
    let raw = match to_bytes(body, MAX_PAGE).await {
        Ok(v) => v,
        Err(_) => return error(StatusCode::PAYLOAD_TOO_LARGE, "recovery_record_too_large"),
    };
    let bytes = match StrictValue::parse(&raw, MAX_PAGE)
        .ok()
        .and_then(|v| jcs(v.value()).ok())
    {
        Some(v) if v.as_bytes() == raw.as_ref() => v,
        _ => return invalid(),
    };
    state
        .recovery
        .perform(
            &genesis,
            &subject,
            Operation::Put {
                version,
                bytes,
                intent,
            },
        )
        .await
}

pub async fn backup(
    State(state): State<AppState>,
    Path((genesis, version)): Path<(String, u64)>,
    headers: HeaderMap,
) -> Reply {
    let subject = match subject(&state, &headers).await {
        Ok(s) => s,
        Err(e) => return e,
    };
    if version == 0 || version > MAX_INTEGER {
        return invalid();
    }
    state
        .recovery
        .perform(&genesis, &subject, Operation::Get { version })
        .await
}

/// The list's Agora.Build binding at this Station, read by its owner.
pub async fn binding(
    State(state): State<AppState>,
    Path(genesis): Path<String>,
    headers: HeaderMap,
) -> Reply {
    let subject = match subject(&state, &headers).await {
        Ok(s) => s,
        Err(e) => return e,
    };
    if !delegated_recovery::canonical_genesis(&genesis) {
        return invalid();
    }
    match state.recovery.list_binding(&genesis, &subject).await {
        Ok(Some(binding)) => (StatusCode::OK, Json(binding.to_json())),
        Ok(None) => error(StatusCode::NOT_FOUND, "recovery_record_not_found"),
        Err(e) => {
            tracing::warn!(error = %e, "list binding read failed");
            error(StatusCode::SERVICE_UNAVAILABLE, "list_binding_unavailable")
        }
    }
}

#[cfg(test)]
#[path = "channel_crypto_tests.rs"]
mod channel_crypto_tests;

#[cfg(test)]
#[path = "revoked_device_tests.rs"]
mod revoked_device_tests;

#[cfg(test)]
#[path = "fresh_start_tests.rs"]
mod fresh_start_tests;

#[cfg(test)]
#[path = "one_list_tests.rs"]
mod one_list_tests;

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    fn fixture() -> Value {
        serde_json::from_str(include_str!("fixtures/recovery-public-vectors.json")).unwrap()
    }
    fn entry(label: &str) -> Entry {
        Entry::parse_bytes(&serde_json::to_vec(&fixture()["entries"][label]).unwrap()).unwrap()
    }
    fn hash() -> Hash32 {
        Hash32::from_hex(fixture()["genesis"].as_str().unwrap()).unwrap()
    }
    fn append(label: &str) -> Operation {
        let entry = entry(label);
        let expected = Head {
            seq: entry.seq - 1,
            hash: entry.prev_hash,
        };
        Operation::Append { entry, expected }
    }
    fn initial() -> Root {
        let mut root = None;
        for label in ["E1", "E2", "E3", "E4", "E5", "E6"] {
            let (next, reply) = apply(root, hash(), append(label), now()).unwrap();
            assert_eq!(reply.0, StatusCode::OK);
            root = Some(next);
        }
        root.unwrap()
    }
    fn put() -> Operation {
        Operation::Put {
            version: 3,
            bytes: jcs(&fixture()["backup"]).unwrap(),
            intent: entry("KB7"),
        }
    }

    pub(crate) struct TestAccountVerifier;
    #[async_trait::async_trait]
    impl crate::account_store::AccountIdentityVerifier for TestAccountVerifier {
        async fn verify(
            &self,
            token: &str,
        ) -> Result<crate::account_identity::VerifiedIdentity, VerifyError> {
            Ok(crate::account_identity::VerifiedIdentity {
                issuer: crate::account_identity::LEGACY_ISSUER.into(),
                subject: token.to_owned(),
                authenticated_at: None,
            })
        }
    }

    #[tokio::test]
    async fn independent_clients_share_one_outbound_host_without_any_mac_and_keep_routes_isolated() {
        use crate::relay::tests::{connect_atem, next_client_json, send_json, spawn_relay};
        use futures_util::{SinkExt, StreamExt};
        use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message};
        let mut state = crate::tests::test_state();
        state.accounts = Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
            state.knowledge.clone(), state.vault.clone(), Arc::new(TestAccountVerifier)));
        state.recovery = RecoveryStore::memory();
        let f = super::super::push_ingress::tests::Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
        f.publish(&state.recovery).await;
        let genesis = f.log.genesis_hash().to_hex();
        let (base, server) = spawn_relay(state).await;
        let mut host = connect_atem(&base, "phone", "host-a").await;
        crate::remote_api::host_route_tests::prove(&mut host, &f.keys, &f.host_key, &f.log, "host-a").await;
        let url = base.replace("/ws", &format!("/api/remote/v1/channels?genesis={genesis}&host=host-a"));
        let mut unauthorized = url.clone().into_client_request().unwrap();
        unauthorized.headers_mut().insert("authorization", "Bearer mallory".parse().unwrap());
        let Err(tokio_tungstenite::tungstenite::Error::Http(response)) = tokio_tungstenite::connect_async(unauthorized).await else { panic!("foreign account routed"); };
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        let mut request = url.into_client_request().unwrap();
        request.headers_mut().insert("authorization", "Bearer alice".parse().unwrap());
        let mut a = tokio_tungstenite::connect_async(request.clone()).await.unwrap().0;
        let mut b = tokio_tungstenite::connect_async(request).await.unwrap().0;
        send_json(&mut a, json!({"type":"channel","event":"open","channel":"native_1","transport":"relay"})).await;
        let one = next_client_json(&mut host).await;
        send_json(&mut b, json!({"type":"channel","event":"open","channel":"native_1","transport":"relay"})).await;
        let two = next_client_json(&mut host).await;
        let h1 = one["channel"].as_str().unwrap(); let h2 = two["channel"].as_str().unwrap();
        assert_ne!(h1, h2); assert_eq!(one["transport"], "relay");
        // Noncanonical number/escape spellings survive every routing hop intact.
        let raw = format!(r#"{{"type":"channel","event":"frame","channel":"{h2}","frame":{{"ch":"atem-ch1","op":"record","n":1e3,"ct":"\u0061"}}}}"#);
        host.send(Message::Text(raw)).await.unwrap();
        let text = tokio::time::timeout(std::time::Duration::from_secs(2), async {
            loop { if let Some(Ok(Message::Text(t))) = b.next().await { break t; } }
        }).await.unwrap();
        assert!(text.contains(r#""n":1e3,"ct":"\u0061""#));
        assert!(text.contains(r#""channel":"native_1""#));
        a.close(None).await.unwrap();
        let close = next_client_json(&mut host).await;
        assert_eq!(close["channel"], h1); assert_eq!(close["event"], "close");
        send_json(&mut b, json!({"type":"channel","event":"frame","channel":"native_1","frame":{"ch":"atem-ch1","op":"finish","ct":"opaque"}})).await;
        let frame = next_client_json(&mut host).await;
        assert_eq!(frame["channel"], h2); assert_eq!(frame["frame"]["ct"], "opaque");
        // The independent endpoint has no plaintext session path or protocol downgrade.
        send_json(&mut b, json!({"type":"session","data":{"op":"hello","revision":8}})).await;
        let close = next_client_json(&mut host).await;
        assert_eq!(close["channel"], h2); assert_eq!(close["event"], "close");
        server.abort();
    }

    #[tokio::test]
    async fn registered_creator_can_publish_and_retry_genesis_over_http() {
        use crate::account_store::{AccountStore, InMemoryAccountStore};
        use crate::relay::tests::spawn_relay;
        use ring::signature::KeyPair;
        let key = ring::signature::Ed25519KeyPair::from_seed_unchecked(&[0x27; 32]).unwrap();
        let mut genesis = fixture()["entries"]["E1"].clone();
        genesis["body"]["account_id"] = json!("dev-mac");
        genesis["body"]["member"]["auth_key"] =
            json!({"alg":"ed25519","pub":URL_SAFE_NO_PAD.encode(key.public_key().as_ref())});
        let unsigned = Entry::parse_bytes(&serde_json::to_vec(&genesis).unwrap()).unwrap();
        genesis["sig"] = json!(URL_SAFE_NO_PAD.encode(
            key.sign(unsigned.object().signing_input().as_bytes())
                .as_ref()
        ));
        let signed = Entry::parse_bytes(&serde_json::to_vec(&genesis).unwrap()).unwrap();
        let hash = signed.hash().to_hex();
        let mut state = crate::tests::test_state();
        let accounts = Arc::new(InMemoryAccountStore::with_verifier(
            state.knowledge.clone(),
            state.vault.clone(),
            Arc::new(TestAccountVerifier),
        ));
        accounts
            .register("dev-mac", "alice", "Mac", 1)
            .await
            .unwrap();
        state.accounts = accounts;
        state.recovery = RecoveryStore::memory();
        let (base, server) = spawn_relay(state).await;
        let url = base
            .replace("ws://", "http://")
            .replace("/ws", &format!("/api/remote/v1/logs/{hash}/entries"));
        let client = reqwest::Client::new();
        let body = json!({"entry":genesis,"expected":{"seq":0,"hash":"0".repeat(64)}});
        for _ in 0..2 {
            let response = client
                .post(&url)
                .bearer_auth("alice")
                .json(&body)
                .send()
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            assert_eq!(response.json::<Value>().await.unwrap()["entry"], genesis);
        }
        let page = client
            .get(&url)
            .bearer_auth("alice")
            .send()
            .await
            .unwrap()
            .json::<Value>()
            .await
            .unwrap();
        assert_eq!(page["head"]["seq"], 1);
        let response = client
            .post(&url)
            .bearer_auth("mallory")
            .json(&body)
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
        server.abort();
    }

    #[tokio::test]
    async fn public_genesis_cannot_be_claimed_by_another_logged_in_account() {
        use crate::account_store::{AccountStore, InMemoryAccountStore};
        use tower::ServiceExt;
        let mut state = crate::tests::test_state();
        let accounts = Arc::new(InMemoryAccountStore::with_verifier(
            state.knowledge.clone(),
            state.vault.clone(),
            Arc::new(TestAccountVerifier),
        ));
        accounts
            .register("dev-mac", "alice", "Mac", 1)
            .await
            .unwrap();
        state.accounts = accounts;
        state.recovery = RecoveryStore::memory();
        let response = crate::router(state).oneshot(axum::http::Request::builder().method("POST")
            .extension(axum::extract::ConnectInfo("127.0.0.1:43001".parse::<std::net::SocketAddr>().unwrap()))
            .uri(format!("/api/remote/v1/logs/{}/entries", fixture()["genesis"].as_str().unwrap()))
            .header("authorization", "Bearer mallory").header("content-type", "application/json")
            .body(Body::from(json!({"entry":fixture()["entries"]["E1"],"expected":{"seq":0,"hash":"0".repeat(64)}}).to_string())).unwrap()).await.unwrap();
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn recovery_probe_reaches_the_host_while_its_mac_is_offline_and_cannot_send_records() {
        use crate::relay::tests::{connect_atem, next_client_json, send_json, spawn_relay};
        let vectors: Value = serde_json::from_str(include_str!(
            "fixtures/recovery-channel-public-vectors.json"
        ))
        .unwrap();
        let mut state = crate::tests::test_state();
        state.accounts = Arc::new(crate::account_store::InMemoryAccountStore::with_verifier(
            state.knowledge.clone(),
            state.vault.clone(),
            Arc::new(TestAccountVerifier),
        ));
        state.recovery = RecoveryStore::memory();
        let f = super::super::push_ingress::tests::Fixture::new(chrono::Utc::now().timestamp_millis() as u64);
        f.publish(&state.recovery).await;
        let genesis = f.log.genesis_hash().to_hex();
        let mut vectors = vectors;
        vectors["init"]["genesis_hash"] = json!(genesis);
        let (base, server) = spawn_relay(state).await;
        let mut host = connect_atem(&base, "phone", "host-a").await;
        crate::remote_api::host_route_tests::prove(&mut host, &f.keys, &f.host_key, &f.log, "host-a").await;
        let url = base.replace("ws://", "http://").replace(
            "/ws",
            &format!("/api/remote/v1/logs/{genesis}/probes/host-a"),
        );
        let http = reqwest::Client::new();
        let bad = http
            .post(&url)
            .bearer_auth("alice")
            .json(&json!({"ch":"atem-ch1","op":"finish","ct":"no"}))
            .send()
            .await
            .unwrap();
        assert_eq!(bad.status(), StatusCode::BAD_REQUEST);
        let request = http
            .post(&url)
            .bearer_auth("alice")
            .json(&vectors["init"])
            .send();
        let answer = async {
            let open = next_client_json(&mut host).await;
            assert_eq!(open["event"], "open");
            let handle = open["channel"].clone();
            assert!(handle.as_str().unwrap().starts_with("rp_"));
            let frame = next_client_json(&mut host).await;
            assert_eq!(frame["channel"], handle);
            assert_eq!(frame["frame"], vectors["init"]);
            send_json(&mut host, json!({"type":"channel","event":"frame","channel":handle,"frame":vectors["accept"]})).await;
        };
        let (response, ()) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            tokio::join!(request, answer)
        })
        .await
        .unwrap();
        let response = response.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.json::<Value>().await.unwrap(), vectors["accept"]);
        assert_eq!(next_client_json(&mut host).await["event"], "close");
        server.abort();
    }

    #[test]
    fn signed_cas_retries_and_conflicts_preserve_the_committed_chain() {
        let root = initial();
        let before = root.membership.clone();
        let (root, retry) = apply(Some(root), hash(), append("E2"), now()).unwrap();
        assert_eq!(retry.0, StatusCode::OK);
        let (root, conflict) = apply(Some(root), hash(), append("C6_mac"), now()).unwrap();
        assert_eq!(conflict.0, StatusCode::CONFLICT);
        assert_eq!(conflict.1 .0["head"]["seq"], 6);
        assert_eq!(root.membership, before);
        assert!(apply(Some(root), hash(), append("X7_ipad"), now()).is_err());
    }

    #[test]
    fn backup_requires_exact_signed_intent_and_a_committed_reference() {
        let (root, reply) = apply(Some(initial()), hash(), put(), now()).unwrap();
        assert_eq!(reply.0, StatusCode::OK);
        assert!(apply(
            Some(root.clone()),
            hash(),
            Operation::Get { version: 3 },
            now()
        )
        .is_err());
        let (root, retry) = apply(Some(root), hash(), put(), now()).unwrap();
        assert_eq!(retry.0, StatusCode::OK);
        let (root, _) = apply(Some(root), hash(), append("KB7"), now()).unwrap();
        let (mut root, read) =
            apply(Some(root), hash(), Operation::Get { version: 3 }, now()).unwrap();
        assert_eq!(read.1 .0, fixture()["backup"]);
        root.blobs.get_mut(&3).unwrap().bytes =
            root.blobs[&3].bytes.replace("acct-test-1", "acct-corrupt");
        assert_eq!(
            apply(Some(root), hash(), Operation::Get { version: 3 }, now())
                .unwrap_err()
                .0,
            StatusCode::SERVICE_UNAVAILABLE
        );
    }

    #[test]
    fn altered_backup_or_intent_is_refused_without_changing_storage() {
        let mut blob = fixture()["backup"].clone();
        blob["kids"] = json!(["00000000"]);
        let op = Operation::Put {
            version: 3,
            bytes: jcs(&blob).unwrap(),
            intent: entry("KB7"),
        };
        assert!(apply(Some(initial()), hash(), op, now()).is_err());
        let mut intent = fixture()["entries"]["KB7"].clone();
        intent["body"]["signer"] = json!("dev-ipad");
        let op = Operation::Put {
            version: 3,
            bytes: jcs(&fixture()["backup"]).unwrap(),
            intent: Entry::parse_bytes(&serde_json::to_vec(&intent).unwrap()).unwrap(),
        };
        assert!(apply(Some(initial()), hash(), op, now()).is_err());
    }

    #[test]
    fn uncommitted_backup_collection_survives_store_roundtrip() {
        let clock = now();
        let (root, _) = apply(Some(initial()), hash(), put(), clock.clone()).unwrap();
        let root = serde_json::from_value(serde_json::to_value(root).unwrap()).unwrap();
        let later = HostNow {
            wall_ms: clock.wall_ms + 3_600_000,
            mono_ms: clock.mono_ms + 3_600_000,
            boot_id: clock.boot_id,
        };
        let (root, _) = apply(Some(root), hash(), Operation::Collect, later).unwrap();
        assert!(root.blobs.is_empty());
    }

    #[tokio::test]
    async fn account_isolation_and_concurrent_cas() {
        let store = RecoveryStore::memory();
        let genesis = fixture()["genesis"].as_str().unwrap().to_owned();
        assert_eq!(
            store.perform(&genesis, "alice", append("E1")).await.0,
            StatusCode::OK
        );
        assert_eq!(
            store
                .perform(&genesis, "mallory", Operation::Entries { after: 0 })
                .await
                .0,
            StatusCode::NOT_FOUND
        );
        let (a, b) = tokio::join!(
            store.perform(&genesis, "alice", append("E2")),
            store.perform(&genesis, "alice", append("E2"))
        );
        assert_eq!((a.0, b.0), (StatusCode::OK, StatusCode::OK));
        assert_eq!(
            store
                .perform(&genesis, "alice", Operation::Entries { after: 0 })
                .await
                .1
                 .0["head"]["seq"],
            2
        );
    }

    #[tokio::test]
    #[ignore = "requires a local isolated Postgres test database"]
    async fn postgres_cas_backup_restart_and_failed_transaction() {
        let db =
            crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
        let store = RecoveryStore::postgres(db.pool.clone());
        let other_pool = db.reconnect(4).await;
        let replica = RecoveryStore::postgres(other_pool.clone());
        let genesis = fixture()["genesis"].as_str().unwrap().to_owned();
        assert_eq!(
            store.perform(&genesis, "alice", append("E1")).await.0,
            StatusCode::OK
        );
        let (a, b) = tokio::join!(
            store.perform(&genesis, "alice", append("E2")),
            replica.perform(&genesis, "alice", append("E2"))
        );
        assert_eq!((a.0, b.0), (StatusCode::OK, StatusCode::OK));
        for label in ["E3", "E4", "E5", "E6"] {
            assert_eq!(
                replica.perform(&genesis, "alice", append(label)).await.0,
                StatusCode::OK
            );
        }
        assert_eq!(
            replica.perform(&genesis, "alice", put()).await.0,
            StatusCode::OK
        );
        // Reject every write inside this isolated schema. No success may escape a rolled-back CAS.
        sqlx::query("ALTER TABLE remote_recovery_roots ADD CONSTRAINT inject_failure CHECK (false) NOT VALID").execute(&db.pool).await.unwrap();
        assert_eq!(
            store.perform(&genesis, "alice", append("KB7")).await.0,
            StatusCode::SERVICE_UNAVAILABLE
        );
        sqlx::query("ALTER TABLE remote_recovery_roots DROP CONSTRAINT inject_failure")
            .execute(&db.pool)
            .await
            .unwrap();
        assert_eq!(
            replica
                .perform(&genesis, "alice", Operation::Entries { after: 6 })
                .await
                .1
                 .0["head"]["seq"],
            6
        );
        assert_eq!(
            store.perform(&genesis, "alice", append("KB7")).await.0,
            StatusCode::OK
        );
        drop(store);
        drop(replica);
        other_pool.close().await;
        let restarted = RecoveryStore::postgres(db.reconnect(2).await);
        assert_eq!(
            restarted
                .perform(&genesis, "alice", Operation::Get { version: 3 })
                .await
                .1
                 .0,
            fixture()["backup"]
        );
        assert_eq!(
            restarted
                .perform(&genesis, "mallory", Operation::Get { version: 3 })
                .await
                .0,
            StatusCode::NOT_FOUND
        );
        restarted.pool.as_ref().unwrap().close().await;
        db.cleanup().await;
    }
}
