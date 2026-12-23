use atem_client::account_key::KeyMode;
use serde::Serialize;
use std::collections::BTreeMap;

pub const ENVELOPE_VERSION: &str = "e1";
pub const HASH_VERSION: &str = "h1";

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct EncryptionCounts {
    pub plaintext: i64,
    pub ciphertext: i64,
    pub obsolete: i64,
    /// `obsolete` by the kid each field is sealed under.
    pub obsolete_kids: BTreeMap<String, i64>,
}

impl EncryptionCounts {
    pub fn add(&mut self, other: Self) {
        self.plaintext += other.plaintext;
        self.ciphertext += other.ciphertext;
        self.obsolete += other.obsolete;
        for (kid, count) in other.obsolete_kids {
            *self.obsolete_kids.entry(kid).or_default() += count;
        }
    }

    /// The obsolete fields under kids the newest `k_backup` still lists. A
    /// field under a kid it no longer lists can't move (no device keeps that
    /// K), so it never holds an `on`.
    pub fn blocking(&self, listed: &[String]) -> i64 {
        self.obsolete_kids
            .iter()
            .filter(|(kid, _)| listed.contains(kid))
            .map(|(_, count)| count)
            .sum()
    }

    fn obsolete_under(kid: &str) -> Self {
        Self { obsolete: 1, obsolete_kids: BTreeMap::from([(kid.to_string(), 1)]), ..Default::default() }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct EncryptionState {
    pub data_account: String,
    pub mode: String,
    pub kid: Option<String>,
    pub enabled_at: Option<i64>,
    pub updated_at: i64,
    pub plaintext_fields: i64,
    pub ciphertext_fields: i64,
    pub obsolete_fields: i64,
}

impl EncryptionState {
    pub fn off(data_account: &str) -> Self {
        Self {
            data_account: data_account.to_string(),
            mode: "off".to_string(),
            kid: None,
            enabled_at: None,
            updated_at: 0,
            plaintext_fields: 0,
            ciphertext_fields: 0,
            obsolete_fields: 0,
        }
    }
}

pub fn valid_kid(kid: &str) -> bool {
    kid.len() == 8 && kid.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub fn envelope_kid(value: &str) -> Option<&str> {
    let mut parts = value.splitn(3, '.');
    if parts.next()? != ENVELOPE_VERSION {
        return None;
    }
    let kid = parts.next()?;
    let payload = parts.next()?;
    if !valid_kid(kid) || payload.is_empty() {
        return None;
    }
    use base64::Engine;
    let decoded = base64::engine::general_purpose::STANDARD.decode(payload).ok()?;
    // XChaCha20-Poly1305: 24-byte nonce plus at least a 16-byte tag.
    (decoded.len() >= 40).then_some(kid)
}

pub fn hash_kid(value: &str) -> Option<&str> {
    let mut parts = value.splitn(3, '.');
    if parts.next()? != HASH_VERSION {
        return None;
    }
    let kid = parts.next()?;
    let digest = parts.next()?;
    if !valid_kid(kid)
        || digest.len() != 64
        || !digest.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    {
        return None;
    }
    Some(kid)
}

pub fn valid_envelope(value: &str, kid: &str) -> bool {
    envelope_kid(value) == Some(kid)
}

pub fn valid_hash(value: &str, kid: &str) -> bool {
    hash_kid(value) == Some(kid)
}

/// Why a verified state leaves the replica as it is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refused {
    /// An `enabling` for a kid that is already `on`.
    Superseded,
    /// An `on` for a kid whose migration never started here.
    MigrationNotStarted,
    /// An `on` while fields sealed under other kids remain.
    MigrationIncomplete { obsolete: i64 },
}

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Superseded => f.write_str("the key is already on"),
            Self::MigrationNotStarted => f.write_str("the key's migration has not started"),
            Self::MigrationIncomplete { obsolete } => {
                write!(f, "encryption migration is incomplete ({obsolete} fields under other keys remain)")
            }
        }
    }
}

/// What a verified state does to the replica.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    Keep,
    Set(EncryptionState),
    /// `enabling(k)` to `on(k)`: only once no field is sealed under another kid.
    Finish(EncryptionState),
}

