//! Golden answers: Atem's credentials vectors (`fixtures/`, copied from Atem's
//! designs/protocol/fixtures/credentials at 997ebd6c; the device list unchanged
//! since b8af9826), the agreed wire's examples, and the refusals of Atem's
//! `FileStation`. The host's own read checks (`check_read`) and grant opening run
//! over what the Station serves.
use super::host::{self, Form};
use super::manager::{check_certificate, check_commit, check_grant, CertificateUpload, Commit, Held};
use super::store::{self, Certificate};
use super::*;
use atem_client::credentials::grant::{seal_grant, GrantFor};
use atem_client::credentials::statements::{
    Directory, DirectoryPin, Grant, GrantType, Manifest, ManifestEntry, Row, StatementKind,
};
use atem_client::credentials::value::TextBinding;
use atem_client::credentials::verify::Device;
use atem_client::credentials::{
    cred_statement_request, seal_name, seal_value, sign_cred_statement, Content, Reference, Scope, Secret,
};
use atem_client::encoding::{enc, Hash32};
use atem_client::membership::{Entry, HostNow, Membership};
use atem_client::{KeyId, SoftwareKeys};
use p256::ecdsa::{signature::Signer as _, Signature, SigningKey};
use serde_json::{json, Value};
use std::collections::BTreeMap;

mod postgres;

pub(super) fn vectors() -> Value {
    serde_json::from_str(include_str!("fixtures/credentials-v1.json")).unwrap()
}

fn s(v: &Value) -> &str {
    v.as_str().unwrap_or_else(|| panic!("not a string: {v}"))
}

pub(super) fn unhex(text: &str) -> Vec<u8> {
    (0..text.len()).step_by(2).map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap()).collect()
}

fn unhex32(text: &str) -> [u8; 32] {
    unhex(text).try_into().unwrap()
}

fn b64(bytes: &[u8]) -> String {
    STANDARD.encode(bytes)
}

/// The vectors' committed device list (account acct-1; mgr-1 the P-256 manager,
/// mgr-ed Ed25519, viewer-1, mgr-old removed, svc-1 a service, dev-1 the
/// current host, host-old removed), verified as a host verifies it.
pub(super) fn device_list() -> Membership {
    let f: Value = serde_json::from_str(include_str!("fixtures/device-list-v1.json")).unwrap();
    let entries: Vec<Entry> =
        f["entries"].as_array().unwrap().iter().map(|e| Entry::parse_bytes(e.to_string().as_bytes()).unwrap()).collect();
    let now = HostNow {
        wall_ms: f["now"]["wall_ms"].as_u64().unwrap(),
        mono_ms: f["now"]["mono_ms"].as_u64().unwrap(),
        boot_id: s(&f["now"]["boot_id"]).into(),
    };
    let genesis = Hash32::from_hex(s(&f["genesis_hash"])).unwrap();
    Membership::verify_chain(s(&f["account_id"]), &genesis, &entries, &now).unwrap().membership
}

/// The vectors' repo scope: where their two rows outside `global` are.
pub(super) fn repo_scope(v: &Value) -> Scope {
    Scope::repo(s(&v["inputs"]["repo_key"])).unwrap()
}

fn signed_hex(v: &Value) -> Value {
    json!({"statement": b64(&unhex(s(&v["statement"]))), "signature": b64(&unhex(s(&v["signature"])))})
}

fn grant_hex(g: &Value) -> Value {
    json!({
        "signed": signed_hex(g),
        "encapped_key": b64(&unhex(s(&g["encapped_key"]))),
        "ciphertext": b64(&unhex(s(&g["ciphertext"]))),
    })
}

fn row_hex(r: &Value) -> Value {
    json!({"row": signed_hex(r), "value": r["value_c1"], "name": r["name_c1"]})
}

/// The vectors' whole state as one commit: directory 7, both manifests, the
/// four rows and every grant to dev-1 (one at the repo's next kid, four of
/// earlier directories).
pub(super) fn vectors_commit(v: &Value) -> Value {
    json!({
        "v": 1,
        "base": null,
        "directory": signed_hex(&v["directory"]),
        "manifests": v["manifests"].as_array().unwrap().iter().map(signed_hex).collect::<Vec<_>>(),
        "rows": v["rows"].as_array().unwrap().iter().map(row_hex).collect::<Vec<_>>(),
        "grants": v["grants"].as_array().unwrap().iter().map(grant_hex).collect::<Vec<_>>(),
    })
}

fn commit(value: Value) -> Commit {
    serde_json::from_value(value).unwrap()
}

/// A host's verification ceremony, certified as Astation does
/// (`RemotePairingStatements.deviceVerified`), by mgr-1's P-256 key.
pub(super) struct Ceremony {
    pub account: String,
    pub device: String,
    pub device_pub: [u8; 32],
    pub host_channel_pub: [u8; 32],
    pub nonce_a: [u8; 32],
    pub nonce_s: [u8; 32],
    pub secret: [u8; 32],
}

