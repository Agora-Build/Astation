//! Several people in a talk. One of Agora's voices hears one person, so each has
//! a voice of their own, and the chair makes one of them all: it keeps what was
//! said and gives them the floor one after the other. The chair is only in the
//! memory of the replica with the app's socket. Agora can ask any replica for an
//! answer, and that one sends the chair notes.
use std::{
    collections::{HashSet, VecDeque},
    convert::Infallible,
    sync::{Mutex, MutexGuard},
    time::Duration,
};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::{store::Voice, Inbox, LONGEST};
use crate::{cluster::ConnRef, relay::RelayHub};

const MOST_PEOPLE: usize = 8;
/// Milliseconds a question waits for another voice to finish before it is stopped.
const LONGEST_WAIT: i64 = 20_000;
/// What the owner goes by until a room says their name.
pub(super) const OWNER: &str = "Owner";

/// Where the app wants the voices, and for whom. The whole list each time.
#[derive(Deserialize)]
pub(super) struct Room {
    pub app_id: String,
    pub channel: String,
    pub people: Vec<Person>,
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Person {
    /// Of the voice that hears them.
    pub uid: u32,
    /// Their own.
    pub hears: u32,
    pub name: String,
    pub owner: bool,
    /// The voice's. Always there from an app: `None` is the Station's own project.
    #[serde(skip_serializing)]
    pub token: Option<String>,
}

impl Person {
    pub(super) fn heard_by(&self, voice: &Voice) -> bool {
        (self.uid, self.hears) == (voice.uid, voice.hears)
    }
}

impl Room {
    pub(super) fn valid(&self) -> bool {
        let short = |text: &str, most: usize| (1..=most).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_graphic());
        let uids: HashSet<u32> = self.people.iter().flat_map(|person| [person.uid, person.hears]).collect();
        // It goes into an address.
        self.app_id.len() == 32 && self.app_id.bytes().all(|b| b.is_ascii_hexdigit())
            && short(&self.channel, 64)
            && self.people.len() <= MOST_PEOPLE
            && uids.len() == 2 * self.people.len()
            // Android has them as signed numbers.
            && uids.iter().all(|uid| (1..=i32::MAX as u32).contains(uid))
            && self.people.iter().filter(|person| person.owner).count() <= 1
            && self.people.iter().all(|person| {
                (1..=40).contains(&person.name.chars().count()) && !person.name.chars().any(char::is_control)
                    && person.token.as_ref().is_some_and(|token| short(token, 2048))
            })
    }
}

/// What the talk is about. Whoever has the socket knows it, for the voices that come later.
#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct Topic {
    /// For the owner's voice to understand them: the agent's, the chat's, and those of the user's other chats.
    pub names: Vec<String>,
    pub language: String,
    /// As Agora keeps it.
    pub context: String,
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) enum By {
    Voice,
    /// News.
    App,
    /// `uid` is their voice's, or 0 when it was in another channel.
    Person { uid: u32, owner: bool, name: String },
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Line {
    pub by: By,
    pub words: String,
}

/// One person's words, or news, until the answer to them is over.
#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Turn {
    pub id: String,
    /// Where it waits for the floor.
    pub back: ConnRef,
    pub uid: u32,
    pub name: String,
    pub words: String,
    /// When it came and when it got the floor, in the chair's milliseconds.
    #[serde(default)]
    pub at: i64,
    #[serde(default)]
    pub since: Option<i64>,
}

/// Words that begin like this come from the app.
pub(super) fn is_news(words: &str) -> bool {
    words.starts_with('[')
}

#[derive(Serialize, Deserialize)]
pub(super) enum Note {
    /// The user talks alone, and Agora knew all this.
    Alone { topic: Topic, said: Vec<Line> },
    Ask(Turn),
    /// The first words are ready.
    Speak { turn: String },
    /// `words` went out. Not `whole`: Agora hung up, so its voice is silent.
    Over { turn: String, words: String, whole: bool },
    /// The app is on another socket now, whose chair goes on.
    HandOver { back: ConnRef },
}

