//! The recovery-root lock serializes mailbox positions, quota and device-list
//! changes across Station replicas. Socket delivery independently rechecks the route.
use super::{
    delegated, delegated_recovery::Binding, host_presence::Listed, now, HostBinding, RecoveryStore,
    Root, RouteService,
};
use atem_client::{
    canonical::StrictValue,
    control::{
        relay::{HeadsWithMailbox, MailboxHead},
        Heads, RefusalCode,
    },
    host_mail::{mailbox::*, object_hash, reference::MAX_LIFETIME_MS, HostRef, Quota, Quotas},
    membership::{HostNow, Membership},
    signed::SignedObject,
    Hash32,
};
use serde_json::Value;
use sqlx::{Error, PgConnection};

#[cfg(test)]
#[path = "host_mailbox_tests.rs"]
mod tests;

fn invalid(error: impl std::fmt::Display) -> Error {
    Error::Protocol(error.to_string())
}

pub(crate) enum MailboxResponse {
    RelayOnly(Value),
    Served(Value),
    /// A put's receipt. The relay fills in `online` after the commit: whether
    /// `to` has a link now, on any replica. `wake` names the recipient of an
    /// object that was not held before.
    Stored {
        receipt: MailboxStored,
        to: Listed,
        wake: Option<HostRef>,
    },
}

struct MailboxRoute {
    root: Root,
    log: Membership,
    service: RouteService,
    clock: HostNow,
}

impl MailboxRoute {
    fn heads(&self, origin: &str, mailbox: MailboxHead) -> Result<Value, Error> {
        let raw = delegated::heads(&self.root, origin, &self.log, self.clock.wall_ms)
            .map_err(|_| invalid("delegated heads unavailable"))?;
        HeadsWithMailbox {
            heads: Heads::decode(raw.to_string().as_bytes()).map_err(invalid)?,
            mailbox: Some(mailbox),
            native_mailbox: None,
        }
        .to_json()
        .map_err(invalid)
    }
}

fn put_refused(put: &MailboxPut, code: PutRefusal) -> Result<Value, Error> {
    MailboxPutRefused {
        request_id: put.request_id.clone(),
        id: put.object_id().ok_or_else(|| invalid("mailbox object has no id"))?,
        code,
    }
    .to_json()
    .map_err(invalid)
}

/// `echo`: the link announced `host.native_mail`, so a sync or done refusal
/// names the refused call's mailbox.
pub(crate) fn forbidden(call: &MailboxToStation, echo: bool) -> Result<Value, Error> {
    let code = RefusalCode::Forbidden;
    let frame = match call {
        MailboxToStation::Put(put) => return put_refused(put, PutRefusal::Forbidden),
        MailboxToStation::Sync(sync) => MailboxToHost::SyncRefused {
            code,
            mailbox_id: echo.then(|| sync.mailbox_id.clone()),
        },
        MailboxToStation::Done(done) => MailboxToHost::DoneRefused {
            code,
            mailbox_id: echo.then(|| done.mailbox_id.clone()),
        },
    };
    frame.to_json().map_err(invalid)
}

struct Mailboxes<'a> {
    station: &'a Binding,
    genesis: &'a str,
}

