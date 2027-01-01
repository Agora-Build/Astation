//! Which socket each account's talk is on and what ends its voices, shared by the
//! replicas. Nothing said in the talk or its chat is in here, and nobody's name.
use std::{collections::HashMap, sync::Mutex};

use async_trait::async_trait;
use serde::{Deserialize, Serialize};

use crate::cluster::{ConnRef, StoreError};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Talk {
    /// Also its channel at Agora while the user talks alone.
    pub id: String,
    pub socket: ConnRef,
    /// `None` until a voice has joined.
    pub place: Option<Place>,
    /// Unix seconds.
    pub until: i64,
}

impl Talk {
    /// In a channel of the Station's own, not in a room.
    pub fn alone(&self) -> bool {
        self.place.as_ref().is_some_and(|place| place.channel == self.id)
    }

    pub fn voices(&self) -> &[Voice] {
        self.place.as_ref().map(|place| &place.voices[..]).unwrap_or_default()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Place {
    pub app_id: String,
    pub channel: String,
    pub voices: Vec<Voice>,
}

/// One of Agora's voices. It hears one person.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Voice {
    pub uid: u32,
    /// That person's uid.
    pub hears: u32,
    /// Agora's ID for it.
    pub id: String,
    /// Signs the requests about it. The Station makes its own only in its own
    /// project, where this is `None`: a room's certificate never comes here.
    pub token: Option<String>,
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