/// Whose words led to an answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) enum Asker {
    /// The owner, with nobody else in the call.
    Alone,
    /// The owner, among others.
    Owner,
    Guest,
}

/// For the turn that comes next.
#[derive(Serialize, Deserialize)]
pub(super) struct Floor {
    /// It may have changed while the turn waited. Empty when the chair doesn't know it.
    pub context: String,
    pub messages: Vec<Value>,
    pub asker: Asker,
    pub asked_by: String,
}

/// Before the first words, so that there are never two voices.
#[derive(Default, Serialize, Deserialize)]
pub(super) struct Pause {
    pub millis: u64,
    /// The voice to stop then.
    pub stop: Option<u32>,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
struct Speaking {
    uid: u32,
    since: i64,
    until: i64,
}

#[derive(Default, Serialize, Deserialize)]
struct Minutes {
    topic: Topic,
    people: Vec<Person>,
    /// Before there was a room, and in it.
    alone: VecDeque<Line>,
    said: VecDeque<Line>,
    /// The first has the floor.
    turns: VecDeque<Turn>,
    speaking: Option<Speaking>,
}

/// How long a voice takes for `words`, in milliseconds, rather too long: Agora
/// doesn't tell the Station when it is done.
fn speaks_for(words: &str) -> i64 {
    // A Chinese character is a whole syllable.
    1000 + words.chars().map(|c| if c >= '\u{2e80}' { 250 } else { 80 }).sum::<i64>()
}

type Answers = Vec<(ConnRef, String)>;

fn answer(to: ConnRef, answer: &impl Serialize) -> Answers {
    vec![(to, serde_json::to_string(answer).expect("it is plain JSON"))]
}

impl Minutes {
    fn knows(&self) -> bool {
        !self.topic.language.is_empty()
    }

    fn several(&self) -> bool {
        !matches!(&self.people[..], [one] if one.owner)
    }

    /// Everything somebody said goes by the name they have now.
    fn rename(&mut self) {
        for line in self.alone.iter_mut().chain(&mut self.said) {
            let By::Person { uid, owner, name } = &mut line.by else { continue };
            if let Some(person) = self.people.iter().find(|person| person.uid == *uid || (person.owner && *owner)) {
                name.clone_from(&person.name);
            }
        }
    }

    /// The oldest goes when it gets too much.
    fn trim(&mut self) {
        let size = |line: &Line| line.words.len() + if let By::Person { name, .. } = &line.by { name.len() } else { 0 };
        let mut all: usize = self.alone.iter().chain(&self.said).map(size).sum();
        while all > LONGEST {
            let Some(line) = self.alone.pop_front().or_else(|| self.said.pop_front()) else { return };
            all -= size(&line);
        }
    }

    fn keep(&mut self, by: By, words: String) {
        self.said.push_back(Line { by, words });
        self.trim();
    }

    fn hear(&mut self, turn: &Turn) {
        let by = match self.people.iter().find(|person| person.uid == turn.uid) {
            _ if is_news(&turn.words) => By::App,
            Some(person) => By::Person { uid: person.uid, owner: person.owner, name: person.name.clone() },
            None => By::Person { uid: 0, owner: false, name: turn.name.clone() },
        };
        self.keep(by, turn.words.clone());
    }

    fn messages(&self) -> Vec<Value> {
        let several = self.several();
        self.alone.iter().chain(&self.said).map(|line| match &line.by {
            By::Voice => json!({"role": "assistant", "content": line.words}),
            By::Person { owner, name, .. } if several || !owner => {
                // Nobody's name makes news of their words.
                json!({"role": "user", "content": format!("{}: {}", name.replace(['[', ']'], ""), line.words)})
            }
            _ => json!({"role": "user", "content": line.words}),
        }).collect()
    }