impl Ceremony {
    pub fn dev1(list: &Membership) -> Self {
        let v = vectors();
        Self {
            account: "acct-1".into(),
            device: "dev-1".into(),
            device_pub: unhex32(s(&v["derived"]["device_pub"])),
            host_channel_pub: list.host("dev-1").unwrap().host_key.as_bytes().try_into().unwrap(),
            nonce_a: [0xa1; 32],
            nonce_s: [0x5e; 32],
            secret: unhex32(s(&v["inputs"]["signer_p256_secret"])),
        }
    }

    fn transcript(&self) -> [u8; 32] {
        let commitment = Hash32::of_enc(&[b"atem-verify-commit-v1".as_slice(), &self.device_pub, &[0x71; 32], &[0x72; 32],
            &self.host_channel_pub, &self.nonce_a]);
        Hash32::of_enc(&[b"atem-verify-transcript-v1".as_slice(), &commitment.0, &self.nonce_a, &self.nonce_s]).0
    }

    pub fn statement(&self) -> Vec<u8> {
        enc(&[b"atem-device-verified-v1".as_slice(), self.account.as_bytes(), &1u64.to_be_bytes(), self.device.as_bytes(),
            &self.device_pub, &[0x71; 32], &[0x72; 32], &self.transcript(), &3u64.to_be_bytes()])
    }

    pub fn upload_of(&self, statement: &[u8]) -> Value {
        json!({
            "v": 1,
            "certificate": {"statement": b64(statement), "signature": b64(&sign_p256(&self.secret, statement))},
            "host_channel_pub": b64(&self.host_channel_pub),
            "nonce_a": b64(&self.nonce_a),
            "nonce_s": b64(&self.nonce_s),
        })
    }

    pub fn upload(&self) -> Value {
        self.upload_of(&self.statement())
    }
}

fn sign_p256(secret: &[u8; 32], message: &[u8]) -> [u8; 64] {
    let sig: Signature = SigningKey::from_slice(secret).unwrap().sign(message);
    sig.normalize_s().unwrap_or(sig).to_bytes().into()
}

fn upload(value: Value) -> CertificateUpload {
    serde_json::from_value(value).unwrap()
}

fn certificates(list: &Membership) -> BTreeMap<String, Certificate> {
    let ceremony = Ceremony::dev1(list);
    BTreeMap::from([("dev-1".to_string(), check_certificate(list, "dev-1", &upload(ceremony.upload())).unwrap())])
}

fn empty(list: &Membership) -> Held {
    Held { directory: None, manifests: BTreeMap::new(), rows: BTreeMap::new(), certificates: certificates(list) }
}

/// A manager writing new statements as mgr-1 through the shared core.
pub(super) struct Writer {
    pub list: Membership,
    keys: SoftwareKeys,
    pub v: Value,
}

impl Writer {
    pub fn new(list: Membership) -> Self {
        let v = vectors();
        let mut keys = SoftwareKeys::new();
        keys.insert_p256(KeyId::new("mgr-1"), &unhex32(s(&v["inputs"]["signer_p256_secret"]))).unwrap();
        Self { list, keys, v }
    }

    pub fn sign(&self, kind: StatementKind, statement: Vec<u8>) -> Value {
        let request = cred_statement_request(&self.list, kind, &statement, "mgr-1").unwrap();
        let signature = sign_cred_statement(&self.keys, &KeyId::new("mgr-1"), &request).unwrap();
        json!({"statement": b64(&statement), "signature": b64(&signature)})
    }

    pub fn scope(&self, name: &str) -> Hash32 {
        Hash32::from_hex(s(&self.v["derived"][format!("scope_hmac_{name}")])).unwrap()
    }

    pub fn directory(&self, counter: u64, pins: Vec<DirectoryPin>) -> Value {
        let mut pins = pins;
        pins.sort_by(|a, b| a.scope_hmac.0.cmp(&b.scope_hmac.0));
        let statement = Directory::new(Directory {
            account: "acct-1".into(),
            signer: "mgr-1".into(),
            counter,
            index_kid: s(&self.v["inputs"]["index_kid"]).into(),
            entries: pins,
        })
        .unwrap()
        .encode();
        self.sign(StatementKind::Directory, statement)
    }

    /// The pin of a manifest as signed.
    pub fn pin(signed: &Value) -> DirectoryPin {
        let statement = base64(s(&signed["statement"])).unwrap();
        let m = Manifest::parse(&statement).unwrap();
        DirectoryPin { scope_hmac: m.scope_hmac, manifest_counter: m.counter, manifest_hash: Hash32::of(&statement), kid: m.kid }
    }

    pub fn manifest(&self, scope: Hash32, kid: &str, counter: u64, entries: Vec<ManifestEntry>) -> Value {
        let mut entries = entries;
        entries.sort_by(|a, b| a.name_hmac.0.cmp(&b.name_hmac.0));
        let statement = Manifest::new(Manifest {
            account: "acct-1".into(),
            signer: "mgr-1".into(),
            scope_hmac: scope,
            kid: kid.into(),
            counter,
            entries,
        })
        .unwrap()
        .encode();
        self.sign(StatementKind::Manifest, statement)
    }

