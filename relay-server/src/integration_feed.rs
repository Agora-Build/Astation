//! Authenticated Portal policy. Unsigned nudges never advance this checkpoint.
use serde::{Deserialize, Serialize};
use crate::integration_checkpoint::PendingRelease;
use std::collections::{BTreeMap, BTreeSet};

const MAX_SAFE_INTEGER: u64 = 9_007_199_254_740_991;
pub(crate) const PAGE_LIMIT: usize = 500;

/// Portal paginates before hiding its internal Station-removal event. Global
/// cursor distance bounds the number of rows it could have read.
pub(super) fn may_have_another_page(from: u64, to: u64) -> bool {
    to.saturating_sub(from) >= PAGE_LIMIT as u64
}
pub(crate) const MAX_POLICY_AGE_SECS: i64 = 120;

#[path = "integration_availability.rs"]
mod availability;
#[path = "integration_binding_releases.rs"]
mod binding_releases;
use availability::Availability;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct FeedBinding {
    pub issuer: String,
    pub portal_origin: String,
    pub station_origin: String,
    pub report_client_id: String,
}

impl FeedBinding {
    pub fn validate(&self) -> Result<(), ()> {
        for origin in [&self.issuer, &self.portal_origin, &self.station_origin] {
            if !crate::account_identity::station_origin(origin) {
                return Err(());
            }
        }
        if !crate::account_identity::integration_station_origin(&self.station_origin)
            || !client_id(&self.report_client_id, "s-")
        {
            return Err(());
        }
        Ok(())
    }
    pub(crate) fn from_reporting_env() -> Result<Option<Self>, ()> {
        let get = |key| std::env::var(key).map_err(|_| ());
        if std::env::var_os("STATION_REPORT_CLIENT_ID").is_none() {
            return Ok(None);
        }
        let public_origin = std::env::var("PUBLIC_BASE_URL").ok();
        let station_origin = crate::account_identity::configured_integration_origin(
            public_origin.as_deref(), &get("ACCOUNT_OIDC_AUDIENCE")?,
        )?;
        let binding = Self {
            issuer: get("ACCOUNT_OIDC_ISSUER")?,
            portal_origin: get("STATION_PORTAL_ORIGIN")?,
            station_origin,
            report_client_id: get("STATION_REPORT_CLIENT_ID")?,
        };
        binding.validate()?;
        Ok(Some(binding))
    }

    pub(crate) fn storage_key(&self) -> Result<String, ()> {
        self.validate()?;
        serde_json::to_string(self).map_err(|_| ())
    }

    pub(crate) async fn lock_control_read(&self, db: &mut sqlx::PgConnection) -> Result<(), sqlx::Error> {
        sqlx::query("SELECT pg_advisory_xact_lock_shared(hashtextextended($1,29))")
            .bind(self.report_control_binding()).execute(db).await?;
        Ok(())
    }

    pub(crate) fn report_control_binding(&self) -> String {
        serde_json::json!([self.issuer, self.portal_origin, self.station_origin]).to_string()
    }
}