/// The replica's move for a verified `atem-account-state-v2` naming `kid`, the
/// newest `k_backup`'s `kids[0]`, which lists `listed` kids. There is no `off`
/// or `disabling` any more: `off` is only the replica before any state.
pub fn transition(
    current: &EncryptionState,
    mode: KeyMode,
    kid: &str,
    listed: usize,
    now: i64,
) -> Result<Step, Refused> {
    let same = current.kid.as_deref() == Some(kid);
    let next = |mode: &str, enabled_at| EncryptionState {
        data_account: current.data_account.clone(),
        mode: mode.to_string(),
        kid: Some(kid.to_string()),
        enabled_at,
        updated_at: now,
        ..EncryptionState::off(&current.data_account)
    };
    match (current.mode.as_str(), mode) {
        ("enabling" | "on", _) if same && current.mode == mode.as_str() => Ok(Step::Keep),
        ("on", KeyMode::Enabling) if same => Err(Refused::Superseded),
        ("off" | "enabling" | "on", KeyMode::Enabling) => Ok(Step::Set(next("enabling", current.enabled_at))),
        // A first key has nothing to migrate.
        ("off", KeyMode::On) if listed == 1 => Ok(Step::Set(next("on", Some(now)))),
        ("enabling", KeyMode::On) if same => Ok(Step::Finish(next("on", Some(current.enabled_at.unwrap_or(now))))),
        _ => Err(Refused::MigrationNotStarted),
    }
}

/// Plain fields never block: hosts don't read them, and nothing migrates them.
/// Fields under other `listed` kids block, unless the owner chose to leave
/// them behind (`leave_obsolete`): then they stay, unread, under kids the `on`
/// retires. Every obsolete field stays counted in `obsolete_fields`.
pub fn finish(
    next: EncryptionState,
    counts: EncryptionCounts,
    listed: &[String],
    leave_obsolete: bool,
) -> Result<EncryptionState, Refused> {
    let blocking = counts.blocking(listed);
    if blocking != 0 && !leave_obsolete {
        return Err(Refused::MigrationIncomplete { obsolete: blocking });
    }
    Ok(EncryptionState {
        plaintext_fields: counts.plaintext,
        ciphertext_fields: counts.ciphertext,
        obsolete_fields: counts.obsolete,
        ..next
    })
}

pub fn classify_envelope(value: &str, kid: Option<&str>) -> EncryptionCounts {
    if value.is_empty() {
        return EncryptionCounts::default();
    }
    match (envelope_kid(value), kid) {
        (Some(found), Some(current)) if found == current => EncryptionCounts {
            ciphertext: 1,
            ..Default::default()
        },
        (Some(found), _) => EncryptionCounts::obsolete_under(found),
        _ => EncryptionCounts {
            plaintext: 1,
            ..Default::default()
        },
    }
}

