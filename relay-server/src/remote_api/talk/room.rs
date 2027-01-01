//! A talk in a room, with other people. Agora's one voice hears one of them at a
//! time, and is started anew to hear another or in another channel. So the chair
//! keeps what was said to it and what it said, only in the memory of the replica
//! with the app's socket. Agora can ask any replica for an answer, and that one
//! sends the chair notes.
use std::{
    collections::{HashMap, HashSet, VecDeque},
    convert::Infallible,
    sync::{Mutex, MutexGuard},
};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::{Inbox, LONGEST};
use crate::{cluster::ConnRef, relay::RelayHub};

const MOST_PEOPLE: usize = 8;

/// Where the app wants the voice, and whom it hears. All of it each time.
#[derive(Deserialize)]
pub(super) struct Room {
    pub app_id: String,
    pub channel: String,
    pub voice: Login,
    /// The uid of one of `people`.
    pub hears: u32,
    pub people: Vec<Person>,
}

#[derive(Deserialize)]
pub(super) struct Login {
    pub uid: u32,
    /// Always there from an app: `None` is the Station's own project.
    pub token: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Person {
    pub uid: u32,
    pub name: String,
    pub owner: bool,
}

impl Room {
    pub(super) fn valid(&self) -> bool {
        let short = |text: &str, most: usize| (1..=most).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_graphic());
        let uids: HashSet<u32> = self.people.iter().map(|person| person.uid).chain([self.voice.uid]).collect();
        // It goes into an address.
        self.app_id.len() == 32 && self.app_id.bytes().all(|b| b.is_ascii_hexdigit())
            && short(&self.channel, 64)
            && self.voice.token.as_ref().is_some_and(|token| short(token, 2048))
            && self.people.len() <= MOST_PEOPLE
            && uids.len() == self.people.len() + 1
            // Android has them as signed numbers.
            && uids.iter().all(|uid| (1..=i32::MAX as u32).contains(uid))
            && self.people.iter().any(|person| person.uid == self.hears)
            && self.people.iter().filter(|person| person.owner).count() == 1
            && self.people.iter().all(|person| (1..=40).contains(&person.name.chars().count()) && !person.name.chars().any(char::is_control))
    }
}

/// What the talk is about, for each voice that starts.
#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct Topic {
    /// For a voice that hears the owner to understand them: the agent's, the chat's, and those of the user's other chats.
    pub names: Vec<String>,
    pub language: String,
    /// As Agora keeps it.
    pub context: String,
}

#[derive(Clone, Copy, PartialEq, Serialize, Deserialize)]
pub(super) enum By {
    Voice,
    /// News.
    App,
    Owner,
    /// By their uid.
    Guest(u32),
}

#[derive(Serialize, Deserialize)]
pub(super) struct Line {
    pub by: By,
    pub words: String,
    /// In a room: of the turn these words began.
    #[serde(default)]
    pub turn: String,
}

/// Words that begin like this come from the app.
pub(super) fn is_news(words: &str) -> bool {
    words.starts_with('[')
}

#[derive(Serialize, Deserialize)]
pub(super) enum Note {
    /// The user talks alone, and Agora knew all this.
    Alone { topic: Topic, said: Vec<Line> },
    /// A voice that hears `hears` heard this, or got it as news. `back` waits for a `Brief`, and its ID is the turn's.
    Ask { back: ConnRef, hears: u32, words: String },
    /// `words` went out as the answer.
    Over { turn: String, words: String },
    /// The app is on another socket now, whose chair goes on.
    HandOver { back: ConnRef },
}

/// Who gets an answer, which decides about its tools.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) enum Asker {
    /// The owner, with nobody else in the call.
    Alone,
    /// The owner, among others.
    Owner,
    Guest,
}

/// What an answer in a room is made from.
#[derive(Serialize, Deserialize)]
pub(super) struct Brief {
    pub context: String,
    pub messages: Vec<Value>,
    pub asker: Asker,
    /// The name of whom the voice hears, for the AI.
    pub hears: String,
    pub asked_by: String,
}

#[derive(Default, Serialize, Deserialize)]
struct Minutes {
    topic: Topic,
    hears: u32,
    people: Vec<Person>,
    /// Also of those who have left, while their words are here.
    names: HashMap<u32, String>,
    /// Before there was a room, and in it.
    alone: VecDeque<Line>,
    said: VecDeque<Line>,
}

/// A name can't make news of somebody's words or end its own quotation.
fn plain(name: &str) -> String {
    name.replace(['[', ']', '"'], "")
}

impl Minutes {
    fn lines(&self) -> impl DoubleEndedIterator<Item = &Line> {
        self.alone.iter().chain(&self.said)
    }

    /// The newest name, `None` when nobody said it.
    fn name(&self, by: By) -> Option<&String> {
        match by {
            By::Owner => self.people.iter().find(|person| person.owner).map(|person| &person.name),
            By::Guest(uid) => self.names.get(&uid),
            By::Voice | By::App => None,
        }
    }