impl Mailboxes<'_> {
    async fn lookup(
        &self,
        db: &mut PgConnection,
        host: &str,
        generation: u64,
    ) -> Result<Option<(String, i64)>, Error> {
        sqlx::query_as("SELECT mailbox_id,head FROM station_host_mailboxes WHERE
            origin=$1 AND genesis_hash=$2 AND recovery_generation=$3 AND host_id=$4 AND host_trust_gen=$5")
            .bind(&self.station.origin).bind(self.genesis).bind(self.station.generation)
            .bind(host).bind(generation as i64).fetch_optional(db).await
    }

    /// Whether the mailbox is the link's host's own, or was at an earlier generation: a host that paired again still
    /// owes that one's dones.
    async fn held(
        &self,
        db: &mut PgConnection,
        link: &HostBinding,
        mailbox: &str,
    ) -> Result<bool, Error> {
        sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM station_host_mailboxes WHERE mailbox_id=$1
            AND origin=$2 AND genesis_hash=$3 AND recovery_generation=$4 AND host_id=$5 AND host_trust_gen<=$6)")
            .bind(mailbox).bind(&self.station.origin).bind(self.genesis).bind(self.station.generation)
            .bind(&link.host).bind(link.host_trust_gen as i64).fetch_one(db).await
    }

    async fn create(
        &self,
        db: &mut PgConnection,
        host: &str,
        generation: u64,
    ) -> Result<(String, i64), Error> {
        sqlx::query_as(
            "INSERT INTO station_host_mailboxes
            (mailbox_id,origin,genesis_hash,recovery_generation,host_id,host_trust_gen)
            VALUES ($1,$2,$3,$4,$5,$6) RETURNING mailbox_id,head",
        )
        .bind(uuid::Uuid::new_v4().to_string())
        .bind(&self.station.origin)
        .bind(self.genesis)
        .bind(self.station.generation)
        .bind(host)
        .bind(generation as i64)
        .fetch_one(db)
        .await
    }

    async fn put(
        &self,
        db: &mut PgConnection,
        link: &HostBinding,
        route: &MailboxRoute,
        put: &MailboxPut,
    ) -> Result<MailboxResponse, Error> {
        let (log, wall_ms) = (&route.log, route.clock.wall_ms);
        let refuse = |code| put_refused(put, code).map(MailboxResponse::Served);
        // The Station keeps no native mailbox, and a host link never carries a native's object.
        if put.native().is_ok() {
            return refuse(PutRefusal::Forbidden);
        }
        let (_, body) = put.mail().map_err(invalid)?;
        let recipient = &body.recipient;
        if body.account_id != log.account_id()
            || body.genesis_hash != log.genesis_hash()
            || body.sender.host_id != link.host
            || !log
                .host(&recipient.host_id)
                .is_some_and(|h| h.host_trust_gen == recipient.host_trust_gen)
        {
            return refuse(PutRefusal::Forbidden);
        }
        if wall_ms >= body.expires_at
            || body.expires_at <= body.created_at
            || body.expires_at - body.created_at > MAX_LIFETIME_MS
        {
            return refuse(PutRefusal::Expired);
        }
        let Some(to) = Listed::of(&route.root.routes, log, &recipient.host_id) else {
            return refuse(PutRefusal::Forbidden);
        };
        let receipt = MailboxStored {
            request_id: put.request_id.clone(),
            id: body.id.clone(),
            online: false,
        };
        let existing = self
            .lookup(db, &recipient.host_id, recipient.host_trust_gen)
            .await?;
        let hash = object_hash(put.object());
        let mailbox = existing.as_ref().map(|(id, _)| id.as_str());
        if let Some(held) = sqlx::query_scalar::<_, Vec<u8>>(
            "SELECT object_hash FROM station_host_mail
            WHERE mailbox_id=$1 AND sender=$2 AND object_id=$3",
        )
        .bind(mailbox)
        .bind(&link.host)
        .bind(&body.id)
        .fetch_optional(&mut *db)
        .await?
        {
            return if held == hash.0 {
                Ok(MailboxResponse::Stored { receipt, to, wake: None })
            } else {
                refuse(PutRefusal::IdReused)
            };
        }
        let size = put.object_bytes().len() as i64;
        let (sent, sent_bytes, received, received_bytes, total, total_bytes): (
            i64,
            i64,
            i64,
            i64,
            i64,
            i64,
        ) = sqlx::query_as(
            "SELECT count(*) FILTER (WHERE m.sender=$4),
                coalesce(sum(m.wire_bytes) FILTER (WHERE m.sender=$4),0),
                count(*) FILTER (WHERE m.mailbox_id=$5),
                coalesce(sum(m.wire_bytes) FILTER (WHERE m.mailbox_id=$5),0),
                count(*), coalesce(sum(m.wire_bytes),0)
                FROM station_host_mail m JOIN station_host_mailboxes b USING (mailbox_id)
                WHERE b.origin=$1 AND b.genesis_hash=$2 AND b.recovery_generation=$3",
        )
        .bind(&self.station.origin)
        .bind(self.genesis)
        .bind(self.station.generation)
        .bind(&link.host)
        .bind(mailbox)
        .fetch_one(&mut *db)
        .await?;
        let limits = Quotas::default();
        if exceeds(limits.sender, sent, sent_bytes, size)
            || exceeds(limits.receiver, received, received_bytes, size)
            || exceeds(limits.account, total, total_bytes, size)
        {
            return refuse(PutRefusal::Quota);
        }
        let (id, head) = match existing {
            Some(row) => row,
            None => {
                self.create(db, &recipient.host_id, recipient.host_trust_gen)
                    .await?
            }
        };
        if head == super::MAX_INTEGER as i64 {
            return refuse(PutRefusal::Quota);
        }
        let position = head + 1;
        sqlx::query(
            "INSERT INTO station_host_mail
            (mailbox_id,position,sender,object_id,object_hash,sealed_object,wire_bytes,expires_at)
            VALUES ($1,$2,$3,$4,$5,$6,$7,$8)",
        )
        .bind(&id)
        .bind(position)
        .bind(&link.host)
        .bind(&body.id)
        .bind(hash.0.as_slice())
        .bind(put.object().to_json())
        .bind(size as i32)
        .bind(body.expires_at as i64)
        .execute(&mut *db)
        .await?;
        sqlx::query("UPDATE station_host_mailboxes SET head=$2 WHERE mailbox_id=$1")
            .bind(id)
            .bind(position)
            .execute(db)
            .await?;
        Ok(MailboxResponse::Stored { receipt, to, wake: Some(body.recipient) })
    }

    async fn page(db: &mut PgConnection, sync: &MailboxSync, head: i64) -> Result<Value, Error> {
        // Read a second position to find the first unserved object, without
        // loading its ciphertext. Every hole before it can be acknowledged.
        let row: Option<(i64, Value, Option<i64>)> = sqlx::query_as(
            "SELECT position,sealed_object,(SELECT min(position) FROM station_host_mail
               WHERE mailbox_id=$1 AND position>m.position)
             FROM station_host_mail m WHERE mailbox_id=$1 AND position>$2 ORDER BY position LIMIT 1")
            .bind(&sync.mailbox_id).bind(sync.after as i64).fetch_optional(db).await?;
        let mut objects = Vec::new();
        let mut through = head;
        if let Some((position, value, next)) = row {
            let bytes = serde_json::to_vec(&value).map_err(invalid)?;
            let strict = StrictValue::parse(&bytes, MAX_SERVED_OBJECT_BYTES)
                .map_err(|_| invalid("invalid stored mailbox object"))?;
            let object = SignedObject::from_strict(&strict).map_err(invalid)?;
            objects.push(MailboxEntry::new(position as u64, &object));
            through = next.map_or(head, |n| n - 1);
        }
        MailboxSyncResult {
            request_id: sync.request_id.clone(),
            mailbox_id: sync.mailbox_id.clone(),
            after: sync.after,
            head: head as u64,
            through: through as u64,
            objects,
        }
        .to_json()
        .map_err(invalid)
    }
}

