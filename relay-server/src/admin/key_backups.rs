//! `admin key-backups`: each device list's newest committed `k_backup` beside
//! the Station's stored encryption mode and kid for its account. K rotation
//! v2 hosts stop syncing until a manager signs a state for `kids[0]`, so a
//! list with no `k_backup`, or whose stored kid isn't `kids[0]`, is flagged.
//! Only reads.

use atem_client::{membership::Membership, Hash32};
use serde_json::Value;
use sqlx::PgPool;

const PAGE_SIZE: i64 = 256;

/// Genesis, account, membership, and the replica's mode and kid.
type Stored = (String, Option<String>, Option<Value>, Option<String>, Option<String>);

pub(super) const HEADER: &str = "genesis_hash\taccount\thead_seq\tk_backup_kids\treplica\tflags";

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Row {
    pub genesis: String,
    pub account: String,
    /// None when the stored list doesn't load.
    pub head: Option<u64>,
    pub kids: Option<Vec<String>>,
    /// `data_account_encryption`'s mode and kid; None is `off`.
    pub replica: Option<(String, String)>,
}

impl Row {
    pub(super) fn new(genesis: &str, account: &str, membership: &Value, replica: Option<(String, String)>) -> Self {
        let log = Hash32::from_hex(genesis)
            .ok()
            .and_then(|hash| Membership::from_stored(account, &hash, membership).ok());
        Row {
            genesis: genesis.into(),
            account: account.into(),
            head: log.as_ref().map(|log| log.head().seq),
            kids: log.as_ref().and_then(|log| log.k_backup()).map(|backup| backup.kids.clone()),
            replica,
        }
    }

    pub(super) fn flags(&self) -> Vec<&'static str> {
        if self.head.is_none() {
            return vec!["list unreadable"];
        }
        let Some(kids) = &self.kids else {
            return vec!["no k_backup"];
        };
        let stored = self.replica.as_ref().map(|(_, kid)| kid);
        if kids.first() != stored {
            return vec!["replica kid is not kids[0]"];
        }
        Vec::new()
    }

    pub(super) fn line(&self) -> String {
        let flags = self.flags();
        [
            self.genesis.clone(),
            self.account.escape_debug().to_string(),
            self.head.map_or_else(|| "-".into(), |seq| seq.to_string()),
            self.kids.as_ref().map_or_else(|| "none".into(), |kids| kids.join(",")),
            self.replica.as_ref().map_or_else(|| "off".into(), |(mode, kid)| format!("{mode}/{kid}")),
            if flags.is_empty() { "-".into() } else { flags.join("; ") },
        ]
        .join("\t")
    }
}

pub(super) fn summary(rows: usize, flagged: usize) -> String {
    format!("{rows} device lists, {flagged} flagged")
}