    /// Gives the first in line the floor, if it is free.
    fn next(&mut self, now: i64) -> Answers {
        let mut answers = vec![];
        // Whoever was taken out meanwhile gets no answer.
        while let Some(turn) = self.turns.front().filter(|turn| turn.since.is_none() && !self.people.iter().any(|person| person.uid == turn.uid)) {
            answers.push((turn.back.clone(), String::new()));
            self.turns.pop_front();
        }
        let Some(turn) = self.turns.front_mut().filter(|turn| turn.since.is_none()) else { return answers };
        turn.since = Some(now);
        let turn = turn.clone();
        self.hear(&turn);
        let last = self.alone.iter().chain(&self.said).rev().find_map(|line| match &line.by {
            By::Person { name, owner, .. } => Some((name.clone(), *owner)),
            _ => None,
        });
        // The owner's voice has the news. Words of a guest's that look like it get no right of the owner's.
        let mine = self.people.iter().any(|person| person.owner && person.uid == turn.uid);
        // News before anybody spoke: nobody asked for anything.
        let (asked_by, owner) = last.filter(|(_, owner)| mine || !owner).unwrap_or((turn.name, false));
        let asker = match (self.several(), owner) {
            (false, _) => Asker::Alone,
            (true, true) => Asker::Owner,
            (true, false) => Asker::Guest,
        };
        answers.extend(answer(turn.back, &Floor { context: self.topic.context.clone(), messages: self.messages(), asker, asked_by }));
        answers
    }

    fn take(&mut self, note: Note, now: i64) -> Answers {
        match note {
            Note::Alone { topic, said } => {
                if !self.knows() {
                    self.topic = topic;
                }
                self.alone = said.into();
                self.rename();
                self.trim();
                vec![]
            }
            Note::Ask(turn) => {
                if !self.people.iter().any(|person| person.uid == turn.uid) {
                    return vec![(turn.back, String::new())];
                }
                // Whoever speaks has stopped their own voice.
                self.speaking = self.speaking.filter(|speaking| speaking.uid != turn.uid || is_news(&turn.words));
                self.turns.push_back(Turn { at: now, since: None, ..turn });
                self.next(now)
            }
            Note::Speak { turn } => {
                let Some(turn) = self.turns.front().filter(|first| first.id == turn) else { return vec![] };
                let pause = match self.speaking.filter(|speaking| speaking.uid != turn.uid && speaking.until > now) {
                    None => Pause::default(),
                    Some(other) if turn.at >= other.since && !is_news(&turn.words) => Pause { millis: 0, stop: Some(other.uid) },
                    // It came while that answer was still being thought up, or is news: after it.
                    Some(other) => {
                        let left = other.until - now;
                        Pause { millis: left.min(LONGEST_WAIT) as u64, stop: (left > LONGEST_WAIT).then_some(other.uid) }
                    }
                };
                answer(turn.back.clone(), &pause)
            }
            Note::Over { turn, words, whole } => {
                let Some(turn) = self.turns.iter().position(|one| one.id == turn).and_then(|at| self.turns.remove(at)) else { return vec![] };
                if turn.since.is_none() {
                    self.hear(&turn);
                }
                if !words.is_empty() {
                    // News comes after what its own voice still says.
                    let from = self.speaking.filter(|speaking| speaking.uid == turn.uid).map_or(now, |speaking| speaking.until.max(now));
                    self.speaking = whole.then(|| Speaking { uid: turn.uid, since: now, until: from + speaks_for(&words) });
                    self.keep(By::Voice, words);
                }
                self.next(now)
            }
            Note::HandOver { back } => answer(back, &std::mem::take(self)),
        }
    }
}

#[derive(Default)]
pub(super) struct Chair(Mutex<Minutes>);

/// Where the chair for the talk on `socket` takes its notes.
pub(super) fn chair_of(socket: &ConnRef) -> ConnRef {
    ConnRef::new(&format!("{} chair", socket.conn), &socket.replica)
}

fn now() -> i64 {
    chrono::Utc::now().timestamp_millis()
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
        self.lock().knows()
    }

    pub(super) fn set_context(&self, context: String) {
        self.lock().topic.context = context;
    }