pub(crate) fn client_id(value: &str, prefix: &str) -> bool {
    value.len() == 28
        && value.starts_with(prefix)
        && value.as_bytes()[2..]
            .iter()
            .all(|b| b"0123456789abcdefghjkmnpqrstvwxyz".contains(b))
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct IntegrationPolicy {
    pub owner_account: String,
    pub state: String,
    pub scopes: Vec<String>,
    pub r9_svc: Option<String>,
    pub expires_at: String,
    pub quota_per_second: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interrupt_running: Option<bool>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub held: Option<bool>,
    // Missing on older feeds. An explicit null identifies a pre-migration revoke.
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    pub revoked_at: Option<Option<String>>,
}

impl IntegrationPolicy {
    fn host_work_scope(scope: &str) -> bool {
        matches!(scope, "agent.launch" | "agent.message" | "agent.notify")
    }

    pub(crate) fn supported_by_build(&self) -> bool {
        cfg!(feature = "host-work-api") || !self.scopes.iter().any(|s| Self::host_work_scope(s))
    }

    pub(crate) fn grant_unexpired(&self, now: i64) -> bool {
        self.expires_at().is_ok_and(|expiry| now < expiry)
    }

    pub(crate) fn unheld_and_unexpired(&self, now: i64) -> bool {
        self.held != Some(true) && self.grant_unexpired(now)
    }

    pub(crate) fn confirms_control_release(&self, now: i64) -> bool {
        if !self.supported_by_build()
            || !matches!(self.state.as_str(), "provisioning" | "waiting_for_host" | "ready" | "expired") {
            return false;
        }
        match self.held {
            Some(held) => !held,
            None => self.state != "expired" && self.grant_unexpired(now),
        }
    }

    fn active_service_grant(&self, now: i64) -> bool {
        self.supported_by_build() && self.r9_svc.is_some() && self.unheld_and_unexpired(now)
            && matches!(self.state.as_str(), "provisioning" | "ready" | "waiting_for_host")
    }

    fn same_verifier(&self, prior: &Self) -> bool {
        self.r9_svc == prior.r9_svc && self.owner_account == prior.owner_account
    }

    fn preserves_observed_lifecycle(&self, prior: &Self) -> bool {
        if self.owner_account != prior.owner_account {
            return false;
        }
        let stopped = match prior.state.as_str() {
            "revoked" => self.state == "revoked",
            "revoking" => matches!(self.state.as_str(), "revoking" | "revoked"),
            _ => return true,
        };
        stopped && (prior.interrupt_running != Some(true) || self.interrupt_running == Some(true))
    }

    pub(crate) fn validate(&self) -> Result<(), ()> {
        let stopped = matches!(self.state.as_str(), "revoking" | "revoked");
        if (stopped && self.held.is_some()) || (self.state == "paused" && self.held == Some(false))
            || (!stopped && self.revoked_at.is_some())
            || self.recorded_revocation().is_some_and(|at| !crate::integration_checkpoint::timestamp(at))
        {
            return Err(());
        }
        if self.owner_account.len() != 28
            || !self.owner_account.starts_with("ab")
            || !self.owner_account.as_bytes()[2..]
                .iter()
                .all(|b| b"0123456789ABCDEFGHJKMNPQRSTVWXYZ".contains(b))
            || !matches!(
                self.state.as_str(),
                "awaiting_approval"
                    | "provisioning"
                    | "waiting_for_host"
                    | "ready"
                    | "paused"
                    | "expired"
                    | "revoking"
                    | "revoked"
            )
            || self.scopes.is_empty()
            || self.scopes.len() > 8
            || self.scopes.iter().any(|s| {
                !(matches!(
                    s.as_str(),
                    "agent.view"
                        | "agent.prompt"
                        | "agent.approve"
                        | "agent.interrupt"
                        | "agent.terminal"
                ) || Self::host_work_scope(s))
            })
            || self.scopes.iter().collect::<BTreeSet<_>>().len() != self.scopes.len()
            || !self.scopes.iter().any(|s| s == "agent.view")
            || (self.scopes.iter().any(|s| s == "agent.notify")
                && (!self.scopes.iter().any(|s| s == "agent.message")
                    || !self.scopes.iter().any(|s| s == "agent.prompt")))
            || !(1..=10_000).contains(&self.quota_per_second)
            || self.r9_svc.as_ref().is_some_and(|s| {
                s.len() != 64
                    || !s
                        .bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            })
            || chrono::DateTime::parse_from_rfc3339(&self.expires_at).is_err()
        {
            return Err(());
        }
        Ok(())
    }
    pub fn expires_at(&self) -> Result<i64, ()> {
        chrono::DateTime::parse_from_rfc3339(&self.expires_at)
            .map(|d| d.timestamp())
            .map_err(|_| ())
    }

    fn recorded_revocation(&self) -> Option<&str> {
        self.revoked_at.as_ref().and_then(Option::as_deref)
    }

    fn retain_revocation_time(&mut self, prior: &Self) -> Result<(), ()> {
        if self.owner_account != prior.owner_account { return Err(()); }
        if prior.revoked_at.is_some() {
            if !self.preserves_observed_lifecycle(prior)
                || matches!((self.recorded_revocation(), prior.recorded_revocation()), (Some(a), Some(b)) if a != b)
            {
                return Err(());
            }
            if self.recorded_revocation().is_none() {
                self.revoked_at = prior.revoked_at.clone();
            }
        }
        Ok(())
    }
}

#[derive(Deserialize)]
pub(crate) struct InitialIntegration {
    pub id: String,
    #[serde(flatten)]
    pub policy: IntegrationPolicy,
}

// Account events distinguish required JSON nulls from omitted fields. Other
// event kinds can carry new metadata without changing their interpretation.
fn present<'de, D, T>(deserializer: D) -> Result<Option<T>, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Deserialize<'de>,
{
    T::deserialize(deserializer).map(Some)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Change {
    pub id: u64,
    #[serde(default, deserialize_with = "present")]
    integration_id: Option<Option<String>>,
    pub kind: String,
    at: Option<serde_json::Value>,
    release_id: Option<serde_json::Value>,
    binding: Option<serde_json::Value>,
    // The event's historical state is deliberately not used as current policy.
    pub integration: Option<IntegrationPolicy>,
    #[serde(default, deserialize_with = "present")]
    account: Option<serde_json::Value>,
    #[serde(default, deserialize_with = "present")]
    reason: Option<serde_json::Value>,
    #[serde(default, deserialize_with = "present")]
    state: Option<serde_json::Value>,
}

impl Change {
    fn binding_release(&self) -> Result<PendingRelease, ()> {
        let target = self.binding.as_ref().and_then(|b| b.as_object()).ok_or(())?;
        if self.integration_id != Some(None) || self.integration.is_some()
            || self.reason.as_ref().and_then(|v| v.as_str()) != Some("agora_build")
            || self.state.as_ref() != Some(&serde_json::Value::Null) || target.len() != 4
        {
            return Err(());
        }
        let text = |name: &str| target.get(name).and_then(|v| v.as_str()).map(str::to_owned).ok_or(());
        let release = PendingRelease {
            release_id: self.release_id.as_ref().and_then(|v| v.as_str()).ok_or(())?.into(),
            account: self.account.as_ref().and_then(|v| v.as_str()).ok_or(())?.into(),
            account_id: text("accountId")?, genesis_hash: text("genesisHash")?, binding_id: text("bindingId")?,
            version: target.get("version").and_then(|v| v.as_u64()).ok_or(())?,
            requested_at: self.at.as_ref().and_then(|v| v.as_str()).ok_or(())?.into(),
        };
        release.validate()?;
        Ok(release)
    }

    pub(crate) fn integration_id(&self) -> Option<&str> {
        self.integration_id.as_ref().and_then(Option::as_deref)
    }
}

#[derive(Deserialize)]
pub(crate) struct FeedPage {
    pub changes: Vec<Change>,
    pub cursor: u64,
    pub integrations: Option<Vec<InitialIntegration>>,
    /// Where the last of several pages began.
    #[serde(skip)]
    last_from: Option<u64>,
}

impl FeedPage {
    /// Add the page that Portal answered at this one's cursor.
    pub(crate) fn append(&mut self, next: Self) -> Result<(), ()> {
        if next.integrations.is_some() || next.cursor < self.cursor
            || self.changes.last().is_some_and(|change| change.id > self.cursor)
            || next.changes.first().is_some_and(|change| change.id <= self.cursor)
        {
            return Err(());
        }
        self.last_from = Some(self.cursor);
        self.changes.extend(next.changes);
        self.cursor = next.cursor;
        Ok(())
    }

    pub(crate) fn parse(bytes: &[u8]) -> Result<Self, ()> {
        let value = atem_client::canonical::StrictValue::parse(
            bytes, crate::integration_checkpoint::MAX_CHECKPOINT_BYTES,
        ).map_err(|_| ())?;
        let page: Self = serde_json::from_value(value.value().clone()).map_err(|_| ())?;
        (page.changes.len() <= PAGE_LIMIT).then_some(page).ok_or(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct PolicyCheckpoint {
    pub binding: FeedBinding,
    pub cursor: u64,
    pub revision: u64,
    pub received_at: i64,
    // Beginning of a completed ordinary feed read. Slow HTTP responses cannot
    // extend binding-based admission by their transit time.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    feed_read_started_ms: Option<i64>,
    // Revision at which each external verifier's uninterrupted grant began.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    verifier_grants: BTreeMap<String, u64>,
    pub denied: bool,
    pub integrations: BTreeMap<String, IntegrationPolicy>,
    // Present only after observing an authenticated prefix starting at cursor zero.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    first_revocations: Option<BTreeMap<String, FirstRevocation>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub portal_snapshot: Option<crate::integration_checkpoint::PortalCheckpoint>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub portal_snapshot_revision: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    availability: Option<Availability>,
    // Last ordinary page only. The shared journal retains every release at commit.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    binding_releases: Vec<PendingRelease>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct FirstRevocation {
    id: u64,
    owner: String,
    at: Option<String>,
}

impl PolicyCheckpoint {
    pub fn empty(binding: FeedBinding) -> Result<Self, ()> {
        binding.validate()?;
        Ok(Self {
            binding,
            cursor: 0,
            revision: 0,
            received_at: 0,
            feed_read_started_ms: None,
            verifier_grants: BTreeMap::new(),
            denied: true,
            integrations: BTreeMap::new(),
            first_revocations: None,
            portal_snapshot: None,
            portal_snapshot_revision: None,
            availability: None,
            binding_releases: Vec::new(),
        })
    }

    /// Run only on a response fetched with this Station's report credential.
    /// A full snapshot reconciles removals; service keys and native consent are
    /// independent records and are never replaced by this reducer.
    pub fn apply(&self, requested_cursor: u64, page: FeedPage, now: i64) -> Result<Self, ()> {
        if now < 0
            || requested_cursor > MAX_SAFE_INTEGER
            || page.cursor > MAX_SAFE_INTEGER
            || (requested_cursor != 0 && requested_cursor != self.cursor)
            || (requested_cursor == 0) != page.integrations.is_some()
            || page.cursor < requested_cursor
        {
            return Err(());
        }
        let mut next = self.clone();
        if self.denied || (requested_cursor == 0 && self.cursor != 0) {
            next.verifier_grants.clear();
        }
        // An ordinary feed response cannot refresh the independently changing bindings.
        next.feed_read_started_ms = None;
        next.portal_snapshot_revision = None;
        next.binding_releases.clear();
        if let Some(snapshot) = page.integrations {
            next.first_revocations.get_or_insert_with(BTreeMap::new);
            next.integrations.clear();
            for mut row in snapshot {
                if !client_id(&row.id, "i-") || next.integrations.contains_key(&row.id) {
                    return Err(());
                }
                row.policy.validate()?;
                if let Some(prior) = self.integrations.get(&row.id) {
                    row.policy.retain_revocation_time(prior)?;
                }
                next.integrations.insert(row.id, row.policy);
            }
        }
        let mut previous = requested_cursor;
        for change in &page.changes {
            // Event IDs are global: gaps between this Station's events are valid.
            if change.id <= previous
                || change.kind.is_empty()
                || change.kind.len() > 128
            {
                return Err(());
            }
            previous = change.id;
            // A page can contain both pause and resume while both event rows
            // contain the same latest integration projection.
            match change.kind.as_str() {
                "account_disabled" => {
                    if let Some(owner) = change.account.as_ref().and_then(serde_json::Value::as_str) {
                        next.verifier_grants.retain(|id, _| next.integrations.get(id)
                            .is_some_and(|row| row.owner_account != owner));
                    } else {
                        next.verifier_grants.clear();
                    }
                }
                "accounts_incomplete" => next.verifier_grants.clear(),
                _ => {}
            }
            if change.kind == "binding_released" {
                if !crate::integration_checkpoint::PortalCheckpoint::built_in(&self.binding) {
                    return Err(());
                }
                next.binding_releases.push(change.binding_release()?);
            }
            if let Some(id) = change.integration_id() {
                if !client_id(id, "i-") {
                    return Err(());
                }
                if change.kind == "integration_revoked" {
                    if let (Some(events), Some(policy)) = (&mut next.first_revocations, &change.integration) {
                        let at = change.at.as_ref().and_then(serde_json::Value::as_str)
                            .filter(|at| crate::integration_checkpoint::timestamp(at)).map(str::to_owned);
                        let event = FirstRevocation { id: change.id, owner: policy.owner_account.clone(), at };
                        let prior = events.entry(id.to_owned()).or_insert_with(|| event.clone());
                        if event.owner != prior.owner || event.id < prior.id || event.id == prior.id && event != *prior {
                            return Err(());
                        }
                    }
                }
                let continuous = change.integration.as_ref().zip(next.integrations.get(id))
                    .is_some_and(|(new, old)| new.same_verifier(old) && new.active_service_grant(now));
                if !continuous || matches!(change.kind.as_str(), "integration_paused" | "integration_revoked" | "integration_reconciled")
                    || change.state.as_ref().and_then(serde_json::Value::as_str)
                        .is_some_and(|state| matches!(state, "paused" | "expired" | "revoking" | "revoked"))
                {
                    next.verifier_grants.remove(id);
                }
                match &change.integration {
                    Some(policy) => {
                        policy.validate()?;
                        let mut policy = policy.clone();
                        if let Some(prior) = next.integrations.get(id).or_else(|| self.integrations.get(id)) {
                            policy.retain_revocation_time(prior)?;
                        }
                        next.integrations.insert(id.to_owned(), policy);
                    }
                    None => {
                        next.integrations.remove(id);
                    }
                }
            } else if change.integration.is_some() {
                return Err(());
            }
        }
        // The authenticated cursor can advance past the final visible change.
        if previous > page.cursor {
            return Err(());
        }
        for (id, policy) in &next.integrations {
            if policy.revoked_at.is_some() {
                next.known_revocation_ms(id)?;
            }
        }
        if self.integrations.iter().any(|(id, old)| old.revoked_at.is_some() && !next.integrations.contains_key(id)) {
            return Err(());
        }
        // A reset or malformed availability change needs another exact checkpoint.
        // A read from zero that ends before the stored cursor is a reset too.
        // Ordinary integration polling can still advance independently.
        let last_from = page.last_from.unwrap_or(requested_cursor);
        if self.denied || page.cursor < self.cursor ||
            next.availability.as_mut().is_some_and(|state|
                state.advance(requested_cursor, last_from, page.cursor, &page.changes).is_err()) {
            next.availability = None;
        }
        next.cursor = page.cursor;
        next.revision = next.revision.checked_add(1).ok_or(())?;
        next.verifier_grants.retain(|id, _| next.integrations.get(id).is_some_and(|row|
            self.integrations.get(id).is_some_and(|old| row.same_verifier(old)
                && old.grant_unexpired(now))));
        for (id, row) in &next.integrations {
            if row.active_service_grant(now) {
                next.verifier_grants.entry(id.clone()).or_insert(next.revision);
            } else {
                next.verifier_grants.remove(id);
            }
        }
        next.received_at = now;
        next.denied = false;
        Ok(next)
    }

    /// Retain the exact source with a new CAS revision even when its cursor is unchanged.
    /// This is collection, not complete recovery evidence or permission to reopen.
    pub(crate) fn apply_checkpoint(
        &self,
        snapshot: crate::integration_checkpoint::PortalCheckpoint,
        now: i64,
    ) -> Result<Self, ()> {
        snapshot.validate_for(&self.binding)?;
        if now < 0 || (snapshot.cursor < self.cursor && !self.denied) {
            return Err(());
        }
        for (id, old) in &self.integrations {
            match snapshot.integrations.get(id) {
                Some(row) if !row.policy.preserves_observed_lifecycle(old)
                    || old.recorded_revocation().is_some() && old.recorded_revocation() != row.revoked_at.as_deref() => return Err(()),
                None if matches!(old.state.as_str(), "revoking" | "revoked") => return Err(()),
                _ => {}
            }
        }
        if let Some(previous) = &self.portal_snapshot {
            for (id, old) in &previous.integrations {
                let next = snapshot.integrations.get(id).ok_or(())?;
                if !next.policy.preserves_observed_lifecycle(&old.policy)
                    || old.revoked_at.is_some() && old.revoked_at != next.revoked_at
                {
                    return Err(());
                }
            }
        }
        if self.portal_snapshot.as_ref().is_some_and(|old| snapshot.cursor < old.cursor) {
            return Err(());
        }
        if let Some(previous) = self.portal_snapshot.as_ref().and_then(|source| source.bindings.as_ref()) {
            let current = snapshot.bindings.as_ref().ok_or(())?.iter()
                .map(|row| ((&row.account_id, &row.genesis_hash), row)).collect::<BTreeMap<_, _>>();
            for old in previous {
                let row = *current.get(&(&old.account_id, &old.genesis_hash)).ok_or(())?;
                if row.version < old.version || (row.version == old.version && row != old) {
                    return Err(());
                }
            }
        }
        let mut next = self.clone();
        if snapshot.cursor != self.cursor {
            next.feed_read_started_ms = None;
        }
        // A checkpoint can reveal a disable or changed key before ordinary polling catches up.
        if snapshot.cursor >= self.cursor {
            next.verifier_grants.retain(|id, _| snapshot.integrations.get(id).is_some_and(|row|
                row.policy.active_service_grant(now)
                    && self.integrations.get(id).is_some_and(|old| row.policy.same_verifier(old))
                    && snapshot.accounts.as_ref().is_none_or(|accounts| accounts.enabled(&row.policy.owner_account))));
        }
        next.revision = self.revision.checked_add(1).ok_or(())?;
        // Collection cannot replace live policy, refresh its lease or clear a denial.
        next.availability = snapshot.accounts.as_ref().map(|a| Availability::from_checkpoint(snapshot.cursor, a));
        next.portal_snapshot = Some(snapshot);
        next.portal_snapshot_revision = Some(next.revision);
        Ok(next)
    }

    pub(crate) fn record_completed_read(&mut self, started_ms: i64, ended_ms: i64) {
        if started_ms >= 0 && ended_ms >= started_ms && !self.denied
            && self.portal_snapshot.as_ref().is_none_or(|snapshot| snapshot.cursor <= self.cursor)
            && (!crate::integration_checkpoint::PortalCheckpoint::built_in(&self.binding)
                || self.portal_snapshot.as_ref().is_some_and(|s| s.pending_releases.is_some()))
        {
            self.feed_read_started_ms = Some(started_ms);
        }
    }

    pub(crate) fn binding_feed_current(&self, account: &str, genesis: &str, now_ms: i64) -> bool {
        if !crate::integration_checkpoint::PortalCheckpoint::built_in(&self.binding) {
            return true;
        }
        let Some(snapshot) = &self.portal_snapshot else { return false };
        let Some(bindings) = &snapshot.bindings else { return false };
        if !bindings.iter().any(|r| r.account_id == account && r.genesis_hash == genesis) {
            return true;
        }
        self.recent_d27_read(now_ms)
    }

    pub(crate) fn recent_d27_read(&self, now_ms: i64) -> bool {
        !self.denied && self.portal_snapshot.as_ref().is_some_and(|s|
            s.pending_releases.is_some() && s.cursor <= self.cursor)
            && self.feed_read_started_ms.and_then(|start| now_ms.checked_sub(start))
                .is_some_and(|age| (0..60_000).contains(&age))
    }

    pub(crate) fn external_verifier_grant(&self, id: &str, owner: &str, fingerprint: &str, now_ms: i64) -> Option<u64> {
        let row = self.current(id, owner, now_ms / 1000).ok()?;
        let age = now_ms.checked_sub(self.feed_read_started_ms?)?;
        if !(0..60_000).contains(&age) || row.r9_svc.as_deref() != Some(fingerprint)
            || !row.active_service_grant(now_ms / 1000)
            || (crate::integration_checkpoint::PortalCheckpoint::built_in(&self.binding) && !self.recent_d27_read(now_ms))
        {
            return None;
        }
        if let Some(cut) = self.portal_snapshot.as_ref().filter(|cut| cut.cursor == self.cursor) {
            let observed = &cut.integrations.get(id)?.policy;
            if !observed.same_verifier(row) || !observed.active_service_grant(now_ms / 1000) {
                return None;
            }
        }
        self.verifier_grants.get(id).copied()
    }

    pub(crate) fn allows_delegated_release(&self, owner: &str) -> bool {
        !crate::integration_checkpoint::PortalCheckpoint::built_in(&self.binding)
            || (!self.denied && self.availability.as_ref().is_some_and(|s| s.enabled_at(self.cursor, owner)))
    }

    /// Call inside the signing or recovery transaction. Report credentials rotate
    /// independently of the ownership version for a Station and device list.
    pub(crate) async fn allows_list_release_in(
        &self, tx: &mut sqlx::PgConnection, owner: &str, account_id: &str, genesis: &str,
    ) -> Result<bool, ()> {
        if !crate::integration_checkpoint::PortalCheckpoint::built_in(&self.binding) {
            return Ok(true);
        }
        if !self.allows_delegated_release(owner) {
            return Ok(false);
        }
        let source = self.portal_snapshot.as_ref().ok_or(())?;
        source.validate_for(&self.binding)?;
        let current = source.bindings.as_ref().ok_or(())?.iter()
            .find(|row| row.account_id == account_id && row.genesis_hash == genesis);
        if current.is_some_and(|row| row.account != owner || row.binding_state != "bound") {
            return Ok(false);
        }
        // Keep new observations ordered with the actual release through commit.
        sqlx::query("SELECT pg_advisory_xact_lock_shared(hashtextextended($1, 29))")
            .bind(self.binding.report_control_binding()).execute(&mut *tx).await.map_err(|_| ())?;
        let observed_denial: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM station_delegated_availability_fences
             WHERE issuer=$1 AND portal_origin=$2 AND station_origin=$3
               AND account IN ('', $4) AND minimum_cursor > $5)",
        ).bind(&self.binding.issuer).bind(&self.binding.portal_origin).bind(&self.binding.station_origin)
        .bind(owner).bind(self.cursor as i64).fetch_one(&mut *tx).await.map_err(|_| ())?;
        if observed_denial {
            return Ok(false);
        }
        Ok(!self.has_competing_binding(tx, account_id, genesis, current).await?)
    }

    /// Binding versions are shared by every report credential for this Station.
    pub(crate) async fn has_competing_binding(
        &self, tx: &mut sqlx::PgConnection, account_id: &str, genesis: &str,
        current: Option<&crate::integration_checkpoint::Binding>,
    ) -> Result<bool, ()> {
        sqlx::query_scalar(
            "SELECT EXISTS (
               SELECT 1 FROM station_binding_release_requests
               WHERE issuer=$6 AND portal_origin=$7 AND station_origin=$8
                 AND account_id=$2 AND genesis=$3
                 AND ($5::bigint IS NULL OR version > $5 OR (version=$5
                      AND binding_id=$4::jsonb->>'bindingId' AND account=$4::jsonb->>'account'))
             ) OR EXISTS (
               SELECT 1 FROM station_native_binding_transitions n
               WHERE (n.issuer,n.portal_origin,n.station_origin,n.account_id,n.genesis)=($6,$7,$8,$2,$3)
                 AND ($5::bigint IS NULL OR n.version > $5 OR (n.version=$5 AND
                    (n.report - 'state' - 'reportId') <> $4::jsonb))
             ) OR EXISTS (
               SELECT 1 FROM station_applied_binding_releases a
               WHERE (a.issuer,a.portal_origin,a.station_origin)=($6,$7,$8)
                 AND (a.account_id,a.genesis)=($2,$3) AND ($5::bigint IS NULL OR a.version > $5
                   OR (a.version=$5 AND ($4::jsonb->>'bindingState' <> 'released'
                     OR a.report->>'account' <> $4::jsonb->>'account'
                     OR a.report->>'bindingId' <> $4::jsonb->>'bindingId')))
             ) OR EXISTS (
               SELECT 1 FROM station_integration_policy p
               CROSS JOIN LATERAL jsonb_array_elements(
                 p.checkpoint::jsonb->'portal_snapshot'->'bindings') AS observation(value)
               WHERE p.binding <> $1
                 AND p.binding::jsonb - 'report_client_id' = $1::text::jsonb - 'report_client_id'
                 AND value->>'accountId'=$2 AND value->>'genesisHash'=$3
                 AND ($4::jsonb IS NULL OR (value->>'version')::bigint > $5
                      OR ((value->>'version')::bigint = $5 AND value <> $4::jsonb)))",
        )
        .bind(self.binding.storage_key()?).bind(account_id).bind(genesis)
        .bind(current.map(sqlx::types::Json)).bind(current.map(|row| row.version as i64))
        .bind(&self.binding.issuer).bind(&self.binding.portal_origin).bind(&self.binding.station_origin)
        .fetch_one(tx).await.map_err(|_| ())
    }

    pub(crate) fn policy_current(&self, now: i64) -> bool {
        !self.denied && self.revision != 0
            && now.checked_sub(self.received_at).is_some_and(|age| (0..MAX_POLICY_AGE_SECS).contains(&age))
    }

    /// An empty ordinary poll can refresh the read times while a service key is
    /// being prepared. Compare every other field, including future additions.
    pub(crate) fn preserves_provisioning_policy(&self, mut before: Self, now: i64) -> bool {
        if !before.policy_current(now) || !self.policy_current(now) {
            return false;
        }
        if self.revision != before.revision {
            // Multiple commits could conceal an intervening denial or reset.
            if before.revision.checked_add(1) != Some(self.revision)
                || self.received_at < before.received_at
                || self.feed_read_started_ms < before.feed_read_started_ms
                || self.portal_snapshot_revision.is_some()
            {
                return false;
            }
            before.revision = self.revision;
            before.received_at = self.received_at;
            before.feed_read_started_ms = self.feed_read_started_ms;
        }
        self == &before
    }

    /// A newer authenticated checkpoint may have observed a hold, a shorter
    /// grant or narrower permissions before ordinary polling catches up.
    pub(crate) fn allows_service_renewal(&self, id: &str, owner: &str, now: i64) -> bool {
        let Ok(live) = self.owned(id, owner, now) else { return false };
        if !live.active_service_grant(now) ||
            (self.availability.is_some() && self.route_account_disabled(Some(owner)) != Some(false)) {
            return false;
        }
        self.portal_snapshot.as_ref().filter(|cut| cut.cursor >= self.cursor).is_none_or(|cut| {
            cut.integrations.get(id).is_some_and(|row| {
                let observed = &row.policy;
                observed.same_verifier(live) && observed.active_service_grant(now)
                    && observed.expires_at() == live.expires_at()
                    && live.scopes.iter().all(|scope| observed.scopes.contains(scope))
            })
        })
    }

    pub(crate) fn allows_control_release(&self, id: &str, owner: &str, now: i64) -> bool {
        let Ok(live) = self.owned(id, owner, now) else { return false };
        if !live.confirms_control_release(now) { return false; }
        // A checkpoint can observe a pause before ordinary polling reaches that event.
        self.portal_snapshot.as_ref().filter(|cut| cut.cursor >= self.cursor).is_none_or(|cut| {
            cut.integrations.get(id).is_some_and(|row| row.policy.same_verifier(live)
                && row.policy.confirms_control_release(now))
        })
    }

    /// Either authenticated source can be the first to observe a revocation.
    pub(crate) fn known_revocation_ms(&self, id: &str) -> Result<Option<u64>, ()> {
        let Some(current) = self.integrations.get(id) else {
            return Ok(None);
        };
        if !matches!(current.state.as_str(), "revoking" | "revoked") {
            return Ok(None);
        }
        if self.portal_snapshot.as_ref().is_some_and(|cut| cut.binding != self.binding) {
            return Err(());
        }
        let stopped_checkpoint = self.portal_snapshot.as_ref().and_then(|cut| cut.integrations.get(id))
            .filter(|row| row.policy.same_verifier(current) && matches!(row.policy.state.as_str(), "revoking" | "revoked"));
        let checkpoint_at = stopped_checkpoint.and_then(|row| row.revoked_at.as_deref());
        let ordinary_at = current.recorded_revocation();
        if matches!((ordinary_at, checkpoint_at), (Some(a), Some(b)) if a != b) {
            return Err(());
        }
        let first_event = || {
            if current.revoked_at != Some(None) && stopped_checkpoint.is_none() { return None; }
            let event = self.first_revocations.as_ref()?.get(id)?;
            if event.owner != current.owner_account { return None; }
            event.at.as_deref()
        };
        ordinary_at.or(checkpoint_at).or_else(first_event).map(|at| {
            let time = chrono::DateTime::parse_from_rfc3339(at).map_err(|_| ())?;
            u64::try_from(time.timestamp_millis()).map_err(|_| ())
        }).transpose()
    }

    pub(crate) fn owned(&self, id: &str, owner: &str, now: i64) -> Result<&IntegrationPolicy, ()> {
        if !self.policy_current(now) {
            return Err(());
        }
        let policy = self.integrations.get(id).ok_or(())?;
        policy.validate()?;
        if policy.owner_account != owner {
            return Err(());
        }
        Ok(policy)
    }

    pub fn current(&self, id: &str, owner: &str, now: i64) -> Result<&IntegrationPolicy, ()> {
        let policy = self.owned(id, owner, now)?;
        if !policy.supported_by_build() || !policy.unheld_and_unexpired(now) {
            return Err(());
        }
        Ok(policy)
    }

    /// Cleanup needs fresh authenticated policy, including after grant expiry.
    /// This does not authorize execution or signing a membership removal.
    pub fn revoking(&self, id: &str, owner: &str, now: i64) -> Result<&IntegrationPolicy, ()> {
        let policy = self.owned(id, owner, now)?;
        if policy.state != "revoking" { return Err(()); }
        Ok(policy)
    }
}

pub(crate) struct PolicyStore(pub sqlx::PgPool);

impl PolicyStore {
    pub(crate) const ROUTE_POLICY_WAIT: std::time::Duration = std::time::Duration::from_secs(3);
    /// Global pacing across replicas; nudges carry no authority and cannot
    /// consume the Portal's per-Station quota faster than once per second.
    pub async fn claim_poll(&self, binding: &FeedBinding) -> Result<bool, ()> {
        let result = sqlx::query("INSERT INTO station_integration_feed_poll(binding,not_before) VALUES ($1,clock_timestamp()+interval '1 second') ON CONFLICT(binding) DO UPDATE SET not_before=EXCLUDED.not_before WHERE station_integration_feed_poll.not_before <= clock_timestamp()")
            .bind(binding.storage_key()?).execute(&self.0).await.map_err(|_| ())?;
        Ok(result.rows_affected() == 1)
    }

    /// The ordinary feed gets up to 60 claims/minute. All replicas share one
    /// additional checkpoint read/minute within Portal's 120 reads/minute.
    pub(crate) async fn claim_checkpoint_poll(&self, binding: &FeedBinding) -> Result<bool, ()> {
        let result = sqlx::query(
            "UPDATE station_integration_feed_poll SET checkpoint_not_before=clock_timestamp()+interval '1 minute' \
             WHERE binding=$1 AND (checkpoint_not_before IS NULL OR checkpoint_not_before<=clock_timestamp())",
        )
        .bind(binding.storage_key()?)
        .execute(&self.0)
        .await
        .map_err(|_| ())?;
        Ok(result.rows_affected() == 1)
    }
    pub async fn load(&self, binding: &FeedBinding) -> Result<PolicyCheckpoint, ()> {
        let mut connection = self.0.acquire().await.map_err(|_| ())?;
        Self::load_in(&mut connection, binding).await
    }

    pub(crate) async fn load_in(connection: &mut sqlx::PgConnection, binding: &FeedBinding) -> Result<PolicyCheckpoint, ()> {
        let key = binding.storage_key()?;
        let saved: Option<String> = sqlx::query_scalar(
            "SELECT checkpoint FROM station_integration_policy WHERE binding=$1",
        )
        .bind(key)
        .fetch_optional(connection)
        .await
        .map_err(|_| ())?;
        Self::decode_checkpoint(binding, saved)
    }

    pub(crate) async fn lock_for_binding(
        db: &mut sqlx::PgConnection,
        binding: &FeedBinding,
    ) -> Result<PolicyCheckpoint, ()> {
        let policy = Self::locked_binding(db, binding,
            "SELECT checkpoint FROM station_integration_policy WHERE binding=$1 FOR SHARE NOWAIT").await?;
        binding.lock_control_read(db).await.map_err(|_| ())?;
        Ok(policy)
    }

    pub(crate) async fn lock_before_route(
        db: &mut sqlx::PgConnection, binding: &FeedBinding,
    ) -> Result<PolicyCheckpoint, ()> {
        // Dropping a SQLx future leaves PostgreSQL executing the statement. Cap
        // the SELECT on the backend too, preserving stricter caller deadlines.
        let previous: Option<String> = sqlx::query_scalar(
            "WITH prior AS MATERIALIZED (SELECT current_setting('statement_timeout') AS value)
             SELECT value, set_config('statement_timeout', $1, true) FROM prior
             WHERE value::interval = interval '0' OR value::interval > $1::interval",
        )
        .bind(format!("{}ms", Self::ROUTE_POLICY_WAIT.as_millis()))
        .fetch_optional(&mut *db).await.map_err(|_| ())?;
        let policy = Self::locked_binding(db, binding,
            "SELECT checkpoint FROM station_integration_policy WHERE binding=$1 FOR SHARE").await?;
        if let Some(previous) = previous {
            sqlx::query("SELECT set_config('statement_timeout', $1, true)")
                .bind(previous).execute(db).await.map_err(|_| ())?;
        }
        Ok(policy)
    }

    async fn locked_binding(
        db: &mut sqlx::PgConnection, binding: &FeedBinding, query: &'static str,
    ) -> Result<PolicyCheckpoint, ()> {
        let saved: Option<String> = sqlx::query_scalar(query)
        .bind(binding.storage_key()?)
        .fetch_optional(&mut *db)
        .await
        .map_err(|_| ())?;
        Self::decode_checkpoint(binding, saved)
    }

    pub(crate) fn decode_checkpoint(binding: &FeedBinding, saved: Option<String>) -> Result<PolicyCheckpoint, ()> {
        match saved {
            None => PolicyCheckpoint::empty(binding.clone()),
            Some(saved) => {
                let checkpoint: PolicyCheckpoint = serde_json::from_str(&saved).map_err(|_| ())?;
                if checkpoint.binding != *binding
                    || checkpoint.cursor > MAX_SAFE_INTEGER
                    || checkpoint.availability.as_ref().is_some_and(|s| !s.valid_for(binding))
                    || checkpoint.received_at < 0
                {
                    return Err(());
                }
                for (id, policy) in &checkpoint.integrations {
                    if !client_id(id, "i-") {
                        return Err(());
                    }
                    policy.validate()?;
                }
                if checkpoint.first_revocations.as_ref().is_some_and(|events| events.iter().any(|(id, event)| {
                    !client_id(id, "i-") || !crate::integration_checkpoint::account_id(&event.owner)
                        || !(1..=MAX_SAFE_INTEGER).contains(&event.id)
                        || event.at.as_deref().is_some_and(|at| !crate::integration_checkpoint::timestamp(at))
                })) {
                    return Err(());
                }
                if let Some(snapshot) = &checkpoint.portal_snapshot {
                    snapshot.validate_for(binding)?;
                    if let Some(revision) = checkpoint.portal_snapshot_revision {
                        if revision != checkpoint.revision { return Err(()); }
                    }
                } else if checkpoint.portal_snapshot_revision.is_some() { return Err(()); }
                Ok(checkpoint)
            }
        }
    }

    pub async fn deny(&self, binding: &FeedBinding) -> Result<(), ()> {
        let key = binding.storage_key()?;
        let empty =
            serde_json::to_string(&PolicyCheckpoint::empty(binding.clone())?).map_err(|_| ())?;
        let mut tx = self.0.begin().await.map_err(|_| ())?;
        sqlx::query("INSERT INTO station_integration_policy(binding,checkpoint) VALUES ($1,$2) ON CONFLICT DO NOTHING")
            .bind(&key).bind(empty).execute(&mut *tx).await.map_err(|_| ())?;
        let saved: String = sqlx::query_scalar(
            "SELECT checkpoint FROM station_integration_policy WHERE binding=$1 FOR UPDATE",
        )
        .bind(&key)
        .fetch_one(&mut *tx)
        .await
        .map_err(|_| ())?;
        let mut checkpoint: PolicyCheckpoint = serde_json::from_str(&saved).map_err(|_| ())?;
        if checkpoint.binding != *binding {
            return Err(());
        }
        checkpoint.denied = true;
        checkpoint.feed_read_started_ms = None;
        checkpoint.availability = None;
        checkpoint.portal_snapshot_revision = None;
        checkpoint.revision = checkpoint.revision.checked_add(1).ok_or(())?;
        sqlx::query("UPDATE station_integration_policy SET checkpoint=$1,recovery_generation=NULL,recovery_revision=NULL WHERE binding=$2")
            .bind(serde_json::to_string(&checkpoint).map_err(|_| ())?)
            .bind(key)
            .execute(&mut *tx)
            .await
            .map_err(|_| ())?;
        tx.commit().await.map_err(|_| ())
    }

    /// Compare the complete prior checkpoint, so parallel replicas or an old
    /// response cannot overwrite a newer pause/revocation or advance its cursor.
    pub async fn commit(
        &self,
        previous: &PolicyCheckpoint,
        next: &PolicyCheckpoint,
    ) -> Result<(), ()> {
        self.commit_for_recovery(previous, next, None).await
    }

    pub(crate) async fn commit_for_recovery(
        &self, previous: &PolicyCheckpoint, next: &PolicyCheckpoint,
        recovery: Option<&crate::remote_api::recovery::delegated_recovery::Binding>,
    ) -> Result<(), ()> {
        if next.binding != previous.binding
            || next.revision != previous.revision.checked_add(1).ok_or(())?
        {
            return Err(());
        }
        let key = previous.binding.storage_key()?;
        let old = serde_json::to_string(previous).map_err(|_| ())?;
        let new = serde_json::to_string(next).map_err(|_| ())?;
        let mut tx = self.0.begin().await.map_err(|_| ())?;
        if let Some(fence) = recovery {
            if fence.origin != next.binding.station_origin || next.portal_snapshot_revision != Some(next.revision) {
                return Err(());
            }
            fence.lock_mode(&mut tx, false).await.map_err(|_| ())?;
        }
        sqlx::query("INSERT INTO station_integration_policy(binding,checkpoint) VALUES ($1,$2) ON CONFLICT DO NOTHING")
            .bind(&key).bind(serde_json::to_string(&PolicyCheckpoint::empty(previous.binding.clone())?).map_err(|_| ())?)
            .execute(&mut *tx).await.map_err(|_| ())?;
        let result = sqlx::query("UPDATE station_integration_policy SET checkpoint=$1,
            recovery_generation=$4,recovery_revision=CASE WHEN $4::bigint IS NULL THEN NULL ELSE ($1::jsonb->>'revision')::numeric END
            WHERE binding=$2 AND checkpoint=$3")
            .bind(new).bind(key).bind(old).bind(recovery.map(|f| f.generation)).execute(&mut *tx).await.map_err(|_| ())?;
        if result.rows_affected() != 1 {
            return Err(());
        }
        let changed_availability = next.availability != previous.availability || next.cursor != previous.cursor;
        let observed_checkpoint = next.portal_snapshot_revision == Some(next.revision);
        let changed_feed = observed_checkpoint || changed_availability || !next.binding_releases.is_empty();
        let built_in = crate::integration_checkpoint::PortalCheckpoint::built_in(&next.binding);
        if changed_feed {
            // A verifier can use a different report credential on another
            // replica. Order its challenge delivery with this observation.
            sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 29))")
                .bind(next.binding.report_control_binding()).execute(&mut *tx).await.map_err(|_| ())?;
        }
        if changed_feed && built_in {
            let releases = if observed_checkpoint {
                next.portal_snapshot.as_ref().and_then(|s| s.pending_releases.as_deref()).unwrap_or_default()
            } else {
                &next.binding_releases
            };
            PendingRelease::retain(&mut tx, &next.binding, releases).await?;
            if observed_checkpoint {
                Self::confirm_binding_releases(&mut tx, next.portal_snapshot.as_ref().ok_or(())?).await?;
            }
            if changed_availability {
                availability::retain_observation(&mut tx, &next.binding, next.cursor, next.availability.as_ref()).await?;
            }
        }
        tx.commit().await.map_err(|_| ())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    const ID: &str = "i-01234567890123456789012345";
    const OWNER: &str = "ab01234567890123456789012345";
    fn binding() -> FeedBinding {
        FeedBinding {
            issuer: "https://auth.example".into(),
            portal_origin: "https://portal.example".into(),
            station_origin: "https://custom.example".into(),
            report_client_id: "s-01234567890123456789012345".into(),
        }
    }
    fn policy(state: &str) -> Value {
        json!({"ownerAccount":OWNER,"state":state,"scopes":["agent.view"],"r9Svc":"a".repeat(64),
            "expiresAt":"2099-01-01T00:00:00.000Z","quotaPerSecond":1})
    }
    fn initial() -> FeedPage {
        let mut row = policy("ready");
        row["id"] = json!(ID);
        serde_json::from_value(json!({"changes":[],"cursor":0,"integrations":[row]})).unwrap()
    }
    fn page(id: u64, state: &str) -> FeedPage {
        serde_json::from_value(json!({"changes":[{"id":id,"integrationId":ID,
            "kind":"future_kind","state":"ready","integration":policy(state)}],"cursor":id}))
        .unwrap()
    }
    #[test]
    fn provisioning_requires_fresh_observations_and_at_most_one_poll() {
        let before = PolicyCheckpoint::empty(binding()).unwrap().apply(0, initial(), 100).unwrap();
        let mut refresh = before.apply(0, initial(), 101).unwrap();
        refresh.feed_read_started_ms = Some(100_500);
        assert!(before.preserves_provisioning_policy(before.clone(), 100));
        assert!(refresh.preserves_provisioning_policy(before.clone(), 101));
        assert!(!refresh.preserves_provisioning_policy(before.clone(), 100 + MAX_POLICY_AGE_SECS));
        assert!(!refresh.preserves_provisioning_policy(before.clone(), 99));

        let mut newer = refresh.clone();
        newer.revision += 1;
        assert!(!newer.preserves_provisioning_policy(before.clone(), 101));
        newer.feed_read_started_ms = None;
        assert!(!newer.preserves_provisioning_policy(refresh.clone(), 101));
        refresh.denied = true;
        assert!(!refresh.preserves_provisioning_policy(before, 101));
    }
    #[test]
    fn external_verifier_keeps_its_nonce_across_an_unrelated_integrations_pause() {
        let before = PolicyCheckpoint::empty(binding()).unwrap().apply(0, initial(), 1).unwrap();
        let revision = before.verifier_grants[ID];
        let mut own = policy("ready");
        own["id"] = json!(ID);
        let peer = "i-11234567890123456789012345";
        let mut paused = policy("paused");
        paused["id"] = json!(peer);
        let changes = json!({"cursor":1, "integrations":[own, paused], "changes":[{
            "id":1, "integrationId":peer, "kind":"integration_paused",
            "state":"paused", "integration":paused
        }]});
        let after = before.apply(0, serde_json::from_value(changes).unwrap(), 2).unwrap();
        assert_eq!(after.verifier_grants.get(ID), Some(&revision));
        assert!(!after.verifier_grants.contains_key(peer));
    }
    #[test]
    fn host_work_scopes_require_view_and_notify_prerequisites() {
        for scopes in [
            vec!["agent.view", "agent.launch"],
            vec!["agent.view", "agent.message"],
            vec!["agent.view", "agent.prompt", "agent.message", "agent.notify"],
        ] {
            let mut value = policy("ready");
            value["scopes"] = json!(scopes);
            let row: IntegrationPolicy = serde_json::from_value(value).unwrap();
            assert!(row.validate().is_ok());
        }
        for scopes in [
            vec!["agent.launch"],
            vec!["agent.view", "agent.notify"],
            vec!["agent.view", "agent.prompt", "agent.notify"],
            vec!["agent.view", "agent.message", "agent.notify"],
            vec!["agent.view", "agent.message", "agent.message"],
            vec!["agent.view", "agent.unknown"],
        ] {
            let mut value = policy("ready");
            value["scopes"] = json!(scopes);
            let row: IntegrationPolicy = serde_json::from_value(value).unwrap();
            assert!(row.validate().is_err());
        }
    }

    #[test]
    fn host_work_requests_do_not_block_other_integrations_or_authorize_partial_grants() {
        let peer = "i-11234567890123456789012345";
        let mut pending = policy("awaiting_approval");
        pending["id"] = json!(peer);
        pending["r9Svc"] = Value::Null;
        pending["scopes"] = json!(["agent.view", "agent.prompt", "agent.approve",
            "agent.launch", "agent.message", "agent.notify"]);
        let mut ordinary = policy("ready");
        ordinary["id"] = json!(ID);
        let snapshot = serde_json::from_value(json!({
            "changes": [], "integrations": [ordinary, pending], "cursor": 56
        })).unwrap();
        let saved = PolicyCheckpoint::empty(binding()).unwrap().apply(0, snapshot, 100).unwrap();
        let enabled = cfg!(feature = "host-work-api");
        assert_eq!(saved.current(peer, OWNER, 100).is_ok(), enabled);
        assert!(saved.current(ID, OWNER, 100).is_ok());

        let mut ready = pending;
        ready["state"] = json!("ready");
        ready["r9Svc"] = json!("b".repeat(64));
        let update = serde_json::from_value(json!({
            "cursor": 59, "changes": [
                {"id":57, "kind":"integration_updated", "integrationId":peer, "integration":ready},
                {"id":59, "kind":"integration_revoked", "integrationId":ID, "integration":policy("revoking")}
            ]
        })).unwrap();
        let next = saved.apply(56, update, 101).unwrap();
        let reloaded = PolicyStore::decode_checkpoint(&binding(), Some(serde_json::to_string(&next).unwrap())).unwrap();
        assert_eq!(reloaded.cursor, 59);
        assert!(reloaded.revoking(ID, OWNER, 101).is_ok());
        assert_eq!(reloaded.current(peer, OWNER, 101).is_ok(), enabled);
        let observed = reloaded.owned(peer, OWNER, 101).unwrap();
        assert_eq!(observed.scopes.len(), 6);
        assert_eq!(observed.confirms_control_release(101), enabled);
        assert_eq!(observed.active_service_grant(101), enabled);
    }

    #[test]
    fn renewal_requires_consistent_live_authority_at_an_equal_or_newer_portal_checkpoint() {
        use crate::integration_checkpoint::{CheckpointIntegration, PortalCheckpoint};
        let mut row = policy("ready");
        row["id"] = json!(ID);
        row["scopes"] = json!(["agent.view", "agent.prompt"]);
        let page = serde_json::from_value(json!({"cursor": 7, "changes": [], "integrations": [row]})).unwrap();
        let mut saved = PolicyCheckpoint::empty(binding()).unwrap().apply(0, page, 100).unwrap();
        let current = CheckpointIntegration { policy: saved.integrations[ID].clone(), revoked_at: None };
        let cut = PortalCheckpoint {
            binding: binding(), cursor: 8, at: "2026-11-30T00:00:00.000Z".into(),
            accounts: None, bindings: None, pending_releases: None,
            integrations: BTreeMap::from([(ID.into(), current)]),
        };
        saved.portal_snapshot = Some(cut.clone());
        assert!(saved.allows_service_renewal(ID, OWNER, 100));
        for (field, value) in [
            ("expiresAt", json!("2098-01-01T00:00:00.000Z")), ("r9Svc", json!("b".repeat(64))),
            ("scopes", json!(["agent.view"])), ("state", json!("revoked")), ("held", json!(true)),
        ] {
            let mut changed = cut.clone();
            let entry = changed.integrations.get_mut(ID).unwrap();
            let mut fields = serde_json::to_value(&entry.policy).unwrap();
            fields[field] = value;
            entry.policy = serde_json::from_value(fields).unwrap();
            saved.portal_snapshot = Some(changed);
            assert!(!saved.allows_service_renewal(ID, OWNER, 100), "{field}");
        }
        saved.portal_snapshot.as_mut().unwrap().integrations.clear();
        assert!(!saved.allows_service_renewal(ID, OWNER, 100));
    }

    #[test]
    fn legacy_deadline_uses_only_the_first_revocation_witnessed_from_cursor_zero() {
        let now = 1_800_000_000;
        let stamp = "2026-11-20T00:00:00.000Z";
        let later = "2026-11-23T00:00:00.000Z";
        let millis = |at: &str| chrono::DateTime::parse_from_rfc3339(at).unwrap().timestamp_millis() as u64;
        let mut row = policy("revoked");
        row["id"] = json!(ID);
        row["revokedAt"] = Value::Null;
        row["interruptRunning"] = json!(true);
        let apply = |state: &PolicyCheckpoint, id, kind, at: &str, projection: &Value| {
            let mut raw = json!({"cursor":id,"changes":[{"id":id,"kind":kind,"at":at,
                "integrationId":ID,"state":"revoked","integration":projection}]});
            if state.cursor == 0 { raw["integrations"] = json!([projection]); }
            state.apply(state.cursor, FeedPage::parse(&serde_json::to_vec(&raw).unwrap()).unwrap(), now).unwrap()
        };
        let origin = PolicyCheckpoint::empty(binding()).unwrap();
        let snapshot = apply(&origin, 1, "integration_created", stamp, &row);
        assert_eq!(snapshot.known_revocation_ms(ID), Ok(None), "the current projection alone cannot date a legacy revoke");
        let first = apply(&snapshot, 2, "integration_revoked", stamp, &row);
        let saved = PolicyStore::decode_checkpoint(&binding(), Some(serde_json::to_string(&first).unwrap())).unwrap();
        for kind in ["integration_interrupt_requested", "integration_revoked"] {
            let replay = apply(&saved, 3, kind, later, &row);
            assert_eq!(replay.known_revocation_ms(ID), Ok(Some(millis(stamp))));
        }
        let mut old_bytes = serde_json::to_value(&first).unwrap();
        old_bytes.as_object_mut().unwrap().remove("first_revocations");
        let old: PolicyCheckpoint = serde_json::from_value(old_bytes).unwrap();
        let late_only = apply(&old, 3, "integration_revoked", later, &row);
        assert_eq!(late_only.known_revocation_ms(ID), Ok(None), "an upgraded reader cannot assume a recent revoke was the first");
        row["revokedAt"] = json!("2026-11-19T00:00:00.000Z");
        let dated = apply(&saved, 3, "integration_interrupt_requested", later, &row);
        assert_eq!(dated.known_revocation_ms(ID), Ok(Some(millis("2026-11-19T00:00:00.000Z"))));
    }

    #[test]
    fn revocation_cleanup_requires_fresh_owner_policy_but_not_unexpired_execution() {
        let mut saved = PolicyCheckpoint::empty(binding()).unwrap().apply(0, initial(), 100).unwrap();
        assert!(saved.revoking(ID, OWNER, 100).is_err());
        let policy = saved.integrations.get_mut(ID).unwrap();
        policy.state = "revoking".into();
        policy.expires_at = "1970-01-01T00:00:01Z".into();
        assert!(saved.current(ID, OWNER, 100).is_err());
        assert!(saved.revoking(ID, OWNER, 100).is_ok());
        assert!(saved.revoking(ID, OWNER, 99).is_err());
        assert!(saved.revoking(ID, OWNER, 220).is_err());
        assert!(saved.revoking(ID, "ab11234567890123456789012345", 100).is_err());
        saved.denied = true;
        assert!(saved.revoking(ID, OWNER, 100).is_err());
    }

    #[test]
    fn current_snapshots_override_historical_events_and_global_id_gaps_are_valid() {
        let saved = PolicyCheckpoint::empty(binding())
            .unwrap()
            .apply(0, initial(), 100)
            .unwrap();
        let saved = saved
            .apply(
                0,
                {
                    let mut p = page(42, "paused");
                    p.integrations = Some(vec![]);
                    p
                },
                101,
            )
            .unwrap();
        assert_eq!(saved.current(ID, OWNER, 101).unwrap().state, "paused");
        let saved = saved.apply(42, page(93, "revoking"), 102).unwrap();
        assert_eq!(saved.current(ID, OWNER, 102).unwrap().state, "revoking");
        assert!(saved.apply(42, page(94, "ready"), 103).is_err());
        assert!(saved.apply(93, page(93, "ready"), 103).is_err());
    }
    #[test]
    fn owner_metadata_freshness_and_full_reconciliation_are_required() {
        let saved = PolicyCheckpoint::empty(binding())
            .unwrap()
            .apply(0, initial(), 100)
            .unwrap();
        assert!(saved.current(ID, OWNER, 219).is_ok());
        for now in [99, 220] {
            assert!(saved.current(ID, OWNER, now).is_err());
        }
        assert!(saved
            .current(ID, "ab11234567890123456789012345", 100)
            .is_err());
        let empty: FeedPage =
            serde_json::from_value(json!({"changes":[],"cursor":0,"integrations":[]})).unwrap();
        assert!(saved.apply(0, empty, 110).unwrap().integrations.is_empty());
        let mut missing = policy("ready");
        missing.as_object_mut().unwrap().remove("ownerAccount");
        assert!(serde_json::from_value::<IntegrationPolicy>(missing).is_err());
        let mut swapped = page(2, "ready");
        swapped.integrations = Some(vec![]);
        swapped.changes[0]
            .integration
            .as_mut()
            .unwrap()
            .owner_account = "ab11234567890123456789012345".into();
        assert!(saved.apply(0, swapped, 110).is_err());
        let mut swapped_snapshot = initial();
        swapped_snapshot.integrations.as_mut().unwrap()[0]
            .policy
            .owner_account = "ab11234567890123456789012345".into();
        assert!(saved.apply(0, swapped_snapshot, 110).is_err());
        let mut denied = saved;
        denied.denied = true;
        assert!(denied.current(ID, OWNER, 101).is_err());
    }
    #[test]
    fn a_hidden_removal_event_advances_the_cursor_and_commits_the_visible_revoke() {
        let mut row = policy("revoking");
        row["id"] = json!(ID);
        row["interruptRunning"] = json!(false);
        let removal = json!({"integrations":[row],"cursor":12,"changes":[
            {"id":11,"kind":"integration_revoked","integrationId":ID,"state":"revoking","integration":row}
        ]});
        let store = PolicyCheckpoint::empty(binding()).unwrap();
        let accepted = store.apply(0, FeedPage::parse(&serde_json::to_vec(&removal).unwrap()).unwrap(), 100).unwrap();
        assert_eq!(accepted.cursor, 12);
        assert_eq!(accepted.integrations[ID].state, "revoking");
        let mut before_marker = accepted.clone();
        before_marker.cursor = 11;
        let page = FeedPage::parse(br#"{"cursor":12,"changes":[]}"#).unwrap();
        let after_marker = before_marker.apply(11, page, 101).unwrap();
        assert_eq!(after_marker.cursor, 12);
        assert_eq!(after_marker.integrations, accepted.integrations);
    }

    #[test]
    fn a_hidden_row_cannot_make_a_full_raw_page_look_caught_up() {
        let mut availability = Availability::from_checkpoint(10, &crate::integration_checkpoint::Accounts {
            complete: true, disabled: vec![],
        });
        let to = 10 + PAGE_LIMIT as u64;
        assert!(may_have_another_page(10, to));
        availability.advance(10, 10, to, &[]).unwrap();
        assert!(!availability.enabled_at(to, OWNER));
        assert!(!may_have_another_page(to, to));
        availability.advance(to, to, to, &[]).unwrap();
        assert!(availability.enabled_at(to, OWNER));
    }

    #[test]
    fn a_read_from_zero_keeps_the_account_view_unless_it_ends_before_the_stored_cursor() {
        let part = |from: u64, to: u64| -> FeedPage {
            let changes: Vec<_> = (from + 1..=to).map(|id| json!({"id":id,"kind":"noop"})).collect();
            let mut part = json!({"changes":changes,"cursor":to});
            if from == 0 { part["integrations"] = json!([]); }
            serde_json::from_value(part).unwrap()
        };
        let mut saved = PolicyCheckpoint::empty(binding()).unwrap();
        saved.cursor = 1495;
        saved.denied = false;
        saved.availability = Some(Availability::from_checkpoint(1495, &crate::integration_checkpoint::Accounts {
            complete: true, disabled: vec![],
        }));

        let mut read = part(0, 500);
        assert!(read.append(part(499, 1000)).is_err());
        read.append(part(500, 1000)).unwrap();
        read.append(part(1000, 1500)).unwrap();
        let mut last = part(1500, 1510);
        last.changes[4] = serde_json::from_value(json!({"id":1505,"kind":"account_disabled","account":OWNER,
            "integrationId":null,"state":null,"reason":"agora_build"})).unwrap();
        read.append(last).unwrap();
        let next = saved.apply(0, read, 100).unwrap();
        assert_eq!(next.cursor, 1510);
        assert_eq!(next.route_account_disabled(Some(OWNER)), Some(true));
        assert_eq!(next.route_account_disabled(None), Some(false));

        let mut restored = part(0, 500);
        restored.append(part(500, 900)).unwrap();
        let next = saved.apply(0, restored, 100).unwrap();
        assert_eq!((next.cursor, next.route_account_disabled(None)), (900, None));

        // The view can be ahead of the stored cursor. It goes too when the feed ends before it.
        saved.cursor = 1000;
        let mut restored = part(0, 500);
        restored.append(part(500, 1000)).unwrap();
        restored.append(part(1000, 1200)).unwrap();
        let next = saved.apply(0, restored, 100).unwrap();
        assert_eq!((next.cursor, next.availability.is_some()), (1200, false));
    }

    #[test]
    fn malformed_and_ambiguous_feed_pages_never_advance_a_checkpoint() {
        let saved = PolicyCheckpoint::empty(binding()).unwrap();
        for value in [
            json!({"changes":[{"id":2,"kind":"x"}],"cursor":1,"integrations":[]}),
            json!({"changes":[{"id":1,"kind":"x"},{"id":1,"kind":"x"}],"cursor":1,"integrations":[]}),
            json!({"changes":[{"id":2,"kind":"x"},{"id":1,"kind":"x"}],"cursor":2,"integrations":[]}),
            json!({"changes":[],"cursor":9_007_199_254_740_992_u64,"integrations":[]}),
            json!({"changes":[],"cursor":0}),
        ] {
            assert!(saved
                .apply(0, serde_json::from_value(value).unwrap(), 100)
                .is_err());
        }
        for origin in [
            "https://station.agora.build.",
            "https://127.0.0.1",
            "https://custom.example:0",
            "https://custom.example:443",
        ] {
            let mut config = binding();
            config.station_origin = origin.into();
            assert!(config.validate().is_err(), "{origin}");
        }
    }

    #[test]
    fn default_station_with_dev_auth_keeps_an_exact_separate_binding() {
        let mut config = binding();
        config.issuer = "https://auth.dev.agora.build".into();
        config.portal_origin = "https://dev.agora.build".into();
        config.station_origin = "https://station.agora.build".into();
        let checkpoint = PolicyCheckpoint::empty(config.clone()).unwrap();
        assert!(checkpoint.denied);
        assert!(checkpoint.integrations.is_empty());
        let key = config.storage_key().unwrap();
        config.station_origin = "https://dev.agora.build".into();
        assert_ne!(key, config.storage_key().unwrap());
        config.station_origin = "https://station.agora.build:8443".into();
        assert_ne!(key, config.storage_key().unwrap());
    }

    #[test]
    fn built_in_and_custom_configuration_never_alias_another_audience() {
        use crate::account_identity::{configured_integration_origin, BUILT_IN_STATION_ORIGIN};
        assert_eq!(
            configured_integration_origin(None, BUILT_IN_STATION_ORIGIN).unwrap(),
            BUILT_IN_STATION_ORIGIN
        );
        assert_eq!(
            configured_integration_origin(Some("https://private.example"), "https://private.example")
                .unwrap(),
            "https://private.example"
        );
        for (origin, audience) in [
            (None, "https://private.example"),
            (None, "https://dev.agora.build"),
            (Some("https://private.example"), BUILT_IN_STATION_ORIGIN),
            (Some(""), BUILT_IN_STATION_ORIGIN),
            (Some("https://private.example/"), "https://private.example"),
            (Some("http://private.example"), "http://private.example"),
        ] {
            assert!(configured_integration_origin(origin, audience).is_err());
        }
    }

    #[test]
    fn built_in_feed_isolates_accounts_and_revokes_only_the_matching_integration() {
        const OTHER_ID: &str = "i-11234567890123456789012345";
        const OTHER_OWNER: &str = "ab11234567890123456789012345";
        let mut config = binding();
        config.station_origin = crate::account_identity::BUILT_IN_STATION_ORIGIN.into();
        let mut first = policy("ready");
        first["id"] = json!(ID);
        let mut other = policy("ready");
        other["id"] = json!(OTHER_ID);
        other["ownerAccount"] = json!(OTHER_OWNER);
        other["r9Svc"] = json!("b".repeat(64));
        let snapshot: FeedPage = serde_json::from_value(json!({
            "changes":[{"id":1,"kind":"checkpoint"}],"cursor":1,"integrations":[first,other]
        }))
        .unwrap();
        let saved = PolicyCheckpoint::empty(config)
            .unwrap()
            .apply(0, snapshot, 100)
            .unwrap();
        assert!(saved.current(ID, OWNER, 100).is_ok());
        assert!(saved.current(OTHER_ID, OTHER_OWNER, 100).is_ok());
        assert!(saved.current(ID, OTHER_OWNER, 100).is_err());
        assert!(saved.current(OTHER_ID, OWNER, 100).is_err());
        let revoked = saved.apply(1, page(2, "revoking"), 102).unwrap();
        assert!(revoked.revoking(ID, OWNER, 102).is_ok());
        assert_eq!(
            revoked.current(OTHER_ID, OTHER_OWNER, 102).unwrap(),
            saved.current(OTHER_ID, OTHER_OWNER, 100).unwrap()
        );
        assert!(revoked.revoking(ID, OTHER_OWNER, 102).is_err());
    }
    #[tokio::test]
    #[ignore]
    async fn postgres_integration_feed_commits_policy_and_cursor_atomically_across_replicas() {
        let db =
            crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
        let store = PolicyStore(db.pool.clone());
        let old = store.load(&binding()).await.unwrap();
        let next = old.apply(0, initial(), 100).unwrap();
        store.commit(&old, &next).await.unwrap();
        let replica = PolicyStore(db.reconnect(2).await);
        assert_eq!(replica.load(&binding()).await.unwrap(), next);
        let left = next
            .apply(
                0,
                {
                    let mut p = page(42, "paused");
                    p.integrations = Some(vec![]);
                    p
                },
                101,
            )
            .unwrap();
        store.commit(&next, &left).await.unwrap();
        let stale = next.apply(0, initial(), 101).unwrap();
        assert!(replica.commit(&next, &stale).await.is_err());
        assert_eq!(replica.load(&binding()).await.unwrap(), left);
        store.deny(&binding()).await.unwrap();
        assert!(replica.load(&binding()).await.unwrap().denied);
        assert!(replica
            .commit(&left, &left.apply(42, page(94, "ready"), 103).unwrap())
            .await
            .is_err());
        let denied = replica.load(&binding()).await.unwrap();
        sqlx::query("ALTER TABLE station_integration_policy ADD CONSTRAINT injected_write_failure CHECK (false) NOT VALID")
            .execute(&db.pool).await.unwrap();
        let right = denied.apply(42, page(93, "revoked"), 102).unwrap();
        assert!(store.commit(&denied, &right).await.is_err());
        assert_eq!(replica.load(&binding()).await.unwrap(), denied);
        replica.0.close().await;
        db.cleanup().await;
    }
}
