//! Delivery for accepted outcome hints. Only a membership-bound destination
//! source may supply a provider address. The relay-identity token store
//! deliberately does not implement this interface.
use crate::{
    push_delivery::{PushDelivery, PushDeliveryResult, PushNotice},
    push_tokens::RegisteredPushToken,
    remote_api::recovery,
};
use atem_client::{
    keys::enc_kid,
    membership::Membership,
    push::{self, AlertHint, AlertKey, RecipientInfo, Stage, Verifier},
    Hash32, SignedObject,
};
use serde_json::Value;
use sqlx::{FromRow, PgConnection, PgExecutor, PgPool};

pub(crate) struct Destination {
    pub token: RegisteredPushToken,
    pub availability: RecipientInfo,
}

#[async_trait::async_trait]
pub(crate) trait OutcomeDestinations: Sync {
    /// Return the current proven native registration for this owner, list,
    /// device and encryption key, together with current presence/preferences.
    /// Hold the registration stable until the supplied transaction ends.
    async fn current(
        &self,
        db: &mut PgConnection,
        owner: &str,
        key: &AlertKey,
        device: &str,
        encryption_key_id: &str,
    ) -> Result<Option<Destination>, sqlx::Error>;

    /// Remove only the rejected registration generation in the same
    /// transaction as its stage settlement.
    async fn invalidate(
        &self,
        db: &mut PgConnection,
        owner: &str,
        key: &AlertKey,
        token: &RegisteredPushToken,
    ) -> Result<(), sqlx::Error>;
}

const PAGE_SIZE: usize = 32;

#[derive(Clone, FromRow)]
pub(crate) struct Candidate {
    genesis_hash: String,
    receipt_hash: Vec<u8>,
}

/// The caller advances its cursor after each page and starts at the beginning
/// again on the next sweep. Settled and unregistered recipients cannot starve
/// later alerts.
async fn page(pool: &PgPool, after: Option<&Candidate>) -> Result<Vec<Candidate>, sqlx::Error> {
    let (genesis, receipt) = after
        .map(|c| (c.genesis_hash.as_str(), c.receipt_hash.as_slice()))
        .unwrap_or(("", &[]));
    sqlx::query_as(
        "SELECT genesis_hash, receipt_hash FROM station_outcome_push_outbox
        WHERE (genesis_hash, receipt_hash) > ($1, $2)
          AND expires_at_ms > floor(extract(epoch FROM clock_timestamp()) * 1000)
        ORDER BY genesis_hash, receipt_hash LIMIT $3",
    )
    .bind(genesis)
    .bind(receipt)
    .bind(PAGE_SIZE as i64)
    .fetch_all(pool)
    .await
}

#[derive(FromRow)]
struct StoredAlert {
    owner: String,
    account: String,
    membership: Value,
    object: Value,
    receipt: Value,
    received_at: i64,
    created_at_ms: i64,
    expires_at_ms: i64,
}

struct CurrentAlert {
    room: String,
    owner: String,
    hint: AlertHint,
}

impl StoredAlert {
    fn verify(self, candidate: &Candidate) -> Option<CurrentAlert> {
        let genesis = Hash32::from_hex(&candidate.genesis_hash).ok()?;
        let mut log = Membership::from_stored(&self.account, &genesis, &self.membership).ok()?;
        log.advance(&recovery::now());
        if log.frozen().is_some() {
            return None;
        }
        let object = SignedObject::parse(self.object.to_string().as_bytes()).ok()?;
        // First-receipt skew is checked at the original receipt time. Validate
        // the signature and recipient against today's membership and keys.
        let hint = AlertHint::verify(
            &object,
            &log,
            self.received_at.try_into().ok()?,
            Verifier::Relay,
        )
        .ok()?;
        if hint.identity().to_ack() != self.receipt
            || i64::try_from(hint.created_at()).ok()? != self.created_at_ms
            || i64::try_from(hint.expires_at()).ok()? != self.expires_at_ms
            || hint.check_sealed().is_err()
        {
            return None;
        }
        let (_, key) = push::recipients(&log)
            .into_iter()
            .find(|(device, _)| device == hint.device_id())?;
        let room = super::host_room(&log, &hint.key().host_id)?.to_owned();
        (enc_kid(&key).ok()? == hint.enc_kid()).then_some(CurrentAlert {
            room,
            owner: self.owner,
            hint,
        })
    }
}