// The kind inside the seal is private. Reserve 1/16 of each quota for small
// envelopes and results (including cancellations and status acknowledgments).
fn exceeds(limit: Quota, count: i64, used: i64, size: i64) -> bool {
    let reserved = if size > 4096 { limit.objects / 16 } else { 0 };
    count as u64 >= limit.objects - reserved || (used + size) as u64 > limit.bytes - reserved * 4096
}

impl RecoveryStore {
    async fn locked_mailbox_route(
        &self,
        db: &mut PgConnection,
        station: &Binding,
        link: &HostBinding,
    ) -> Result<Option<MailboxRoute>, Error> {
        self.lock_delegated_recovery(db).await?;
        let policy = self.lock_route_policy(db).await?;
        let Some((owner, value)) = Self::locked_root(db, &link.genesis).await? else {
            return Ok(None);
        };
        let root: Root = serde_json::from_value(value).map_err(invalid)?;
        let hash = Hash32::from_hex(&link.genesis).map_err(invalid)?;
        let mut log =
            Membership::from_stored(&root.account, &hash, &root.membership).map_err(invalid)?;
        let clock = now();
        log.advance(&clock);
        if !delegated::current_link(&root, &log, &station.origin, link) {
            return Ok(None);
        }
        let service = Self::route_service(
            db,
            policy.as_ref(),
            &owner,
            &root.account,
            &link.genesis,
            &link.room,
        )
        .await?;
        Ok(Some(MailboxRoute {
            root,
            log,
            service,
            clock,
        }))
    }