pub fn classify_hash(value: &str, kid: Option<&str>) -> EncryptionCounts {
    if value.is_empty() {
        return EncryptionCounts::default();
    }
    match (hash_kid(value), kid) {
        (Some(found), Some(current)) if found == current => EncryptionCounts {
            ciphertext: 1,
            ..Default::default()
        },
        (Some(found), _) => EncryptionCounts::obsolete_under(found),
        _ => EncryptionCounts {
            plaintext: 1,
            ..Default::default()
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine;

    #[test]
    fn envelope_validation_is_structural_and_key_scoped() {
        let payload = base64::engine::general_purpose::STANDARD.encode([0_u8; 40]);
        let value = format!("e1.0123abcd.{payload}");
        assert!(valid_envelope(&value, "0123abcd"));
        assert!(!valid_envelope(&value, "89abcdef"));
        assert!(!valid_envelope("e1.0123abcd.not-base64", "0123abcd"));
        assert_eq!(classify_envelope(&value, Some("89abcdef")).obsolete, 1);
    }

    #[test]
    fn hash_validation_is_structural_and_key_scoped() {
        let value = format!("h1.0123abcd.{}", "a".repeat(64));
        assert!(valid_hash(&value, "0123abcd"));
        assert!(!valid_hash(&value, "89abcdef"));
        assert_eq!(classify_hash("h1.0123abcd.no", Some("0123abcd")).plaintext, 1);
    }

    const K1: &str = "0123abcd";
    const K2: &str = "89abcdef";

    fn at(mode: &str, kid: Option<&str>) -> EncryptionState {
        EncryptionState { mode: mode.into(), kid: kid.map(str::to_owned), enabled_at: Some(7), ..EncryptionState::off("a") }
    }

    fn moved(step: Result<Step, Refused>) -> (String, Option<String>) {
        match step.unwrap() {
            Step::Set(next) | Step::Finish(next) => (next.mode, next.kid),
            Step::Keep => panic!("kept"),
        }
    }

    #[test]
    fn each_allowed_transition_moves_the_replica_to_the_states_kid() {
        let off = EncryptionState::off("a");
        let enabling = |kid| ("enabling".to_string(), Some(String::from(kid)));
        assert_eq!(moved(transition(&off, KeyMode::Enabling, K1, 2, 1)), enabling(K1));
        assert_eq!(moved(transition(&off, KeyMode::On, K1, 1, 1)), ("on".into(), Some(K1.into())));
        assert_eq!(moved(transition(&at("enabling", Some(K1)), KeyMode::Enabling, K2, 2, 1)), enabling(K2));
        assert_eq!(moved(transition(&at("on", Some(K1)), KeyMode::Enabling, K2, 2, 1)), enabling(K2));
        let finish = transition(&at("enabling", Some(K1)), KeyMode::On, K1, 2, 9).unwrap();
        let Step::Finish(next) = finish else { panic!("{finish:?}") };
        assert_eq!((next.mode.as_str(), next.kid.as_deref(), next.enabled_at, next.updated_at), ("on", Some(K1), Some(7), 9));
        for (mode, state) in [("enabling", KeyMode::Enabling), ("on", KeyMode::On)] {
            assert_eq!(transition(&at(mode, Some(K1)), state, K1, 1, 1), Ok(Step::Keep), "{mode}");
        }
    }

    #[test]
    fn every_other_transition_is_refused() {
        let off = EncryptionState::off("a");
        assert_eq!(transition(&off, KeyMode::On, K1, 2, 1), Err(Refused::MigrationNotStarted));
        assert_eq!(transition(&at("enabling", Some(K1)), KeyMode::On, K2, 1, 1), Err(Refused::MigrationNotStarted));
        assert_eq!(transition(&at("on", Some(K1)), KeyMode::On, K2, 1, 1), Err(Refused::MigrationNotStarted));
        assert_eq!(transition(&at("on", Some(K1)), KeyMode::Enabling, K1, 1, 1), Err(Refused::Superseded));
    }

    #[test]
    fn finishing_waits_only_for_fields_under_other_listed_kids() {
        let Ok(Step::Finish(next)) = transition(&at("enabling", Some(K1)), KeyMode::On, K1, 2, 1) else { panic!() };
        let listed = [K1.to_string(), K2.to_string()];
        let mut obsolete = EncryptionCounts { ciphertext: 3, ..Default::default() };
        for value in [format!("h1.{K2}.{}", "a".repeat(64)), format!("h1.{K2}.{}", "b".repeat(64))] {
            obsolete.add(classify_hash(&value, Some(K1)));
        }
        assert_eq!(finish(next.clone(), obsolete.clone(), &listed, false), Err(Refused::MigrationIncomplete { obsolete: 2 }));
        let plain = EncryptionCounts { plaintext: 5, ciphertext: 3, ..Default::default() };
        let on = finish(next.clone(), plain, &listed, false).unwrap();
        assert_eq!((on.mode.as_str(), on.plaintext_fields, on.ciphertext_fields), ("on", 5, 3));
        // The owner chose to leave the rest behind: they stay, counted.
        let left = finish(next.clone(), obsolete.clone(), &listed, true).unwrap();
        assert_eq!((left.mode.as_str(), left.ciphertext_fields, left.obsolete_fields), ("on", 3, 2));
        // Once a list no longer names K2, its fields are counted but hold nothing.
        let retired = finish(next, obsolete, &[K1.to_string()], false).unwrap();
        assert_eq!((retired.mode.as_str(), retired.obsolete_fields), ("on", 2));
    }

    #[test]
    fn malformed_prefixes_are_plaintext_not_obsolete_ciphertext() {
        assert_eq!(classify_envelope("e1.", Some("0123abcd")).plaintext, 1);
        assert_eq!(classify_hash("h1.0123abcd.no", Some("0123abcd")).plaintext, 1);
    }
}
