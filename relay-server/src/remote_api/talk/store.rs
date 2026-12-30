//! Which socket each account's talk is on, shared by the replicas. Nothing said
//! in the talk or its chat is in here.
use std::{collections::HashMap, sync::Mutex};

use async_trait::async_trait;
use serde::{Deserialize, Serialize};

use crate::cluster::{ConnRef, StoreError};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Talk {
    /// Also its channel at Agora.
    pub id: String,
    pub socket: ConnRef,
    /// Agora's ID for the voice; `None` until it has joined.
    pub voice: Option<String>,
    /// Unix seconds.
    pub until: i64,
}

/// One talk per account. `who` is `Talks::who`, never the account itself.
#[async_trait]
pub trait TalkStore: Send + Sync {
    async fn get(&self, who: &str) -> Result<Option<Talk>, StoreError>;
    /// Returns the talk that was there.
    async fn replace(&self, who: &str, talk: &Talk) -> Result<Option<Talk>, StoreError>;
    /// Only while `was` is still there; `None` removes it.
    async fn swap(&self, who: &str, was: &Talk, now: Option<&Talk>) -> Result<bool, StoreError>;
    /// Adds `more` to the talks started on `day` and returns how many that makes.
    async fn count(&self, who: &str, day: i64, more: i64) -> Result<i64, StoreError>;
}

#[derive(Default)]
pub struct InMemoryTalkStore(Mutex<HashMap<String, Talk>>, Mutex<HashMap<(String, i64), i64>>);

impl InMemoryTalkStore {
    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<String, Talk>> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }
}

#[async_trait]
impl TalkStore for InMemoryTalkStore {
    async fn get(&self, who: &str) -> Result<Option<Talk>, StoreError> {
        Ok(self.lock().get(who).cloned())
    }

    async fn replace(&self, who: &str, talk: &Talk) -> Result<Option<Talk>, StoreError> {
        Ok(self.lock().insert(who.to_owned(), talk.clone()))
    }

    async fn swap(&self, who: &str, was: &Talk, now: Option<&Talk>) -> Result<bool, StoreError> {
        let mut talks = self.lock();
        if talks.get(who) != Some(was) {
            return Ok(false);
        }
        match now {
            Some(now) => talks.insert(who.to_owned(), now.clone()),
            None => talks.remove(who),
        };
        Ok(true)
    }

    async fn count(&self, who: &str, day: i64, more: i64) -> Result<i64, StoreError> {
        let mut counts = self.1.lock().unwrap_or_else(|e| e.into_inner());
        counts.retain(|(_, of), _| *of >= day - 1);
        let count = counts.entry((who.to_owned(), day)).or_default();
        *count += more;
        Ok(*count)
    }
}
