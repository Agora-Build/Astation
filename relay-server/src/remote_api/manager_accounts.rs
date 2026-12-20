//! A device that a signed device list makes a current manager uses the list's data account.
//!
//! The first manager creates the list from its own data account. A device promoted later
//! registered under a data account of its own, so its manager room would not match the list.
//! Registration moves it into the list's data account, and a list update that ends its
//! manager role moves it back. PostgreSQL only, like room ownership.

use super::manager_handoffs::native_manager;
use atem_client::{membership::Membership, Hash32};
use serde_json::Value;
use sqlx::PgConnection;
use std::collections::BTreeSet;

fn log(genesis: &str, account: &str, membership: &Value) -> Option<Membership> {
    let mut log = Membership::from_stored(account, &Hash32::from_hex(genesis).ok()?, membership).ok()?;
    log.advance(&super::now());
    Some(log)
}

/// Lists owned by `owner` whose data account is still in use by the owner's devices and that
/// name `device` a current native manager.
async fn manager_lists(
    connection: &mut PgConnection,
    owner: &str,
    device: &str,
) -> Result<BTreeSet<(String, String)>, sqlx::Error> {
    let roots: Vec<(String, String, Value)> = sqlx::query_as(
        "SELECT r.genesis_hash, r.state->>'account', r.state->'membership' FROM remote_recovery_roots r
         WHERE r.account_subject = $1 AND r.state->>'account' <> $2
           AND EXISTS (SELECT 1 FROM astation_accounts a WHERE a.agora_user = $1
                       AND a.data_account = r.state->>'account')",
    )
    .bind(owner)
    .bind(device)
    .fetch_all(&mut *connection)
    .await?;
    Ok(roots
        .into_iter()
        .filter(|(genesis, account, membership)| {
            log(genesis, account, membership).is_some_and(|log| native_manager(&log, device))
        })
        .map(|(genesis, account, _)| (genesis, account))
        .collect())
}

async fn joined(connection: &mut PgConnection, device: &str) -> Result<Option<(String, String)>, sqlx::Error> {
    let current: Option<String> = sqlx::query_scalar("SELECT data_account FROM astation_accounts WHERE astation_id = $1")
        .bind(device)
        .fetch_optional(&mut *connection)
        .await?;
    // A device in its own data account has not joined a list; skip the newer table.
    if current.as_deref().is_none_or(|account| account == device) {
        return Ok(None);
    }
    sqlx::query_as("SELECT genesis_hash, data_account FROM station_manager_accounts WHERE astation_id = $1")
        .bind(device)
        .fetch_optional(&mut *connection)
        .await
}

/// Locks the lists that can decide `device`'s data account and returns those that name it a
/// manager. Call before locking the device's account row: list updates lock the list first.
pub(crate) async fn lock(
    connection: &mut PgConnection,
    owner: &str,
    device: &str,
) -> Result<BTreeSet<(String, String)>, sqlx::Error> {
    let mut locked: BTreeSet<String> = manager_lists(connection, owner, device).await?.into_iter().map(|(g, _)| g).collect();
    locked.extend(joined(connection, device).await?.map(|(genesis, _)| genesis));
    for genesis in &locked {
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(genesis)
            .execute(&mut *connection)
            .await?;
    }
    // A list that began naming the device after the first read is unlocked; the next
    // registration picks it up.
    let mut lists = manager_lists(connection, owner, device).await?;
    lists.retain(|(genesis, _)| locked.contains(genesis));
    Ok(lists)
}

/// Runs after the device's account row is registered, with the lists from `lock` still held.
pub(crate) async fn follow(
    connection: &mut PgConnection,
    device: &str,
    lists: &BTreeSet<(String, String)>,
) -> Result<(), sqlx::Error> {
    let mut current: String = sqlx::query_scalar("SELECT data_account FROM astation_accounts WHERE astation_id = $1")
        .bind(device)
        .fetch_one(&mut *connection)
        .await?;
    if let Some(list) = joined(connection, device).await? {
        if list.1 == current && lists.contains(&list) {
            return Ok(());
        }
        // A merge or leave moved it, or the list no longer names it a manager.
        if list.1 == current {
            sqlx::query("UPDATE astation_accounts SET data_account = astation_id WHERE astation_id = $1")
                .bind(device)
                .execute(&mut *connection)
                .await?;
            current = device.to_owned();
        }
        sqlx::query("DELETE FROM station_manager_accounts WHERE astation_id = $1")
            .bind(device)
            .execute(&mut *connection)
            .await?;
    }
    let mut candidates = lists.iter();
    let (Some((genesis, account)), None) = (candidates.next(), candidates.next()) else {
        return Ok(());
    };
    if current != device || !own_account_empty(connection, device).await? {
        return Ok(());
    }
    sqlx::query("UPDATE astation_accounts SET data_account = $2 WHERE astation_id = $1")
        .bind(device)
        .bind(account)
        .execute(&mut *connection)
        .await?;
    sqlx::query(
        "INSERT INTO station_manager_accounts (astation_id, genesis_hash, data_account) VALUES ($1, $2, $3)
         ON CONFLICT (astation_id) DO UPDATE SET genesis_hash = EXCLUDED.genesis_hash, data_account = EXCLUDED.data_account",
    )
    .bind(device)
    .bind(genesis)
    .bind(account)
    .execute(&mut *connection)
    .await?;
    Ok(())
}