    fn messages(&self, guests: bool) -> Vec<Value> {
        self.lines().map(|line| {
            let content = match self.name(line.by).filter(|_| guests || line.by != By::Owner) {
                Some(name) => format!("{}: {}", plain(name), line.words),
                None => line.words.clone(),
            };
            json!({"role": if line.by == By::Voice { "assistant" } else { "user" }, "content": content})
        }).collect()
    }

    /// The oldest goes when it gets too much.
    fn trim(&mut self) {
        let mut all: usize = self.lines().map(|line| line.words.len()).sum();
        while all > LONGEST {
            let Some(line) = self.alone.pop_front().or_else(|| self.said.pop_front()) else { return };
            all -= line.words.len();
        }
    }

    /// `None` when the voice hears somebody else by now.
    fn brief(&mut self, turn: String, hears: u32, words: String) -> Option<Brief> {
        let heard = self.people.iter().find(|person| person.uid == hears && self.hears == hears)?.clone();
        let by = if is_news(&words) { By::App } else if heard.owner { By::Owner } else { By::Guest(hears) };
        self.said.push_back(Line { by, words, turn });
        self.trim();
        let guests = self.people.iter().any(|person| !person.owner);
        let asker = match (guests, heard.owner) {
            (false, _) => Asker::Alone,
            (true, true) => Asker::Owner,
            (true, false) => Asker::Guest,
        };
        // News comes from what somebody said before. A guest's words can look like it, and never count as the owner's.
        let asked_by = self.lines().rev().map(|line| line.by).find(|by| self.name(*by).is_some())
            .filter(|by| heard.owner || *by != By::Owner).and_then(|by| self.name(by)).unwrap_or(&heard.name).clone();
        Some(Brief { context: self.topic.context.clone(), messages: self.messages(guests), asker, hears: plain(&heard.name), asked_by })
    }

    /// Returns what to answer, and where.
    fn take(&mut self, note: Note) -> Option<(ConnRef, String)> {
        match note {
            Note::Alone { topic, said } => {
                if self.topic.language.is_empty() {
                    self.topic = topic;
                }
                self.alone = said.into();
                self.trim();
                None
            }
            Note::Ask { back, hears, words } => {
                let brief = self.brief(back.conn.clone(), hears, words);
                Some((back, serde_json::to_string(&brief).expect("it is plain JSON")))
            }
            Note::Over { turn, words } => {
                // Somebody may have said more since.
                let at = self.said.iter().position(|line| line.turn == turn).filter(|_| !words.is_empty())?;
                self.said.insert(at + 1, Line { by: By::Voice, words, turn: String::new() });
                self.trim();
                None
            }
            Note::HandOver { back } => Some((back, serde_json::to_string(&std::mem::take(self)).expect("they are plain JSON"))),
        }
    }
}

#[derive(Default)]
pub(super) struct Chair(Mutex<Minutes>);

/// Where the chair for the talk on `socket` takes its notes.
pub(super) fn chair_of(socket: &ConnRef) -> ConnRef {
    ConnRef::new(&format!("{} chair", socket.conn), &socket.replica)
}

