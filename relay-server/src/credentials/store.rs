//! What the Station holds of each device list's Credentials, in PostgreSQL
//! (migration 0058). Every statement was checked by the shared core at upload;
//! a read parses it again only to select what it serves.
use super::{db, Refusal};
use atem_client::credentials::statements::{Directory, Grant, GrantType, Manifest, Row};
use atem_client::encoding::Hash32;
use atem_client::membership::Membership;
use serde_json::Value;
use sqlx::PgConnection;
use std::collections::BTreeMap;

pub(super) type Hmac = [u8; 32];

/// A device list at the Station's head, and the login that owns it.
pub(super) struct List {
    pub subject: String,
    pub log: Membership,
}

pub(super) async fn list(conn: &mut PgConnection, genesis: &str) -> Result<Option<List>, Refusal> {
    let Ok(hash) = Hash32::from_hex(genesis) else { return Ok(None) };
    let row: Option<(String, Option<String>, Option<Value>)> = sqlx::query_as(
        "SELECT account_subject, state->>'account', state->'membership' FROM remote_recovery_roots WHERE genesis_hash=$1",
    )
    .bind(genesis)
    .fetch_optional(&mut *conn)
    .await
    .map_err(db)?;
    let Some((subject, Some(account), Some(membership))) = row else { return Ok(None) };
    let mut log = Membership::from_stored(&account, &hash, &membership).map_err(|e| {
        tracing::error!("credentials: stored device list {genesis} doesn't load: {e:?}");
        Refusal::unavailable()
    })?;
    log.advance(&crate::remote_api::recovery::now());
    Ok(Some(List { subject, log }))
}

/// Statement bytes and `r ‖ s`, exactly as checked at upload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Signed {
    pub statement: Vec<u8>,
    pub signature: Vec<u8>,
}

impl Signed {
    pub fn wire(&self) -> super::SignedWire {
        super::SignedWire::of(&self.statement, &self.signature)
    }

    pub fn hash(&self) -> Hash32 {
        Hash32::of(&self.statement)
    }
}

fn corrupt(what: &str) -> Refusal {
    tracing::error!("credentials: a stored {what} doesn't parse");
    Refusal::unavailable()
}

pub(super) struct StoredDirectory {
    pub signed: Signed,
    pub directory: Directory,
}

pub(super) async fn directory(conn: &mut PgConnection, genesis: &str) -> Result<Option<StoredDirectory>, Refusal> {
    let row: Option<(Vec<u8>, Vec<u8>)> =
        sqlx::query_as("SELECT statement, signature FROM cred_directory WHERE genesis_hash=$1")
            .bind(genesis)
            .fetch_optional(&mut *conn)
            .await
            .map_err(db)?;
    row.map(|(statement, signature)| {
        let directory = Directory::parse(&statement).map_err(|_| corrupt("directory"))?;
        Ok(StoredDirectory { signed: Signed { statement, signature }, directory })
    })
    .transpose()
}

pub(super) struct StoredGrant {
    pub grant: Grant,
    pub signed: Signed,
    pub encapped_key: Vec<u8>,
    pub ciphertext: Vec<u8>,
}

impl StoredGrant {
    pub fn wire(&self) -> super::GrantWire {
        use base64::{engine::general_purpose::STANDARD, Engine};
        super::GrantWire {
            signed: self.signed.wire(),
            encapped_key: STANDARD.encode(&self.encapped_key),
            ciphertext: STANDARD.encode(&self.ciphertext),
        }
    }
}

pub(super) async fn grants(conn: &mut PgConnection, genesis: &str, device: &str) -> Result<Vec<StoredGrant>, Refusal> {
    let rows: Vec<(Vec<u8>, Vec<u8>, Vec<u8>, Vec<u8>)> = sqlx::query_as(
        "SELECT statement, signature, encapped_key, ciphertext FROM cred_grants
         WHERE genesis_hash=$1 AND device_id=$2 ORDER BY grant_type, scope_hmac, kid",
    )
    .bind(genesis)
    .bind(device)
    .fetch_all(&mut *conn)
    .await
    .map_err(db)?;
    rows.into_iter()
        .map(|(statement, signature, encapped_key, ciphertext)| {
            let grant = Grant::parse(&statement).map_err(|_| corrupt("grant"))?;
            Ok(StoredGrant { grant, signed: Signed { statement, signature }, encapped_key, ciphertext })
        })
        .collect()
}

/// A grant `GET device` serves with `directory`: at the kid it pins (the index
/// grant at `index_kid`), and never newer than the directory itself.
pub(super) fn current(directory: &Directory, grant: &Grant) -> bool {
    grant.dir_counter <= directory.counter
        && match (grant.grant_type, grant.scope_hmac) {
            (GrantType::Index, None) => grant.kid == directory.index_kid,
            (GrantType::Scope, Some(scope)) => directory.pin(&scope).is_some_and(|pin| pin.kid == grant.kid),
            _ => false,
        }
}

pub(super) struct StoredManifest {
    pub signed: Signed,
    pub manifest: Manifest,
}