    /// A named value's row of `plain` under the scope key `key`, and its manifest entry.
    pub fn row(&self, scope: &Scope, kid: &str, key: &[u8; 32], name: &str, version: u64, plain: &str) -> (Value, ManifestEntry) {
        let index = atem_client::credentials::IndexKeys::derive(&unhex32(s(&self.v["inputs"]["index_key"])));
        let reference = Reference::parse(name).unwrap();
        let scope_hmac = index.scope_hmac(scope);
        let name_hmac = index.name_hmac(&scope_hmac, name).unwrap();
        let binding = TextBinding { account: "acct-1".into(), scope_hmac, kid: kid.into(), name_hmac, version };
        let content = Content::value(Secret::copy_of(plain)).unwrap();
        let value = seal_value(key, &binding, &reference, scope, &content).unwrap();
        let display = seal_name(key, &binding, &reference).unwrap();
        let ct_hash = atem_client::credentials::ct_hash(&value);
        let statement = Row::new(Row {
            account: "acct-1".into(),
            signer: "mgr-1".into(),
            scope_hmac,
            kid: kid.into(),
            name_hmac,
            version,
            ct_hash,
            name_ct_hash: atem_client::credentials::ct_hash(&display),
        })
        .unwrap()
        .encode();
        let wire = json!({"row": self.sign(StatementKind::Row, statement), "value": value, "name": display});
        (wire, ManifestEntry { name_hmac, version, ct_hash })
    }

    pub fn grant(&self, scope: Option<Hash32>, kid: &str, key: &[u8; 32], dir_counter: u64, device_pub: [u8; 32]) -> Value {
        let grant_type = if scope.is_some() { GrantType::Scope } else { GrantType::Index };
        let device = Device { device_id: "dev-1".into(), device_pub };
        let sealed = seal_grant(
            &GrantFor { account: "acct-1".into(), grant_type, device: device.clone(), kid: kid.into(), scope_hmac: scope },
            key,
        )
        .unwrap();
        let statement = Grant::new(Grant {
            account: "acct-1".into(),
            signer: "mgr-1".into(),
            grant_type,
            device_id: device.device_id,
            device_pub,
            kid: kid.into(),
            scope_hmac: scope,
            dir_counter,
            sealed_hash: sealed.sealed_hash(),
        })
        .unwrap()
        .encode();
        json!({
            "signed": self.sign(StatementKind::Grant, statement),
            "encapped_key": b64(&sealed.encapped_key),
            "ciphertext": b64(&sealed.ciphertext),
        })
    }
}

// ---- The read wire ----------------------------------------------------------

fn refused(body: &str) -> (StatusCode, &'static str, String) {
    let r = host::parse(body.as_bytes()).unwrap_err();
    let (status, code, detail) = r.parts();
    (status, code, detail.unwrap_or("").to_string())
}