/// Joining never abandons data: the device's own data account must hold nothing yet.
async fn own_account_empty(connection: &mut PgConnection, device: &str) -> Result<bool, sqlx::Error> {
    sqlx::query_scalar(
        "SELECT NOT EXISTS (SELECT 1 FROM astation_accounts WHERE data_account = $1 AND astation_id <> $1)
            AND NOT EXISTS (SELECT 1 FROM memories WHERE account_id = $1)
            AND NOT EXISTS (SELECT 1 FROM skill_versions WHERE account_id = $1)
            AND NOT EXISTS (SELECT 1 FROM data_account_encryption WHERE data_account = $1)
            AND NOT EXISTS (SELECT 1 FROM remote_recovery_roots WHERE state->>'account' = $1)",
    )
    .bind(device)
    .fetch_one(&mut *connection)
    .await
}

/// Runs in the same transaction as a signed list update. Devices that stop being managers
/// return to their own data account before it commits. A change that does not end a manager
/// role leaves the newer table untouched; `follow` rechecks at every registration.
pub(super) async fn release(
    connection: &mut PgConnection,
    genesis: &str,
    account: &str,
    before: &Value,
    after: &Value,
) -> Result<(), sqlx::Error> {
    let Some(before) = log(genesis, account, before) else { return Ok(()) };
    let after = log(genesis, account, after);
    let lost: Vec<&str> = before
        .members()
        .into_iter()
        .filter(|id| native_manager(&before, id) && !after.as_ref().is_some_and(|log| native_manager(log, id)))
        .collect();
    if lost.is_empty() {
        return Ok(());
    }
    sqlx::query(
        "UPDATE astation_accounts a SET data_account = a.astation_id FROM station_manager_accounts m
         WHERE m.genesis_hash = $1 AND m.astation_id = ANY($2)
           AND a.astation_id = m.astation_id AND a.data_account = m.data_account",
    )
    .bind(genesis)
    .bind(&lost)
    .execute(&mut *connection)
    .await?;
    sqlx::query("DELETE FROM station_manager_accounts WHERE genesis_hash = $1 AND astation_id = ANY($2)")
        .bind(genesis)
        .bind(&lost)
        .execute(&mut *connection)
        .await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::super::{manager_handoffs::tests::{promote, promoted, promoted_at}, Operation, RecoveryStore};
    use crate::account_store::{AccountStore, PgAccountStore};
    use crate::remote_api::push_ingress::tests::Fixture;
    use crate::test_database::TestDatabase;
    use atem_client::membership::{Action, Head, Role};
    use axum::http::StatusCode;

    const LIST: &str = "account-test";

    async fn append(store: &RecoveryStore, f: &Fixture, before: Head) {
        let entry = f.log.entry(f.log.head().seq).unwrap().clone();
        let genesis = f.log.genesis_hash().to_hex();
        let reply = store.perform(&genesis, "alice", Operation::Append { entry, expected: before }).await;
        assert_eq!(reply.0, StatusCode::OK);
    }

    async fn markers(pool: &sqlx::PgPool) -> i64 {
        sqlx::query_scalar("SELECT count(*) FROM station_manager_accounts").fetch_one(pool).await.unwrap()
    }

    #[tokio::test]
    #[ignore]
    async fn postgres_a_promoted_manager_follows_the_signed_list_data_account() {
        let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
        let store = RecoveryStore::postgres(database.pool.clone());
        let accounts = PgAccountStore::new(database.pool.clone());
        accounts.register(LIST, "alice", "Mac", 1).await.unwrap();
        let mut f = promoted();
        promote(&mut f, [Role::View]);
        f.publish_for(&store, "alice").await;

        accounts.register("tablet", "alice", "Phone", 2).await.unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), "tablet", "a view-only member stays separate");

        let before = f.log.head();
        promote(&mut f, [Role::View, Role::Control, Role::Manage]);
        append(&store, &f, before).await;
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), "tablet", "joins only when it registers");
        // Registration waits for the same lock a list update holds.
        let mut update = database.pool.begin().await.unwrap();
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(f.log.genesis_hash().to_hex())
            .execute(&mut *update)
            .await
            .unwrap();
        let waiting = PgAccountStore::new(database.pool.clone());
        let register = tokio::spawn(async move { waiting.register("tablet", "alice", "Phone", 3).await });
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
        assert!(!register.is_finished());
        update.rollback().await.unwrap();
        register.await.unwrap().unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), LIST);
        let (devices, _) = accounts.list_for_astation("tablet").await.unwrap();
        let mut shared: Vec<_> = devices.iter().map(|d| (d.astation_id.as_str(), d.data_account.as_str())).collect();
        shared.sort();
        assert_eq!(shared, [(LIST, LIST), ("tablet", LIST)]);
        accounts.register("tablet", "alice", "Phone", 4).await.unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), LIST, "registering again keeps it");

        let before = f.log.head();
        promote(&mut f, [Role::View]);
        append(&store, &f, before).await;
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), "tablet", "a demotion returns it at once");
        assert_eq!(markers(&database.pool).await, 0);

        let before = f.log.head();
        promote(&mut f, [Role::View, Role::Control, Role::Manage]);
        append(&store, &f, before).await;
        accounts.register("tablet", "alice", "Phone", 5).await.unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), LIST);
        assert_eq!(markers(&database.pool).await, 1);
        database.cleanup().await;
    }

    #[tokio::test]
    #[ignore]
    async fn postgres_a_removed_manager_returns_to_its_own_data_account_and_cannot_rejoin() {
        let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
        let store = RecoveryStore::postgres(database.pool.clone());
        let accounts = PgAccountStore::new(database.pool.clone());
        accounts.register(LIST, "alice", "Mac", 1).await.unwrap();
        let mut f = promoted();
        f.publish_for(&store, "alice").await;
        accounts.register("tablet", "alice", "Phone", 2).await.unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), LIST);

        let before = f.log.head();
        f.append("manager", "phone", Action::Remove { device_id: "tablet".into() });
        append(&store, &f, before).await;
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), "tablet", "a removal returns it at once");
        assert_eq!(markers(&database.pool).await, 0);
        // Its old login registers again, but the list no longer names it a manager.
        accounts.register("tablet", "alice", "Phone", 3).await.unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), "tablet");
        assert_eq!(markers(&database.pool).await, 0);
        database.cleanup().await;
    }

    #[tokio::test]
    #[ignore]
    async fn postgres_a_manager_never_joins_another_users_list_or_abandons_its_own_data() {
        let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
        let store = RecoveryStore::postgres(database.pool.clone());
        let accounts = PgAccountStore::new(database.pool.clone());
        accounts.register(LIST, "alice", "Mac", 1).await.unwrap();
        promoted().publish_for(&store, "alice").await;

        accounts.register("tablet", "bob", "Phone", 2).await.unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), "tablet");
        sqlx::query("DELETE FROM astation_accounts WHERE astation_id = 'tablet'").execute(&database.pool).await.unwrap();

        sqlx::query(
            "INSERT INTO memories (id, account_id, scope, content, content_hash, source_agent, source_machine, created_at)
             VALUES ('m1', 'tablet', 'account', 'kept', 'h', 'agent', 'machine', 1)",
        )
        .execute(&database.pool)
        .await
        .unwrap();
        accounts.register("tablet", "alice", "Phone", 3).await.unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), "tablet");
        sqlx::query("DELETE FROM memories").execute(&database.pool).await.unwrap();
        sqlx::query("INSERT INTO data_account_encryption (data_account, mode, kid, updated_at) VALUES ('tablet', 'disabling', '0123abcd', 1)")
            .execute(&database.pool)
            .await
            .unwrap();
        accounts.register("tablet", "alice", "Phone", 4).await.unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), "tablet");
        sqlx::query("DELETE FROM data_account_encryption").execute(&database.pool).await.unwrap();

        accounts.register("tablet", "alice", "Phone", 5).await.unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), LIST);
        assert_eq!(markers(&database.pool).await, 1);
        database.cleanup().await;
    }

    #[tokio::test]
    #[ignore]
    async fn postgres_a_manager_named_by_two_lists_stays_on_its_own_data_account() {
        let database = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 4).await;
        let store = RecoveryStore::postgres(database.pool.clone());
        let accounts = PgAccountStore::new(database.pool.clone());
        accounts.register(LIST, "alice", "Mac", 1).await.unwrap();
        let (first, second) = (promoted(), promoted_at(1_700_000_001_000));
        assert_ne!(first.log.genesis_hash(), second.log.genesis_hash());
        first.publish_for(&store, "alice").await;
        second.publish_for(&store, "alice").await;
        accounts.register("tablet", "alice", "Phone", 2).await.unwrap();
        assert_eq!(accounts.resolve_data_account("tablet").await.unwrap(), "tablet");
        assert_eq!(markers(&database.pool).await, 0);
        database.cleanup().await;
    }
}