    /// A notification can wait in a socket queue after another replica has
    /// advanced or replaced this mailbox. Hold the same root lock as a put
    /// through the write. Refresh advances and discard a superseded history.
    pub(crate) async fn with_current_mailbox_head<T, F, Fut>(
        &self,
        link: &HostBinding,
        head: &MailboxHead,
        write: F,
    ) -> Option<T>
    where
        F: FnOnce(String) -> Fut,
        Fut: std::future::Future<Output = T>,
    {
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            let station = self.active_delegated_binding()?;
            let mut tx = self.pool.as_ref()?.begin().await.ok()?;
            let route = self
                .locked_mailbox_route(&mut tx, station, link)
                .await
                .ok()??;
            if route.service != RouteService::Allowed {
                return None;
            }
            let boxes = Mailboxes {
                station,
                genesis: &link.genesis,
            };
            let (id, position) = boxes
                .lookup(&mut tx, &link.host, link.host_trust_gen)
                .await
                .ok()??;
            let position = u64::try_from(position).ok()?;
            if id != head.mailbox_id || position < head.head {
                return None;
            }
            let current = route
                .heads(
                    &station.origin,
                    MailboxHead {
                        mailbox_id: id,
                        head: position,
                    },
                )
                .ok()?;
            Some(write(current.to_string()).await)
        })
        .await
        .ok()?
    }

    pub(crate) async fn mailbox_transaction(
        &self,
        link: &HostBinding,
        call: Option<&MailboxToStation>,
        echo: bool,
    ) -> Result<Option<MailboxResponse>, Error> {
        let Some(station) = self.active_delegated_binding() else {
            return Ok(None);
        };
        let pool = self
            .pool
            .as_ref()
            .ok_or_else(|| invalid("mailbox requires durable storage"))?;
        let mut tx = pool.begin().await?;
        let Some(route) = self.locked_mailbox_route(&mut tx, station, link).await? else {
            return Ok(None);
        };
        let clock = &route.clock;
        match route.service {
            RouteService::Allowed => {}
            RouteService::LegacyRoomOwner => {
                // An enabled room owner can still use Part I before binding the list.
                let frame = match call {
                    Some(call) => forbidden(call, echo)?,
                    None => {
                        delegated::heads(&route.root, &station.origin, &route.log, clock.wall_ms)
                            .map_err(|_| invalid("delegated heads unavailable"))?
                    }
                };
                return Ok(Some(MailboxResponse::RelayOnly(frame)));
            }
            _ => return Ok(None),
        }
        let boxes = Mailboxes {
            station,
            genesis: &link.genesis,
        };
        sqlx::query("DELETE FROM station_host_mail m USING station_host_mailboxes b
            WHERE m.mailbox_id=b.mailbox_id AND b.origin=$1 AND b.genesis_hash=$2 AND m.expires_at<=$3")
            .bind(&station.origin).bind(&link.genesis).bind(clock.wall_ms as i64).execute(&mut *tx).await?;
        let reply = if let Some(MailboxToStation::Put(put)) = call {
            boxes.put(&mut tx, link, &route, put).await?
        } else {
            let own = boxes
                .lookup(&mut tx, &link.host, link.host_trust_gen)
                .await?;
            let value = match call {
                None => {
                    let (mailbox_id, head) = match own {
                        Some(row) => row,
                        None => {
                            boxes
                                .create(&mut tx, &link.host, link.host_trust_gen)
                                .await?
                        }
                    };
                    route.heads(
                        &station.origin,
                        MailboxHead {
                            mailbox_id,
                            head: head as u64,
                        },
                    )?
                }
                Some(MailboxToStation::Sync(sync))
                    if own.as_ref().is_some_and(|(id, _)| id == &sync.mailbox_id) =>
                {
                    Mailboxes::page(&mut tx, sync, own.unwrap().1).await?
                }
                Some(MailboxToStation::Done(done))
                    if boxes.held(&mut tx, link, &done.mailbox_id).await? =>
                {
                    sqlx::query(
                        "DELETE FROM station_host_mail WHERE mailbox_id=$1 AND position=$2",
                    )
                    .bind(&done.mailbox_id)
                    .bind(done.position as i64)
                    .execute(&mut *tx)
                    .await?;
                    MailboxDoneResult {
                        request_id: done.request_id.clone(),
                        mailbox_id: done.mailbox_id.clone(),
                        position: done.position,
                    }
                    .to_json()
                    .map_err(invalid)?
                }
                Some(call) => forbidden(call, echo)?,
            };
            MailboxResponse::Served(value)
        };
        tx.commit().await?;
        Ok(Some(reply))
    }
}