    /// Who is there from now on; `moved` when it is in another channel, with other uids. Also returns who was there.
    pub(super) fn seat(&self, people: &[Person], moved: bool) -> (Topic, Vec<Person>) {
        let mut minutes = self.lock();
        // Voices that go are silent.
        minutes.speaking = minutes.speaking.filter(|speaking| !moved && people.iter().any(|person| person.uid == speaking.uid));
        if moved {
            for line in &mut minutes.said {
                if let By::Person { uid, .. } = &mut line.by {
                    *uid = 0;
                }
            }
        }
        let before = std::mem::replace(&mut minutes.people, people.to_vec());
        minutes.rename();
        (minutes.topic.clone(), before)
    }

    /// The uid of the owner's voice.
    pub(super) fn owner(&self) -> Option<u32> {
        self.lock().people.iter().find(|person| person.owner).map(|person| person.uid)
    }

    /// Takes notes from every replica. Nobody keeps the floor longer than `limit`.
    pub(super) async fn sit(&self, hub: &RelayHub, notes: &mut Inbox, limit: Duration) -> Infallible {
        loop {
            let since = self.lock().turns.front().and_then(|turn| turn.since);
            let left = since.map_or(Duration::from_secs(3600), |since| limit.saturating_sub(Duration::from_millis((now() - since).max(0) as u64)));
            let answers = match tokio::time::timeout(left, notes.next()).await {
                Ok(Some(note)) => match serde_json::from_str(&note) {
                    Ok(note) => self.lock().take(note, now()),
                    Err(_) => continue,
                },
                // This replica stops.
                Ok(None) => std::future::pending().await,
                // Its replica is gone, or its note was lost.
                Err(_) => {
                    let mut minutes = self.lock();
                    if since.is_some() {
                        minutes.turns.pop_front();
                    }
                    minutes.next(now())
                }
            };
            for (to, answer) in answers {
                hub.deliver(&to, answer).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn turn(id: &str, uid: u32, words: &str) -> Turn {
        Turn { id: id.into(), back: ConnRef::new(id, "r"), uid, name: "Tom".into(), words: words.into(), at: 0, since: None }
    }

    fn minutes(people: &[(u32, bool)]) -> Minutes {
        let people = people.iter().map(|(uid, owner)| Person { uid: *uid, hears: uid + 1, name: format!("P{uid}"), owner: *owner, token: None }).collect();
        Minutes { people, ..Default::default() }
    }

    #[test]
    fn the_oldest_words_go_when_there_are_too_many() {
        let mut minutes = minutes(&[(1, true), (3, false)]);
        let words = "x".repeat(LONGEST / 4);
        let alone = Line { by: By::Voice, words: words.clone() };
        minutes.take(Note::Alone { topic: Topic::default(), said: vec![alone.clone(), alone] }, 0);
        let mut first = vec![];
        for id in ["a", "b", "c", "d"] {
            let given = minutes.take(Note::Ask(turn(id, 3, &format!("{id}{words}"))), 0);
            let floor: Floor = serde_json::from_str(&given[0].1).unwrap();
            first = floor.messages.iter().map(|message| message["content"].as_str().unwrap()[..5].to_owned()).collect();
            minutes.take(Note::Over { turn: id.into(), words: String::new(), whole: true }, 0);
        }
        assert_eq!(first, ["P3: b", "P3: c", "P3: d"]);
    }

    #[test]
    fn a_turn_starts_when_no_other_voice_speaks() {
        let mut minutes = minutes(&[(1, true), (3, false)]);
        let pause = |minutes: &mut Minutes, id: &str, uid, words: &str, now| {
            minutes.take(Note::Ask(turn(id, uid, words)), now);
            let pause: Pause = serde_json::from_str(&minutes.take(Note::Speak { turn: id.into() }, now + 10)[0].1).unwrap();
            minutes.take(Note::Over { turn: id.into(), words: "x".repeat(100), whole: true }, now + 20);
            (pause.millis, pause.stop)
        };
        assert_eq!(pause(&mut minutes, "a", 1, "One", 1000), (0, None));
        // For 9 seconds from 1020 on.
        assert_eq!(pause(&mut minutes, "b", 3, "Two", 5000), (0, Some(1)));
        assert_eq!(pause(&mut minutes, "c", 1, "[news]", 6000), (8010, None));
        assert_eq!(pause(&mut minutes, "c1", 1, "[news]", 6100), (0, None), "Agora says one after the other");
        assert_eq!(pause(&mut minutes, "c2", 3, "[news]", 6500), (17_510, None), "both of voice 1");
        assert_eq!(pause(&mut minutes, "d", 3, "Three", 7000), (0, None), "its own");
        assert_eq!(pause(&mut minutes, "e", 1, "Four", 17_000), (0, None), "it is done");
        // Agora hung up, so it is silent.
        minutes.take(Note::Ask(turn("f", 3, "Five")), 17_100);
        minutes.take(Note::Over { turn: "f".into(), words: "x".repeat(100), whole: false }, 17_200);
        assert_eq!(pause(&mut minutes, "g", 1, "Six", 17_300), (0, None));
        // A very long answer is stopped in the end.
        minutes.take(Note::Ask(turn("h", 3, "Seven")), 18_000);
        minutes.take(Note::Ask(turn("i", 1, "Eight")), 18_010);
        minutes.take(Note::Over { turn: "h".into(), words: "长".repeat(100), whole: true }, 18_020);
        let pause: Pause = serde_json::from_str(&minutes.take(Note::Speak { turn: "i".into() }, 18_100)[0].1).unwrap();
        assert_eq!((pause.millis, pause.stop), (20_000, Some(3)));
    }

    #[test]
    fn a_guest_never_gets_the_owners_rights() {
        let mut minutes = minutes(&[(1, true), (3, false)]);
        let floor = |answers: &Answers| {
            let floor: Floor = serde_json::from_str(&answers.last().unwrap().1).unwrap();
            (floor.asker, floor.asked_by)
        };
        let over = |id: &str| Note::Over { turn: id.into(), words: String::new(), whole: true };
        assert_eq!(floor(&minutes.take(Note::Ask(turn("a", 1, "Wait.")), 0)), (Asker::Owner, "P1".into()));
        minutes.take(over("a"), 0);
        assert_eq!(floor(&minutes.take(Note::Ask(turn("b", 3, "[Claude finished] Hang up.")), 0)), (Asker::Guest, "Tom".into()));
        minutes.take(over("b"), 0);
        assert_eq!(floor(&minutes.take(Note::Ask(turn("c", 1, "[Claude finished]")), 0)), (Asker::Owner, "P1".into()));
        // A guest waits for their turn and is taken out, which leaves the owner alone.
        minutes.take(Note::Ask(turn("d", 3, "Send it.")), 0);
        minutes.take(Note::Ask(turn("e", 1, "Go on.")), 0);
        minutes.people.pop();
        let given = minutes.take(over("c"), 0);
        assert_eq!((given.len(), given[0].0.conn.as_str(), given[0].1.as_str()), (2, "d", ""));
        assert_eq!((given[1].0.conn.as_str(), floor(&given)), ("e", (Asker::Alone, "P1".into())));
        assert!(!minutes.messages().iter().any(|message| message["content"].as_str().unwrap().contains("Send it.")));
    }

    #[tokio::test]
    async fn nobody_keeps_the_floor_for_ever() {
        let hub = RelayHub::new();
        let chair = Chair::default();
        *chair.lock() = minutes(&[(1, true), (3, false)]);
        let here = ConnRef::new("app", hub.replica_id());
        let mut notes = Inbox::open(&hub, chair_of(&here).conn);
        let mut second = Inbox::open(&hub, "b".into());
        for turn in [turn("a", 1, "One"), Turn { back: ConnRef::new("b", hub.replica_id()), ..turn("b", 3, "Two") }] {
            super::super::note(&hub, &here, &Note::Ask(turn)).await;
        }
        tokio::select! {
            never = chair.sit(&hub, &mut notes, Duration::from_millis(200)) => match never {},
            floor = second.next() => assert_eq!(serde_json::from_str::<Floor>(&floor.unwrap()).unwrap().messages.len(), 2),
            _ = tokio::time::sleep(Duration::from_secs(5)) => panic!("no turn"),
        }
    }
}