/// The stored manifests of `scopes`, or of every scope ever committed.
pub(super) async fn manifests(
    conn: &mut PgConnection,
    genesis: &str,
    scopes: Option<&[Hmac]>,
) -> Result<BTreeMap<Hmac, StoredManifest>, Refusal> {
    let rows: Vec<(Vec<u8>, Vec<u8>)> = match scopes {
        Some(scopes) => sqlx::query_as(
            "SELECT statement, signature FROM cred_manifests WHERE genesis_hash=$1 AND scope_hmac = ANY($2)",
        )
        .bind(genesis)
        .bind(scopes.iter().map(|s| s.to_vec()).collect::<Vec<_>>()),
        None => sqlx::query_as("SELECT statement, signature FROM cred_manifests WHERE genesis_hash=$1").bind(genesis),
    }
    .fetch_all(&mut *conn)
    .await
    .map_err(db)?;
    rows.into_iter()
        .map(|(statement, signature)| {
            let manifest = Manifest::parse(&statement).map_err(|_| corrupt("manifest"))?;
            Ok((manifest.scope_hmac.0, StoredManifest { signed: Signed { statement, signature }, manifest }))
        })
        .collect()
}

/// Whether `manifest` is exactly what `directory` pins for its scope.
pub(super) fn pinned(directory: &Directory, stored: &StoredManifest) -> bool {
    directory.pin(&stored.manifest.scope_hmac).is_some_and(|pin| {
        pin.manifest_counter == stored.manifest.counter
            && pin.kid == stored.manifest.kid
            && pin.manifest_hash == stored.signed.hash()
    })
}

pub(super) struct StoredRow {
    pub signed: Signed,
    pub row: Row,
    pub value: String,
    pub name: String,
}

/// The stored rows of `scope`, of `names` or all of them.
pub(super) async fn rows(
    conn: &mut PgConnection,
    genesis: &str,
    scope: &Hmac,
    names: Option<&[Hmac]>,
) -> Result<BTreeMap<Hmac, StoredRow>, Refusal> {
    let found: Vec<(Vec<u8>, Vec<u8>, String, String)> = match names {
        Some(names) => sqlx::query_as(
            "SELECT statement, signature, value, name FROM cred_rows
             WHERE genesis_hash=$1 AND scope_hmac=$2 AND name_hmac = ANY($3)",
        )
        .bind(genesis)
        .bind(scope.to_vec())
        .bind(names.iter().map(|n| n.to_vec()).collect::<Vec<_>>()),
        None => sqlx::query_as(
            "SELECT statement, signature, value, name FROM cred_rows WHERE genesis_hash=$1 AND scope_hmac=$2",
        )
        .bind(genesis)
        .bind(scope.to_vec()),
    }
    .fetch_all(&mut *conn)
    .await
    .map_err(db)?;
    found
        .into_iter()
        .map(|(statement, signature, value, name)| {
            let row = Row::parse(&statement).map_err(|_| corrupt("row"))?;
            Ok((row.name_hmac.0, StoredRow { signed: Signed { statement, signature }, row, value, name }))
        })
        .collect()
}

/// Whether `row` is exactly what `manifest` lists for its name.
pub(super) fn listed(manifest: &Manifest, row: &Row) -> bool {
    row.scope_hmac == manifest.scope_hmac
        && row.kid == manifest.kid
        && manifest.entry(&row.name_hmac).is_some_and(|e| e.version == row.version && e.ct_hash == row.ct_hash)
}

/// A host's newest certificate: what a grant to it is checked against.
#[derive(Debug, Clone)]
pub(super) struct Certificate {
    pub host_trust_gen: u64,
    pub device_pub: [u8; 32],
    pub signed: Signed,
    pub host_channel_pub: [u8; 32],
    pub nonce_a: [u8; 32],
    pub nonce_s: [u8; 32],
    pub uploaded_at: u64,
}

impl Certificate {
    /// Still bound to the host's newest `add_host` at the list's head.
    pub fn bound(&self, log: &Membership, device: &str) -> bool {
        log.host(device).is_some_and(|h| {
            h.host_trust_gen == self.host_trust_gen && h.host_key.as_bytes() == self.host_channel_pub.as_slice()
        })
    }
}

fn array32(bytes: Vec<u8>) -> Result<[u8; 32], Refusal> {
    bytes.try_into().map_err(|_| corrupt("certificate"))
}

pub(super) async fn certificates(
    conn: &mut PgConnection,
    genesis: &str,
    device: Option<&str>,
) -> Result<BTreeMap<String, Certificate>, Refusal> {
    type Found = (String, i64, Vec<u8>, Vec<u8>, Vec<u8>, Vec<u8>, Vec<u8>, Vec<u8>, i64);
    let found: Vec<Found> = sqlx::query_as(
        "SELECT device_id, host_trust_gen, device_pub, certificate, signature, host_channel_pub, nonce_a, nonce_s, uploaded_at
         FROM cred_devices WHERE genesis_hash=$1 AND ($2::text IS NULL OR device_id=$2) ORDER BY device_id",
    )
    .bind(genesis)
    .bind(device)
    .fetch_all(&mut *conn)
    .await
    .map_err(db)?;
    found
        .into_iter()
        .map(|(id, generation, device_pub, statement, signature, channel, nonce_a, nonce_s, uploaded_at)| {
            Ok((id, Certificate {
                host_trust_gen: generation as u64,
                device_pub: array32(device_pub)?,
                signed: Signed { statement, signature },
                host_channel_pub: array32(channel)?,
                nonce_a: array32(nonce_a)?,
                nonce_s: array32(nonce_s)?,
                uploaded_at: uploaded_at as u64,
            }))
        })
        .collect()
}