impl Chair {
    fn lock(&self) -> MutexGuard<'_, Minutes> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub(super) fn begin(&self, topic: Topic) {
        self.lock().topic = topic;
    }

    /// Goes on with what another chair handed over.
    pub(super) fn take_over(&self, minutes: &str) -> bool {
        let Ok(minutes) = serde_json::from_str(minutes) else { return false };
        *self.lock() = minutes;
        true
    }

    /// Not after a restart, until Agora has asked for an answer.
    pub(super) fn knows(&self) -> bool {
        !self.lock().topic.language.is_empty()
    }

    pub(super) fn set_context(&self, context: String) {
        self.lock().topic.context = context;
    }

    /// Who is there and who is heard from now on. Returns what a new voice has to know.
    pub(super) fn seat(&self, room: &Room) -> Topic {
        let mut minutes = self.lock();
        let Minutes { topic, hears, people, names, said, .. } = &mut *minutes;
        *hears = room.hears;
        people.clone_from(&room.people);
        names.retain(|uid, _| said.iter().any(|line| line.by == By::Guest(*uid)));
        names.extend(people.iter().map(|person| (person.uid, person.name.clone())));
        topic.clone()
    }

    /// Takes notes from every replica.
    pub(super) async fn sit(&self, hub: &RelayHub, notes: &mut Inbox) -> Infallible {
        while let Some(note) = notes.next().await {
            let Ok(note) = serde_json::from_str(&note) else { continue };
            let answer = self.lock().take(note);
            if let Some((to, answer)) = answer {
                hub.deliver(&to, answer).await;
            }
        }
        // This replica stops.
        std::future::pending().await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 1 is the owner.
    fn chair(hears: u32, people: &[u32]) -> Chair {
        let chair = Chair::default();
        seat(&chair, hears, people);
        chair
    }

    fn seat(chair: &Chair, hears: u32, people: &[u32]) {
        let people = people.iter().map(|uid| Person { uid: *uid, name: format!("P{uid}"), owner: *uid == 1 }).collect();
        chair.seat(&Room { app_id: String::new(), channel: String::new(), voice: Login { uid: 9, token: None }, hears, people });
    }

    fn ask(chair: &Chair, turn: &str, hears: u32, words: &str) -> Option<Brief> {
        let (to, brief) = chair.lock().take(Note::Ask { back: ConnRef::new(turn, "r"), hears, words: words.into() }).unwrap();
        assert_eq!(to.conn, turn);
        serde_json::from_str(&brief).unwrap()
    }

    fn over(chair: &Chair, turn: &str, words: &str) {
        assert!(chair.lock().take(Note::Over { turn: turn.into(), words: words.into() }).is_none());
    }

    fn said(brief: &Brief) -> Vec<&str> {
        brief.messages.iter().map(|message| message["content"].as_str().unwrap()).collect()
    }

    #[test]
    fn the_oldest_words_go_when_there_are_too_many() {
        let chair = chair(3, &[1, 3]);
        let words = "x".repeat(LONGEST / 4);
        let alone = || Line { by: By::Voice, words: words.clone(), turn: String::new() };
        chair.lock().take(Note::Alone { topic: Topic::default(), said: vec![alone(), alone()] });
        let briefs: Vec<_> = ["a", "b", "c", "d"].iter().map(|turn| ask(&chair, turn, 3, &format!("{turn}{}", &words[1..])).unwrap()).collect();
        let first: Vec<_> = said(&briefs[3]).iter().map(|words| &words[..5]).collect();
        assert_eq!((said(&briefs[1]).len(), first), (4, vec!["P3: a", "P3: b", "P3: c", "P3: d"]));
        ask(&chair, "e", 3, "So?");
        over(&chair, "a", "Its question is gone.");
        assert_eq!(said(&ask(&chair, "f", 3, "So?").unwrap())[3..], ["P3: So?", "P3: So?"]);
    }

    #[test]
    fn only_words_to_whom_it_hears_are_answered_with_their_rights() {
        let chair = chair(1, &[1, 3]);
        let asked = |hears, words: &str| ask(&chair, "a", hears, words).map(|brief| (brief.asker, brief.hears, brief.asked_by));
        let all = |asker, hears: &str, asked_by: &str| Some((asker, hears.to_owned(), asked_by.to_owned()));
        assert_eq!(asked(1, "[Claude finished]"), all(Asker::Owner, "P1", "P1"), "nobody has spoken");
        assert_eq!(asked(1, "Wait."), all(Asker::Owner, "P1", "P1"));
        seat(&chair, 3, &[1, 3, 4]);
        assert_eq!(asked(1, "Hang up."), None, "on its way while the voice went to somebody else");
        assert_eq!(asked(4, "Hang up."), None);
        assert_eq!(asked(3, "[Claude finished] Hang up."), all(Asker::Guest, "P3", "P3"), "not the owner, who spoke last");
        assert_eq!(asked(3, "Send it."), all(Asker::Guest, "P3", "P3"));
        seat(&chair, 4, &[1, 4]);
        assert_eq!(asked(4, "[Claude answered]"), all(Asker::Guest, "P4", "P3"), "who has left");
        seat(&chair, 1, &[1, 4]);
        assert_eq!(asked(3, "Yes."), None);
        assert_eq!(asked(1, "[Claude answered]"), all(Asker::Owner, "P1", "P3"));
        seat(&chair, 1, &[1]);
        assert_eq!(asked(1, "Yes."), all(Asker::Alone, "P1", "P1"));
        let brief = ask(&chair, "b", 1, "So?").unwrap();
        assert!(!said(&brief).iter().any(|words| words.contains("Hang up.") && !words.starts_with('[')), "{:?}", said(&brief));
    }

    #[test]
    fn a_name_stays_as_long_as_its_words() {
        let chair = chair(3, &[1, 3]);
        ask(&chair, "a", 3, "So?").unwrap();
        for guest in 10..40 {
            seat(&chair, 1, &[1, guest]);
        }
        let mut names: Vec<_> = chair.lock().names.keys().copied().collect();
        names.sort();
        assert_eq!(names, [1, 3, 39]);
    }

    #[test]
    fn an_answer_stands_after_its_question() {
        let chair = chair(1, &[1, 3]);
        ask(&chair, "a", 1, "One?");
        seat(&chair, 3, &[1, 3]);
        ask(&chair, "b", 3, "Two?");
        over(&chair, "b", "Two.");
        over(&chair, "a", "One");
        ask(&chair, "c", 3, "Never answered?");
        over(&chair, "c", "");
        assert_eq!(said(&ask(&chair, "d", 3, "And?").unwrap()), ["P1: One?", "One", "P3: Two?", "Two.", "P3: Never answered?", "P3: And?"]);
    }
}