#[test]
fn read_requests_are_read_as_the_agreed_wire_and_atems_stand_in() {
    // The design's own examples (e2e-encryption.md, "The Station's credentials read API").
    let examples = [
        r#"{"v": 1, "form": "manifests", "scopes": ["0742bd68d9c1d7178efa480b1b7f180aafd09f03b101ecfd1e75ace92f8a75ad", "b361db0b77ffb7687f3a9bc64a04d0a590aae47e33ccdc83b2479db7ec25ec34"]}"#,
        r#"{"v": 1, "form": "names", "scope": "0742bd68d9c1d7178efa480b1b7f180aafd09f03b101ecfd1e75ace92f8a75ad", "names": ["05257062f9b33f709e6a9d5c331507478b11a34d50dea4da084a7dbd460955df", "d57ab744d868130372b2509032e493ebc40f6a6fb2c99c5c23431d82c85a1046"]}"#,
        r#"{"v": 1, "form": "value", "scope": "0742bd68d9c1d7178efa480b1b7f180aafd09f03b101ecfd1e75ace92f8a75ad", "name": "05257062f9b33f709e6a9d5c331507478b11a34d50dea4da084a7dbd460955df"}"#,
    ];
    let scope = unhex32("0742bd68d9c1d7178efa480b1b7f180aafd09f03b101ecfd1e75ace92f8a75ad");
    let name = unhex32("05257062f9b33f709e6a9d5c331507478b11a34d50dea4da084a7dbd460955df");
    assert!(matches!(host::parse(examples[0].as_bytes()).unwrap(), Form::Manifests(s) if s.len() == 2));
    assert!(matches!(host::parse(examples[1].as_bytes()).unwrap(), Form::Names(s, n) if s == scope && n.len() == 2));
    assert_eq!(host::parse(examples[2].as_bytes()).unwrap(), Form::Value(scope, name));
    // A value read of a name equal to its scope is one hmac each, never "asked twice".
    let same = format!(r#"{{"v":1,"form":"value","scope":"{0}","name":"{0}"}}"#, "ab".repeat(32));
    assert!(host::parse(same.as_bytes()).is_ok());

    // Atem's `wire::parse_request` refusals, each a 400 `invalid_request` with its words.
    let h = |b: u8| format!("{b:02x}").repeat(32);
    let manifests =
        |n: usize| json!({"v": 1, "form": "manifests", "scopes": (0..n).map(|i| h(i as u8)).collect::<Vec<_>>()}).to_string();
    assert!(host::parse(manifests(64).as_bytes()).is_ok());
    let names = |n: usize| {
        json!({"v": 1, "form": "names", "scope": h(1), "names": (0..n).map(|i| format!("{i:064x}")).collect::<Vec<_>>()})
            .to_string()
    };
    assert!(host::parse(names(1024).as_bytes()).is_ok());
    for (bad, why) in [
        (manifests(65), "1 to 64"),
        (manifests(0), "1 to 64"),
        (names(1025), "1 to 1024"),
        (json!({"v": 1, "form": "manifests", "scopes": [h(1), h(1)]}).to_string(), "twice"),
        (json!({"v": 1, "form": "manifests", "scopes": [h(0xab).to_uppercase()]}).to_string(), "lowercase hex"),
        (json!({"v": 2, "form": "manifests", "scopes": [h(1)]}).to_string(), "v is 1"),
        (json!({"v": 1, "form": "manifests", "scopes": [h(1)], "device": "x"}).to_string(), "unknown field"),
        (json!({"v": 1, "form": "everything"}).to_string(), "unknown form"),
        (json!({"v": 1, "form": "names", "scope": h(1), "names": []}).to_string(), "1 to 1024"),
        (json!({"v": 1, "form": "names", "scope": "ab", "names": [h(1)]}).to_string(), "lowercase hex"),
        (json!({"v": 1, "form": "value", "scope": h(1)}).to_string(), "another type"),
        (json!({"v": "1", "form": "value", "scope": h(1), "name": h(2)}).to_string(), "another type"),
        (json!({"v": 1, "form": "manifests", "scopes": h(1)}).to_string(), "another type"),
        (format!(r#"{{"v": 1, "form": "manifests", "scopes": ["{}"], "form": "names"}}"#, h(1)), "strict"),
        (r#"{"v": 1.0, "form": "manifests", "scopes": []}"#.to_string(), "strict"),
        ("[1]".to_string(), "object"),
    ] {
        let (status, code, detail) = refused(&bad);
        assert_eq!((status, code), (StatusCode::BAD_REQUEST, "invalid_request"), "{bad}");
        assert!(detail.contains(why), "{bad}: {detail}");
    }
}

#[test]
fn refusal_details_are_plain_bounded_words() {
    let r = Refusal::invalid(format!("a\u{1b}[31m\u{202e}b{}", "x".repeat(400)));
    let detail = r.parts().2.unwrap().to_string();
    assert!(detail.starts_with("a[31mb"), "{detail}");
    assert!(detail.len() <= 256 && !detail.chars().any(|c| c.is_control()));
    let response = Refusal::rate_limited(0).into_response();
    assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(response.headers()["retry-after"], "1");
    assert_eq!(response.headers()[CACHE_CONTROL], "no-store");
}

#[test]
fn get_device_serves_grants_only_at_the_kids_the_directory_pins() {
    let v = vectors();
    let directory = Directory::parse(&unhex(s(&v["directory"]["statement"]))).unwrap();
    let grants: Vec<Grant> =
        v["grants"].as_array().unwrap().iter().map(|g| Grant::parse(&unhex(s(&g["statement"]))).unwrap()).collect();
    // Index at 1d2e3f40, global at 2a3b4c5d, the repo at 3c4d5e6f; the repo's next kid isn't pinned yet,
    // and the last four are an earlier directory's.
    let served = [true, true, true, false, false, false, false, false];
    assert_eq!(grants.iter().map(|g| store::current(&directory, g)).collect::<Vec<_>>(), served);
    let mut newer = grants[0].clone();
    newer.dir_counter = directory.counter + 1;
    assert!(!store::current(&directory, &newer), "a grant newer than the directory served with it");
    let mut old_index = grants[0].clone();
    old_index.kid = "00000000".into();
    assert!(!store::current(&directory, &old_index));
    let mut unknown_scope = grants[1].clone();
    unknown_scope.scope_hmac = Some(Hash32([9; 32]));
    assert!(!store::current(&directory, &unknown_scope));
}

#[test]
fn a_managers_row_reads_are_bounded_strict_and_never_ask_twice() {
    use super::manager::{parse_rows, RowRead};
    let h = |i: usize| format!("{i:064x}");
    let ask = |form: &str, n: usize| json!({"v": 1, "form": form, "scope": h(1), "names": (0..n).map(h).collect::<Vec<_>>()});
    let parse = |v: Value| parse_rows(v.to_string().as_bytes());
    assert_eq!(parse(ask("values", 64)).unwrap(), RowRead { values: true, scope: unhex32(&h(1)), names: (0..64).map(|i| unhex32(&h(i))).collect() });
    assert!(!parse(ask("names", 1024)).unwrap().values);
    let mut twice = ask("names", 2);
    twice["names"][1] = twice["names"][0].clone();
    let mut extra = ask("names", 1);
    extra["value"] = json!(true);
    let mut upper = ask("names", 1);
    upper["scope"] = json!(h(1).to_uppercase().replace('0', "A"));
    let mut version = ask("names", 1);
    version["v"] = json!(2);
    for (bad, why) in [
        (ask("values", 65), "1 to 64"),
        (ask("values", 0), "1 to 64"),
        (ask("names", 1025), "1 to 1024"),
        (twice, "asked twice"),
        (extra, "unknown field"),
        (ask("manifests", 1), "unknown form"),
        (upper, "scope isn't"),
        (version, "v is 1"),
    ] {
        let refusal = parse(bad).unwrap_err();
        let (status, code, detail) = refusal.parts();
        assert_eq!((status, code), (StatusCode::BAD_REQUEST, "invalid_request"), "{why}");
        assert!(detail.unwrap().contains(why), "{why}: {detail:?}");
    }
    let duplicate = format!(r#"{{"v":1,"form":"names","scope":"{0}","names":["{0}"],"names":["{0}"]}}"#, h(1));
    assert_eq!(parse_rows(duplicate.as_bytes()).unwrap_err().parts().2, Some("not strict JSON"));
}

#[tokio::test]
async fn a_body_past_its_bound_is_too_large_and_a_cut_one_invalid() {
    use axum::body::{Body, Bytes};
    assert_eq!(super::body(Body::from("{}"), 2).await.unwrap(), b"{}");
    assert_eq!(super::body(Body::from("{} "), 2).await.unwrap_err().parts().0, StatusCode::PAYLOAD_TOO_LARGE);
    let chunks = vec![Ok::<_, std::io::Error>(Bytes::from_static(b"{")), Err(std::io::Error::other("cut"))];
    let cut = super::body(Body::from_stream(futures_util::stream::iter(chunks)), 64).await.unwrap_err();
    assert_eq!(cut.parts(), (StatusCode::BAD_REQUEST, "invalid_request", Some("a body that didn't arrive whole")));
}

#[test]
fn one_replicas_window_limits_a_host_per_minute() {
    use crate::cluster::ratelimit::RateDecision;
    let key = format!("{}/limit-test-host", "cd".repeat(32));
    let minute = 1_800_000_000 / 60 * 60;
    for _ in 0..host::DEVICE_LIMIT_PER_MINUTE {
        assert_eq!(host::local_hit(&key, minute + 5), RateDecision::Allowed);
    }
    assert!(matches!(host::local_hit(&key, minute + 5), RateDecision::Limited { retry_after_secs } if retry_after_secs >= 1));
    assert_eq!(host::local_hit(&key, minute + 60), RateDecision::Allowed, "a new minute");
}

// ---- Manager writes -----------------------------------------------------------

#[test]
fn the_vectors_state_commits_whole() {
    let list = device_list();
    let v = vectors();
    let plan = check_commit(&list, &empty(&list), &commit(vectors_commit(&v))).unwrap();
    assert_eq!(plan.directory.counter, 7);
    assert_eq!((plan.manifests.len(), plan.rows.len(), plan.grants.len()), (2, 4, 8));
    assert_eq!(plan.signed.statement, unhex(s(&v["directory"]["statement"])));
}

fn rejected(list: &Membership, held: &Held, value: Value) -> (StatusCode, &'static str, String) {
    let refusal = check_commit(list, held, &commit(value)).err().expect("a commit the Station must refuse");
    let (status, code, detail) = refusal.parts();
    (status, code, detail.unwrap_or("").to_string())
}

fn held_after(list: &Membership, plan: &super::manager::Plan) -> Held {
    let mut held = empty(list);
    held.directory = Some(store::StoredDirectory { signed: plan.signed.clone(), directory: plan.directory.clone() });
    for (signed, manifest) in &plan.manifests {
        held.manifests.insert(manifest.scope_hmac.0, store::StoredManifest { signed: signed.clone(), manifest: manifest.clone() });
    }
    held
}

#[test]
fn a_commit_is_a_compare_and_swap_with_rising_counters_and_exact_pins() {
    let list = device_list();
    let v = vectors();
    let whole = vectors_commit(&v);
    let plan = check_commit(&list, &empty(&list), &commit(whole.clone())).unwrap();
    // Another manager committed first: this base is stale.
    let held = held_after(&list, &plan);
    let (status, code, detail) = rejected(&list, &held, whole.clone());
    assert_eq!((status, code), (StatusCode::CONFLICT, "conflict"), "{detail}");
    assert!(detail.contains("moved on"));
    let mut wrong = whole.clone();
    wrong["base"] = json!("00".repeat(32));
    let (status, _, detail) = rejected(&list, &held, wrong);
    assert_eq!(status, StatusCode::CONFLICT);
    assert!(detail.contains("moved on"), "{detail}");
    // The right base, the same directory counter.
    let mut same = whole.clone();
    same["base"] = json!(plan.signed.hash().to_hex());
    let (status, _, detail) = rejected(&list, &held, same);
    assert_eq!(status, StatusCode::CONFLICT);
    assert!(detail.contains("must rise"), "{detail}");
    let mut uppercase = whole.clone();
    uppercase["base"] = json!(plan.signed.hash().to_hex().to_uppercase());
    assert_eq!(rejected(&list, &held, uppercase).0, StatusCode::BAD_REQUEST);

    // Manifests the reads' cases sign: below the pin, of another hash, of a scope not pinned.
    for (case, why) in [(6, "isn't its directory's pin"), (8, "isn't its directory's pin"), (10, "doesn't pin")] {
        let mut c = whole.clone();
        let at = if v["reads"][case]["scope_hmac"] == v["derived"]["scope_hmac_global"] { 0 } else { 1 };
        c["manifests"][at] = signed_hex(&v["reads"][case]["manifest"]);
        let (status, _, detail) = rejected(&list, &empty(&list), c);
        assert_eq!(status, StatusCode::BAD_REQUEST, "case {case}: {detail}");
        assert!(detail.contains(why), "case {case}: {detail}");
    }
    // A manifest counter at or below one the Station holds, pinned or not.
    let mut held = empty(&list);
    let repo = &v["manifests"][1];
    let statement = unhex(s(&repo["statement"]));
    let manifest = Manifest::parse(&statement).unwrap();
    held.manifests.insert(
        manifest.scope_hmac.0,
        store::StoredManifest { manifest, signed: store::Signed { statement, signature: unhex(s(&repo["signature"])) } },
    );
    let (status, _, detail) = rejected(&list, &held, whole.clone());
    assert_eq!(status, StatusCode::CONFLICT);
    assert!(detail.contains("manifest counter must rise"), "{detail}");
    let mut twice = whole.clone();
    twice["manifests"] = json!([twice["manifests"][0], twice["manifests"][0], twice["manifests"][1]]);
    assert!(rejected(&list, &empty(&list), twice).2.contains("twice"));
    // A pin whose manifest is neither in the commit nor held.
    let mut bare = whole.clone();
    bare["manifests"] = json!([]);
    bare["rows"] = json!([]);
    let (status, _, detail) = rejected(&list, &empty(&list), bare);
    assert_eq!(status, StatusCode::CONFLICT);
    assert!(detail.contains("doesn't hold"), "{detail}");
}

#[test]
fn rows_are_exactly_their_manifest_entries_with_their_texts() {
    let list = device_list();
    let v = vectors();
    let whole = vectors_commit(&v);
    // The reads' row older than its entry, and one whose scope isn't its manifest's.
    for case in [11, 12] {
        let mut c = whole.clone();
        let read = &v["reads"][case];
        let at = v["rows"].as_array().unwrap().iter().position(|r| r["name_hmac"] == read["name_hmac"]).unwrap();
        c["rows"][at] = json!({"row": signed_hex(&read["row"]), "value": read["value_c1"], "name": read["name_c1"]});
        let (status, _, detail) = rejected(&list, &empty(&list), c);
        assert!(status.is_client_error(), "case {case}: {detail}");
    }
    // Values and display names swapped between rows.
    let mut swapped = whole.clone();
    let other = swapped["rows"][1]["value"].clone();
    swapped["rows"][0]["value"] = other;
    let (status, code, detail) = rejected(&list, &empty(&list), swapped);
    assert_eq!((status, code), (StatusCode::UNPROCESSABLE_ENTITY, "rejected"));
    assert!(detail.starts_with("row: mismatch"), "{detail}");
    let mut renamed = whole.clone();
    let other = renamed["rows"][1]["name"].clone();
    renamed["rows"][0]["name"] = other;
    assert!(rejected(&list, &empty(&list), renamed).2.contains("display name"));
    let mut valueless = whole.clone();
    valueless["rows"][0].as_object_mut().unwrap().remove("value");
    assert!(rejected(&list, &empty(&list), valueless).2.contains("without its value"));
    // A listed name with no row anywhere, and a row twice.
    let mut missing = whole.clone();
    missing["rows"].as_array_mut().unwrap().remove(3);
    assert!(rejected(&list, &empty(&list), missing).2.contains("no row"));
    let mut twice = whole.clone();
    let first = twice["rows"][0].clone();
    twice["rows"].as_array_mut().unwrap().push(first);
    assert!(rejected(&list, &empty(&list), twice).2.contains("twice"));
}

#[test]
fn grants_go_only_to_a_current_host_at_its_certified_key() {
    let list = device_list();
    let v = vectors();
    let whole = vectors_commit(&v);
    let grant: GrantWire = serde_json::from_value(grant_hex(&v["grants"][0])).unwrap();
    let certified = certificates(&list);
    assert!(check_grant(&list, &certified, 7, &grant).is_ok());
    let refusal = |certs: &BTreeMap<String, Certificate>, newest: u64, g: &GrantWire| {
        let r = check_grant(&list, certs, newest, g).err().unwrap();
        (r.parts().0, r.parts().2.unwrap_or("").to_string())
    };
    // No certificate on this Station; one for another device key; above the directory.
    assert_eq!(refusal(&BTreeMap::new(), 7, &grant).0, StatusCode::CONFLICT);
    let mut other_key = certified.clone();
    other_key.get_mut("dev-1").unwrap().device_pub = [3; 32];
    assert!(refusal(&other_key, 7, &grant).1.contains("device_pub"));
    assert!(refusal(&certified, 6, &grant).1.contains("above the directory"));
    // A certificate bound to an older add_host no longer certifies.
    let mut stale = certified.clone();
    stale.get_mut("dev-1").unwrap().host_trust_gen += 1;
    assert!(refusal(&stale, 7, &grant).1.contains("no certificate"));
    // Another grant's sealed key under this statement.
    let mut resealed = grant.clone();
    resealed.encapped_key = s(&grant_hex(&v["grants"][1])["encapped_key"]).into();
    assert_eq!(refusal(&certified, 7, &resealed).0, StatusCode::BAD_REQUEST);
    let mut short = grant.clone();
    short.encapped_key = b64(&[1; 31]);
    assert_eq!(refusal(&certified, 7, &short).0, StatusCode::BAD_REQUEST);
    // The same rules inside a commit.
    let mut held = empty(&list);
    held.certificates.clear();
    let (status, _, detail) = rejected(&list, &held, whole);
    assert_eq!(status, StatusCode::CONFLICT, "{detail}");
}

/// Every refusal vector, refused by the Station with the class the shared core
/// gives it: the core is the Station's check too.
#[test]
fn the_vectors_refusals_are_the_stations() {
    let list = device_list();
    let v = vectors();
    let whole = vectors_commit(&v);
    let mut seen = 0;
    for case in v["refusals"].as_array().unwrap() {
        let statement = unhex(s(&case["statement"]));
        let wire = json!({"statement": b64(&statement), "signature": b64(&unhex(s(&case["signature"])))});
        let class = s(&case["expect"]["class"]);
        let kind = s(&case["kind"]);
        let mut c = whole.clone();
        match kind {
            "directory" => c["directory"] = wire,
            "manifest" => c["manifests"][0] = wire,
            "row" => {
                // The value text the refused row was signed over: the vectors' row of its name.
                let named = Row::parse(&statement)
                    .ok()
                    .and_then(|row| v["rows"].as_array().unwrap().iter().find(|r| s(&r["name_hmac"]) == row.name_hmac.to_hex()));
                let value = named.map_or(v["rows"][0]["value_c1"].clone(), |r| r["value_c1"].clone());
                c["rows"][0] = json!({"row": wire, "value": value, "name": v["rows"][0]["name_c1"]});
            }
            "grant" => c["grants"][0] = json!({"signed": wire, "encapped_key": b64(&[0; 32]), "ciphertext": b64(&[0; 48])}),
            other => panic!("kind {other}"),
        }
        let (status, code, detail) = rejected(&list, &empty(&list), c);
        let name = s(&case["name"]);
        if class == "mismatch" && kind == "grant" {
            // Checked for any device by the core, then by the Station's own rules.
            assert!(status == StatusCode::BAD_REQUEST || status == StatusCode::CONFLICT, "{name}: {detail}");
        } else {
            assert_eq!((status, code), (StatusCode::UNPROCESSABLE_ENTITY, "rejected"), "{name}: {detail}");
            assert!(detail.contains(&format!(": {class}: ")), "{name}: {detail}");
        }
        seen += 1;
    }
    assert_eq!(seen, 44);
}

// ---- Certificates -------------------------------------------------------------

#[test]
fn a_certificate_binds_the_ceremony_to_the_hosts_newest_add_host() {
    let list = device_list();
    let ceremony = Ceremony::dev1(&list);
    let checked = check_certificate(&list, "dev-1", &upload(ceremony.upload())).unwrap();
    assert_eq!(checked.device_pub, ceremony.device_pub);
    assert_eq!(checked.host_trust_gen, list.host("dev-1").unwrap().host_trust_gen);
    assert!(checked.bound(&list, "dev-1"));

    let refuse = |device: &str, value: Value| {
        let r = check_certificate(&list, device, &upload(value)).err().expect("a certificate the Station must refuse");
        (r.parts().0, r.parts().2.unwrap_or("").to_string())
    };
    // Another host's path, a removed host, another account.
    assert!(refuse("dev-2", ceremony.upload()).1.contains("another host"));
    let old = Ceremony { device: "host-old".into(), ..Ceremony::dev1(&list) };
    assert_eq!(refuse("host-old", old.upload()).0, StatusCode::CONFLICT);
    let other = Ceremony { account: "acct-2".into(), ..Ceremony::dev1(&list) };
    assert!(refuse("dev-1", other.upload()).1.contains("another account"));
    // Ceremony values that aren't this certificate's.
    let mut nonce = ceremony.upload();
    nonce["nonce_s"] = json!(b64(&[0x5f; 32]));
    assert!(refuse("dev-1", nonce).1.contains("transcript"));
    let mut channel = ceremony.upload();
    channel["host_channel_pub"] = json!(b64(&[7; 32]));
    assert!(refuse("dev-1", channel).1.contains("add_host"));
    // Signed by another key, or with a high S.
    let forged = Ceremony { secret: [0x42; 32], ..Ceremony::dev1(&list) };
    assert!(refuse("dev-1", forged.upload()).1.contains("isn't signed by"));
    let statement = ceremony.statement();
    let mut high = ceremony.upload();
    let sig = Signature::from_slice(&sign_p256(&ceremony.secret, &statement)).unwrap();
    let (r, s_) = sig.split_scalars();
    high["certificate"]["signature"] = json!(b64(&Signature::from_scalars(r, -s_).unwrap().to_bytes()));
    assert!(refuse("dev-1", high).1.contains("isn't signed by"));
    // Another shape: a field more, or an epoch of 4 bytes.
    let mut longer = statement.clone();
    longer.extend_from_slice(&enc(&[b"x".as_slice()]));
    assert!(refuse("dev-1", ceremony.upload_of(&longer)).1.contains("shape"));
    let fields = atem_client::encoding::dec(&statement).unwrap();
    let mut short: Vec<&[u8]> = fields.clone();
    short[8] = &[0, 0, 0, 3];
    assert!(refuse("dev-1", ceremony.upload_of(&enc(&short))).1.contains("shape"));
    let mut bad = ceremony.upload();
    bad["nonce_a"] = json!("not base64!");
    assert_eq!(refuse("dev-1", bad).0, StatusCode::BAD_REQUEST);
}

#[test]
fn a_demoted_or_removed_manager_cannot_upload_a_certificate_for_a_host_it_added() {
    use crate::remote_api::push_ingress::tests::Fixture;
    use atem_client::membership::{Action, HostRecord, MemberStatus, Role, RolesChange};
    use atem_client::KeyProvider;
    const TABLET: [u8; 32] = [9; 32];
    let mut f = Fixture::new(1_700_000_000_000);
    f.add_native("tablet", &TABLET, &[Role::Control, Role::Manage, Role::View]);
    f.keys.insert_ed25519(KeyId::new("host-b"), &[12; 32]);
    let host_key = f.keys.public_key(&KeyId::new("host-b")).unwrap();
    f.append("tablet", "tablet", Action::AddHost { host: HostRecord { host_id: "host-b".into(), host_trust_gen: 1, host_key, machine: None } });
    let ceremony = Ceremony {
        account: f.log.account_id().into(),
        device: "host-b".into(),
        device_pub: [0x61; 32],
        host_channel_pub: f.log.host("host-b").unwrap().host_key.as_bytes().try_into().unwrap(),
        nonce_a: [0xa1; 32],
        nonce_s: [0x5e; 32],
        secret: TABLET,
    };
    assert!(check_certificate(&f.log, "host-b", &upload(ceremony.upload())).is_ok());
    let refused = |log: &Membership| {
        let refusal = check_certificate(log, "host-b", &upload(ceremony.upload())).err().unwrap();
        let (status, _, detail) = refusal.parts();
        assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
        assert!(detail.unwrap().contains("signer_not_manager"), "{detail:?}");
    };

    // Demoted but still listed, then removed: the host stays current and the tablet keeps its key and login.
    f.append("manager", "phone", Action::SetRoles {
        device_id: "tablet".into(),
        change: RolesChange::Native([Role::Control, Role::View].into()),
    });
    assert_eq!(f.log.member("tablet").unwrap().status, MemberStatus::Active);
    assert!(f.log.host("host-b").is_some());
    refused(&f.log);
    f.append("manager", "phone", Action::Remove { device_id: "tablet".into() });
    assert!(f.log.host("host-b").is_some());
    refused(&f.log);
}

#[test]
fn the_writer_helper_signs_what_the_station_accepts() {
    // Guards the Postgres tests' own statements: a directory 8 over the vectors' manifests.
    let w = Writer::new(device_list());
    let pins = w.v["manifests"].as_array().unwrap().iter().map(|m| Writer::pin(&signed_hex(m))).collect();
    let first = check_commit(&w.list, &empty(&w.list), &commit(vectors_commit(&w.v))).unwrap();
    let next = json!({"v": 1, "base": first.signed.hash().to_hex(), "directory": w.directory(8, pins)});
    assert_eq!(check_commit(&w.list, &held_after(&w.list, &first), &commit(next)).unwrap().directory.counter, 8);
}