async fn current_alert<'e>(
    db: impl PgExecutor<'e>,
    candidate: &Candidate,
    attempt: Option<&str>,
) -> Result<Option<CurrentAlert>, sqlx::Error> {
    let row = sqlx::query_as::<_, StoredAlert>("SELECT r.account_subject AS owner,
        r.state->>'account' AS account, r.state->'membership' AS membership, e->'object' AS object,
        q.receipt, (e->>'received_at')::bigint AS received_at, q.created_at_ms, q.expires_at_ms
        FROM station_outcome_push_outbox q JOIN remote_recovery_roots r USING (genesis_hash)
        CROSS JOIN LATERAL jsonb_array_elements(r.state#>'{push,events}') e
        WHERE q.genesis_hash=$1 AND q.receipt_hash=$2 AND e->'ack'=q.receipt
          AND e @> '{\"accepted\":true,\"code\":\"accepted\",\"ack\":{\"kind\":\"outcome_unknown\"}}'
          AND ($3::text IS NULL OR EXISTS (
            SELECT 1 FROM station_outcome_push_stages s
            WHERE s.genesis_hash=q.genesis_hash AND s.receipt_hash=q.receipt_hash
              AND s.attempt=$3::text::uuid AND s.state='leased' AND s.available_at>clock_timestamp()))
        FOR SHARE OF r NOWAIT")
        .bind(&candidate.genesis_hash).bind(&candidate.receipt_hash).bind(attempt).fetch_optional(db).await?;
    Ok(row.and_then(|r| r.verify(candidate)))
}

fn stage_name(stage: Stage) -> Option<&'static str> {
    match stage {
        Stage::InApp => None,
        Stage::DesktopOs => Some("desktop_os"),
        Stage::MobileImmediate => Some("mobile_immediate"),
        Stage::Mobile => Some("mobile"),
    }
}

struct Claim {
    stage: Stage,
    attempt: String,
}

async fn claim_due(
    pool: &PgPool,
    candidate: &Candidate,
    hint: &AlertHint,
    destination: &Destination,
) -> Result<Option<Claim>, sqlx::Error> {
    let cutoff = push::guard(hint.expires_at()) as i64;
    for (stage, due) in push::stages(hint.created_at(), destination.availability) {
        let Some(name) = stage_name(stage) else {
            continue;
        };
        if due >= cutoff as u64 {
            continue;
        }
        let attempt = uuid::Uuid::new_v4().to_string();
        let write = sqlx::query("INSERT INTO station_outcome_push_stages AS s
            (genesis_hash, receipt_hash, stage, destination_generation, attempt, state, available_at)
            SELECT q.genesis_hash, q.receipt_hash, $3, $4, $5::text::uuid, 'leased',
                clock_timestamp() + interval '45 seconds' FROM station_outcome_push_outbox q
            WHERE q.genesis_hash=$1 AND q.receipt_hash=$2 AND q.receipt=$8
              AND floor(extract(epoch FROM clock_timestamp())*1000) >= $6::bigint
              AND floor(extract(epoch FROM clock_timestamp())*1000) < $7::bigint
            ON CONFLICT (genesis_hash,receipt_hash,stage) DO UPDATE
            SET attempt=excluded.attempt, destination_generation=excluded.destination_generation,
                state='leased', available_at=clock_timestamp() + interval '45 seconds'
            WHERE ((s.state IN ('leased','retry') AND s.available_at<=clock_timestamp())
                OR (s.state='rejected' AND s.destination_generation<>excluded.destination_generation))
              AND floor(extract(epoch FROM clock_timestamp())*1000) < $7::bigint")
            .bind(&candidate.genesis_hash).bind(&candidate.receipt_hash).bind(name)
            .bind(&destination.token.generation).bind(&attempt).bind(due as i64).bind(cutoff)
            .bind(hint.identity().to_ack()).execute(pool).await?;
        if write.rows_affected() == 1 {
            return Ok(Some(Claim { stage, attempt }));
        }
    }
    Ok(None)
}

async fn settle<'e>(
    db: impl PgExecutor<'e>,
    candidate: &Candidate,
    claim: &Claim,
    generation: &str,
    result: PushDeliveryResult,
) -> Result<bool, sqlx::Error> {
    let state = match result {
        PushDeliveryResult::Sent => "sent",
        PushDeliveryResult::InvalidToken | PushDeliveryResult::Rejected => "rejected",
        // The database and the signed guard control future eligibility, even
        // when one replica's provider clock is ahead of its peers.
        PushDeliveryResult::Retry | PushDeliveryResult::Disabled | PushDeliveryResult::Expired => {
            "retry"
        }
    };
    let write = sqlx::query(
        "UPDATE station_outcome_push_stages SET state=$5,
        available_at=clock_timestamp() + interval '5 seconds'
        WHERE genesis_hash=$1 AND receipt_hash=$2 AND attempt=$3::text::uuid
          AND destination_generation=$4 AND state='leased' AND available_at>clock_timestamp()",
    )
    .bind(&candidate.genesis_hash)
    .bind(&candidate.receipt_hash)
    .bind(&claim.attempt)
    .bind(generation)
    .bind(state)
    .execute(db)
    .await?;
    Ok(write.rows_affected() == 1)
}

async fn authorized_alert(
    store: &recovery::RecoveryStore,
    db: &mut PgConnection,
    candidate: &Candidate,
    attempt: Option<&str>,
) -> Result<Option<CurrentAlert>, sqlx::Error> {
    store.lock_delegated_recovery(db).await?;
    let policy = store.lock_route_policy(db).await?;
    let Some(alert) = current_alert(&mut *db, candidate, attempt).await? else {
        return Ok(None);
    };
    let key = alert.hint.key();
    let allowed = store
        .allows_outcome_delivery(
            db,
            policy.as_ref(),
            &alert.owner,
            &key.account_id,
            &key.genesis_hash,
            &alert.room,
        )
        .await?;
    Ok(allowed.then_some(alert))
}

async fn still_current(
    store: &recovery::RecoveryStore,
    db: &mut PgConnection,
    candidate: &Candidate,
    claim: &Claim,
    original: &CurrentAlert,
    token: &RegisteredPushToken,
    destinations: &impl OutcomeDestinations,
) -> Result<bool, sqlx::Error> {
    let Some(alert) = authorized_alert(store, db, candidate, Some(&claim.attempt)).await? else {
        return Ok(false);
    };
    let hint = &alert.hint;
    if alert.owner != original.owner || hint.object().to_json() != original.hint.object().to_json()
    {
        return Ok(false);
    }
    let Some(current) = destinations
        .current(
            db,
            &alert.owner,
            hint.key(),
            hint.device_id(),
            hint.enc_kid(),
        )
        .await?
    else {
        return Ok(false);
    };
    if current.token.device_id != token.device_id
        || current.token.generation != token.generation
        || current.token.registration.platform != token.registration.platform
        || current.token.registration.token != token.registration.token
    {
        return Ok(false);
    }
    let Some((_, due)) = push::stages(hint.created_at(), current.availability)
        .into_iter()
        .find(|(stage, _)| *stage == claim.stage)
    else {
        return Ok(false);
    };
    if !push::send_now(
        claim.stage,
        due,
        recovery::now().wall_ms,
        hint.expires_at(),
        false,
        false,
    ) {
        return Ok(false);
    }
    // Renew only the current attempt after OAuth. The stage row and recovery
    // fence stay locked through the bounded HTTP send and its settlement.
    let renewed = sqlx::query("UPDATE station_outcome_push_stages SET available_at=clock_timestamp()+interval '45 seconds'
        WHERE genesis_hash=$1 AND receipt_hash=$2 AND attempt=$3::text::uuid AND destination_generation=$4
          AND state='leased' AND available_at>clock_timestamp()
          AND floor(extract(epoch FROM clock_timestamp())*1000) >= $5::bigint
          AND floor(extract(epoch FROM clock_timestamp())*1000) < $6::bigint")
        .bind(&candidate.genesis_hash).bind(&candidate.receipt_hash).bind(&claim.attempt)
        .bind(&token.generation).bind(due as i64).bind(push::guard(hint.expires_at()) as i64)
        .execute(db).await?;
    Ok(renewed.rows_affected() == 1)
}

/// Attempt one SDK stage. A crash after provider acceptance may repeat the
/// same collapse identity. The legacy registration store cannot start this path.
async fn dispatch_one(
    store: &recovery::RecoveryStore,
    pool: &PgPool,
    candidate: &Candidate,
    destinations: &impl OutcomeDestinations,
    delivery: &PushDelivery,
) -> Result<(), sqlx::Error> {
    let mut check = pool.begin().await?;
    let Some(alert) = authorized_alert(store, &mut check, candidate, None).await? else {
        return Ok(());
    };
    let hint = &alert.hint;
    let Some(destination) = destinations
        .current(
            &mut check,
            &alert.owner,
            hint.key(),
            hint.device_id(),
            hint.enc_kid(),
        )
        .await?
    else {
        return Ok(());
    };
    check.commit().await?;
    if destination.token.device_id != hint.device_id() || destination.token.generation.is_empty() {
        return Ok(());
    }
    let Some(claim) = claim_due(pool, candidate, hint, &destination).await? else {
        return Ok(());
    };
    let notice = PushNotice::Outcome(hint.clone());
    let token = &destination.token;
    let prepared = match delivery
        .prepare(token, &notice, chrono::Utc::now().timestamp())
        .await
    {
        Ok(request) => request,
        Err(result) => {
            settle(pool, candidate, &claim, &token.generation, result).await?;
            return Ok(());
        }
    };
    let mut tx = pool.begin().await?;
    let result = if still_current(
        store,
        &mut tx,
        candidate,
        &claim,
        &alert,
        token,
        destinations,
    )
    .await?
    {
        delivery
            .deliver(prepared, chrono::Utc::now().timestamp())
            .await
    } else {
        PushDeliveryResult::Retry
    };
    let invalid_token = result == PushDeliveryResult::InvalidToken;
    if settle(&mut *tx, candidate, &claim, &token.generation, result).await? && invalid_token {
        destinations
            .invalidate(&mut tx, &alert.owner, hint.key(), token)
            .await?;
    }
    tx.commit().await
}

/// Process a bounded page using the caller's membership-bound registration
/// source. A missing cursor starts a sweep; the end of a sweep returns None.
pub(crate) async fn dispatch_page(
    store: &recovery::RecoveryStore,
    after: Option<&Candidate>,
    destinations: &impl OutcomeDestinations,
    delivery: &PushDelivery,
) -> Result<Option<Candidate>, sqlx::Error> {
    if !store.delegated_enabled() {
        return Ok(None);
    }
    let Some(pool) = store.pool() else {
        return Ok(None);
    };
    let mut candidates = page(&pool, after).await?;
    let mut failed = 0;
    for candidate in &candidates {
        if dispatch_one(store, &pool, candidate, destinations, delivery)
            .await
            .is_err()
        {
            failed += 1;
        }
    }
    if failed != 0 {
        tracing::warn!(
            failed,
            "outcome notification candidates will retry on the next sweep"
        );
    }
    Ok(if candidates.len() == PAGE_SIZE {
        candidates.pop()
    } else {
        None
    })
}

#[cfg(test)]
mod tests;