/// One read-only snapshot, paged by genesis hash.
pub(super) async fn report(pool: &PgPool, mut out: impl FnMut(&str)) -> Result<(), sqlx::Error> {
    let mut tx = pool.begin().await?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY").execute(&mut *tx).await?;
    sqlx::query("SET LOCAL statement_timeout = '30s'").execute(&mut *tx).await?;
    out(HEADER);
    let (mut after, mut rows, mut flagged) = (String::new(), 0, 0);
    loop {
        let page: Vec<Stored> = sqlx::query_as(
            "SELECT r.genesis_hash, r.state->>'account', r.state->'membership', e.mode, e.kid
             FROM remote_recovery_roots r
             LEFT JOIN data_account_encryption e ON e.data_account = r.state->>'account'
             WHERE r.genesis_hash COLLATE \"C\" > $1
             ORDER BY r.genesis_hash COLLATE \"C\" LIMIT $2",
        )
        .bind(&after)
        .bind(PAGE_SIZE)
        .fetch_all(&mut *tx)
        .await?;
        let Some(last) = page.last().map(|row| row.0.clone()) else { break };
        for (genesis, account, membership, mode, kid) in page {
            let replica = mode.zip(kid);
            let row = Row::new(&genesis, &account.unwrap_or_default(), &membership.unwrap_or(Value::Null), replica);
            rows += 1;
            flagged += usize::from(!row.flags().is_empty());
            out(&row.line());
        }
        after = last;
    }
    tx.rollback().await?;
    out(&summary(rows, flagged));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::remote_api::push_ingress::tests::Fixture;
    use atem_client::{
        membership::{Action, KBackupRecord},
        KeyId, KeyProvider,
    };

    const KID: &str = "7a3c9e10";

    fn backed_up(kids: &[&str]) -> Fixture {
        let mut f = Fixture::new(1_700_000_000_000);
        let recovery_key = f.keys.public_key(&KeyId::new("recovery")).unwrap();
        f.append("manager", "phone", Action::KBackup(KBackupRecord {
            blob_version: 1,
            kids: kids.iter().map(|kid| kid.to_string()).collect(),
            recovery_key,
            backup_hash: Hash32([1; 32]),
        }));
        f
    }

    fn row(f: &Fixture, replica: Option<(&str, &str)>) -> Row {
        let replica = replica.map(|(mode, kid)| (mode.to_string(), kid.to_string()));
        Row::new(&f.log.genesis_hash().to_hex(), f.log.account_id(), &f.log.to_stored(), replica)
    }

    #[test]
    fn a_list_whose_replica_kid_is_kids_0_is_not_flagged() {
        let f = backed_up(&[KID, "0123abcd"]);
        let row = row(&f, Some(("on", KID)));
        assert_eq!((row.head, row.kids.clone()), (Some(3), Some(vec![KID.to_string(), "0123abcd".into()])));
        assert!(row.flags().is_empty());
        let genesis = f.log.genesis_hash().to_hex();
        assert_eq!(row.line(), format!("{genesis}\taccount-test\t3\t7a3c9e10,0123abcd\ton/7a3c9e10\t-"));
        assert_eq!(HEADER.split('\t').count(), row.line().split('\t').count());
    }

    #[test]
    fn lists_without_a_k_backup_or_with_another_replica_kid_are_flagged() {
        let bare = Fixture::new(1_700_000_000_000);
        let none = row(&bare, None);
        assert_eq!((none.head, none.kids.as_ref()), (Some(2), None));
        assert_eq!(none.flags(), vec!["no k_backup"]);
        assert!(none.line().ends_with("\t2\tnone\toff\tno k_backup"));
        // An encrypted account without a k_backup is flagged the same way.
        assert_eq!(row(&bare, Some(("on", KID))).flags(), vec!["no k_backup"]);

        let rotated = backed_up(&["0123abcd", KID]);
        let behind = row(&rotated, Some(("enabling", KID)));
        assert_eq!(behind.flags(), vec!["replica kid is not kids[0]"]);
        assert!(behind.line().ends_with("\t0123abcd,7a3c9e10\tenabling/7a3c9e10\treplica kid is not kids[0]"));
        assert_eq!(row(&rotated, None).flags(), vec!["replica kid is not kids[0]"]);
    }

    #[test]
    fn an_unreadable_list_is_flagged_and_control_characters_are_escaped() {
        let f = backed_up(&[KID]);
        let other = Row::new(&f.log.genesis_hash().to_hex(), "other\taccount", &f.log.to_stored(), None);
        assert_eq!((other.head, other.flags()), (None, vec!["list unreadable"]));
        assert!(other.line().contains("\tother\\taccount\t-\tnone\toff\tlist unreadable"));
        assert_eq!(Row::new("not-a-hash", "account-test", &Value::Null, None).flags(), vec!["list unreadable"]);
        assert_eq!(summary(3, 1), "3 device lists, 1 flagged");
    }

    #[tokio::test]
    #[ignore = "requires a local isolated Postgres test database"]
    async fn postgres_key_backups_reads_every_root_beside_its_replica_without_writing() {
        let db = crate::test_database::TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 2).await;
        let store = crate::remote_api::recovery::RecoveryStore::postgres(db.pool.clone());
        let f = backed_up(&[KID]);
        f.publish(&store).await;
        sqlx::query("INSERT INTO data_account_encryption (data_account, mode, kid, updated_at) VALUES ($1, 'on', $2, 1)")
            .bind(f.log.account_id())
            .bind(KID)
            .execute(&db.pool)
            .await
            .unwrap();
        let before: Value = sqlx::query_scalar("SELECT state FROM remote_recovery_roots").fetch_one(&db.pool).await.unwrap();
        let mut lines = Vec::new();
        report(&db.pool, |line| lines.push(line.to_string())).await.unwrap();
        let genesis = f.log.genesis_hash().to_hex();
        assert_eq!(lines, vec![
            HEADER.to_string(),
            format!("{genesis}\taccount-test\t3\t7a3c9e10\ton/7a3c9e10\t-"),
            summary(1, 0),
        ]);
        let after: Value = sqlx::query_scalar("SELECT state FROM remote_recovery_roots").fetch_one(&db.pool).await.unwrap();
        assert_eq!(before, after);
        db.cleanup().await;
    }
}
