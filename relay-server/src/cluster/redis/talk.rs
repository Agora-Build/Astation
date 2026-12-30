//! Talks in Redis: `relay:talk:<who>`, a JSON string that expires soon after the talk.

use async_trait::async_trait;
use redis::Script;

use super::{keys, RedisConn};
use crate::cluster::StoreError;
use crate::remote_api::talk::store::{Talk, TalkStore};

// KEYS[1]; ARGV: what must be there, what comes instead ('' removes it)
const SWAP: &str = r#"
if redis.call('GET', KEYS[1]) ~= ARGV[1] then return 0 end
if ARGV[2] == '' then redis.call('DEL', KEYS[1]) else redis.call('SET', KEYS[1], ARGV[2], 'KEEPTTL') end
return 1
"#;

pub struct RedisTalkStore {
    conn: RedisConn,
    swap: Script,
}

impl RedisTalkStore {
    pub fn new(conn: RedisConn) -> Self {
        Self { conn, swap: Script::new(SWAP) }
    }
}

fn write(talk: &Talk) -> String {
    serde_json::to_string(talk).expect("a talk is plain JSON")
}

fn read(raw: Option<String>) -> Option<Talk> {
    serde_json::from_str(&raw?).ok()
}

#[async_trait]
impl TalkStore for RedisTalkStore {
    async fn get(&self, who: &str) -> Result<Option<Talk>, StoreError> {
        let key = keys::talk(who);
        self.conn.run(|mut c| async move { redis::cmd("GET").arg(&key).query_async(&mut c).await }).await.map(read)
    }

    async fn replace(&self, who: &str, talk: &Talk) -> Result<Option<Talk>, StoreError> {
        let (key, new) = (keys::talk(who), write(talk));
        // Still there when its replica ends it on time.
        let left = (talk.until - chrono::Utc::now().timestamp()).max(0) + 120;
        self.conn
            .run(|mut c| async move { redis::cmd("SET").arg(&key).arg(&new).arg("GET").arg("EX").arg(left).query_async(&mut c).await })
            .await
            .map(read)
    }

    async fn swap(&self, who: &str, was: &Talk, now: Option<&Talk>) -> Result<bool, StoreError> {
        let (key, was, now) = (keys::talk(who), write(was), now.map(write).unwrap_or_default());
        let script = &self.swap;
        self.conn.run(|mut c| async move { script.key(&key).arg(&was).arg(&now).invoke_async(&mut c).await }).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cluster::redis::test_support::{flush, test_url, REDIS_LOCK};
    use crate::cluster::ConnRef;

    #[tokio::test]
    #[ignore]
    async fn redis_a_talk_is_only_changed_by_who_knows_it() {
        let _guard = REDIS_LOCK.lock().await;
        flush().await;
        let conn = RedisConn::connect(&test_url()).await.unwrap();
        let store = RedisTalkStore::new(conn.clone());
        let talk = |id: &str| Talk { id: id.into(), socket: ConnRef::new("c", "r"), voice: None, until: chrono::Utc::now().timestamp() + 600 };
        let (first, second) = (talk("talk-1"), talk("talk-2"));
        assert_eq!(store.get("who").await.unwrap(), None);
        assert_eq!(store.replace("who", &first).await.unwrap(), None);
        assert_eq!(store.replace("who", &second).await.unwrap(), Some(first.clone()));
        assert!(!store.swap("who", &first, None).await.unwrap());

        let joined = Talk { voice: Some("voice".into()), ..second.clone() };
        assert!(store.swap("who", &second, Some(&joined)).await.unwrap());
        assert_eq!(store.get("who").await.unwrap(), Some(joined.clone()));
        let left: i64 = conn.run(|mut c| async move { redis::cmd("TTL").arg(keys::talk("who")).query_async(&mut c).await }).await.unwrap();
        assert!((700..=720).contains(&left), "{left}");
        assert!(store.swap("who", &joined, None).await.unwrap());
        assert!(!store.swap("who", &joined, None).await.unwrap());
        assert_eq!(store.get("who").await.unwrap(), None);
    }
}
