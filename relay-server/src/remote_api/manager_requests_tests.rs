use super::*;
use crate::remote_api::push_ingress::tests::Fixture;
use atem_client::{
    encoding::b64u,
    membership::{sign_entry, Action, HostNow, Member, MemberKind, Role, RolesChange},
    KeyId, KeyProvider,
};
use p256::ecdsa::{signature::Signer, Signature, SigningKey};
use serde_json::Value;

const ORIGIN: &str = "https://station.test";
const T0: u64 = 1_700_000_000_000;
/// The fixture's genesis manager, a phone.
const PHONE: [u8; 32] = [1; 32];
/// A Mac manager.
const DESK: [u8; 32] = [11; 32];
/// Enrolled viewers that ask to manage.
const TABLET: [u8; 32] = [6; 32];
const LAPTOP: [u8; 32] = [8; 32];

fn append(f: &mut Fixture, action: Action) {
    let clock = HostNow { wall_ms: f.created, mono_ms: 0, boot_id: "test".into() };
    let entry = sign_entry(&f.keys, &KeyId::new("manager"), f.log.draft("phone", f.created, &action)).unwrap();
    let next = f.log.evaluate_objects(&[entry.object().clone()], &clock);
    assert_eq!(next.appended, 1, "{:?}", next.stop);
    f.log = next.next;
}

fn add(f: &mut Fixture, device: &str, secret: [u8; 32]) {
    let auth = KeyId::new(device);
    let encryption = KeyId::new(format!("{device}-encryption"));
    f.keys.insert_p256(auth.clone(), &secret).unwrap();
    f.keys.insert_x25519(encryption.clone(), &[secret[0] + 1; 32]);
    let member = Member {
        device_id: device.into(),
        auth_key: f.keys.public_key(&auth).unwrap(),
        kind: MemberKind::Native { enc_key: f.keys.public_key(&encryption).unwrap(), roles: [Role::View].into() },
    };
    append(f, Action::Add { member });
}

/// "phone" and "desk" manage. "tablet" and "laptop" are enrolled viewers.
fn fixture() -> Fixture {
    let mut f = Fixture::new(T0 - 3_600_000);
    add(&mut f, "desk", DESK);
    append(&mut f, Action::SetRoles {
        device_id: "desk".into(),
        change: RolesChange::Native([Role::View, Role::Control, Role::Manage].into()),
    });
    add(&mut f, "tablet", TABLET);
    add(&mut f, "laptop", LAPTOP);
    f
}

fn sign<T: Serialize>(label: &[u8], body: T, secret: [u8; 32]) -> Signed<T> {
    let canonical = jcs(&serde_json::to_value(&body).unwrap()).unwrap();
    let sig: Signature = SigningKey::from_slice(&secret).unwrap().sign(&enc(&[label, canonical.as_bytes()]));
    let sig = sig.normalize_s().unwrap_or(sig);
    Signed { body, sig: b64u(&sig.to_bytes()) }
}

fn opening(manager: &str) -> [u8; 32] {
    [manager.len() as u8 + 40; 32]
}

fn request(f: &Fixture, target: (&str, [u8; 32]), created: u64) -> Signed<Request> {
    let commitments = ["desk", "phone"]
        .map(|m| (m.to_owned(), Hash32::of_enc(&[OPENING, &opening(m)]).to_hex()))
        .into();
    let body = Request {
        station: ORIGIN.into(),
        account: f.log.account_id().into(),
        genesis: f.log.genesis_hash().to_hex(),
        head: f.log.head().hash.to_hex(),
        id: b64u(&[target.1[0].wrapping_add((created % 251) as u8); 32]),
        target: target.0.into(),
        name: format!("{} of Hai", target.0),
        created,
        expires: created + 300_000,
        commitments,
    };
    sign(REQUEST, body, target.1)
}

/// A signed request from `target` with commitments for the fixture's managers, "desk" and "phone".
pub(crate) fn create_command(f: &Fixture, target: (&str, [u8; 32]), created: u64) -> Command {
    let r = request(f, target, created);
    Command::Create(r.body.id.clone(), r)
}

fn presence(f: &Fixture, device: (&str, [u8; 32]), at: u64, active: bool) -> Command {
    let body = Presence {
        station: ORIGIN.into(),
        account: f.log.account_id().into(),
        genesis: f.log.genesis_hash().to_hex(),
        device: device.0.into(),
        at,
        active,
    };
    Command::Presence(sign(PRESENCE, body, device.1))
}

fn seen_body(f: &Fixture, request: &Signed<Request>, device: &str, at: u64) -> Seen {
    Seen {
        station: ORIGIN.into(),
        account: f.log.account_id().into(),
        genesis: f.log.genesis_hash().to_hex(),
        request: digest(request).unwrap(),
        device: device.into(),
        at,
    }
}

fn seen(f: &Fixture, request: &Signed<Request>, device: (&str, [u8; 32]), at: u64) -> Command {
    Command::Seen(request.body.id.clone(), sign(SEEN, seen_body(f, request, device.0, at), device.1))
}

fn decision(request: &Signed<Request>, signer: (&str, [u8; 32]), answer: Answer) -> Command {
    let body = Decision { request: digest(request).unwrap(), signer: signer.0.into(), answer };
    Command::Decide(request.body.id.clone(), sign(DECISION, body, signer.1))
}

fn approve(manager: &str) -> Answer {
    Answer::Approve { opening: b64u(&opening(manager)) }
}

#[derive(Default)]
struct Station {
    records: BTreeMap<String, Record>,
    presence: BTreeMap<String, Desk>,
}

impl Station {
    fn run(&mut self, f: &Fixture, command: Command, now: u64) -> Result<Value, (StatusCode, Value)> {
        match apply(&mut self.records, &mut self.presence, &BTreeSet::new(), &f.log, ORIGIN, command, now) {
            Ok((StatusCode::OK, Json(body))) => Ok(body),
            Ok((status, Json(body))) | Err((status, Json(body))) => Err((status, body["error"]["code"].clone())),
        }
    }

    fn create(&mut self, f: &Fixture, request: &Signed<Request>, now: u64) {
        self.run(f, Command::Create(request.body.id.clone(), request.clone()), now).unwrap();
    }

    /// `(Station now, notify)` for the request, or none when the inbox doesn't list it.
    fn notify(&mut self, f: &Fixture, request: &Signed<Request>, now: u64) -> Option<(u64, Value)> {
        let inbox = self.run(f, Command::Inbox, now).unwrap();
        let row = inbox["requests"].as_array().unwrap().iter().find(|r| r["id"] == request.body.id.as_str())?;
        Some((inbox["now"].as_u64().unwrap(), row["notify"].clone()))
    }

    /// Whether a phone shows the notice at `now`, judged as clients do: against Station's `now`.
    fn phone_due(&mut self, f: &Fixture, request: &Signed<Request>, now: u64) -> bool {
        let (station_now, notify) = self.notify(f, request, now).unwrap();
        notify["mobile"].as_u64().is_some_and(|due| station_now >= due)
    }
}

const DESKTOP: (&str, [u8; 32]) = ("desk", DESK);

#[test]
fn an_active_desktop_is_notified_first_and_phones_at_sixty_seconds() {
    let f = fixture();
    let mut station = Station::default();
    station.run(&f, presence(&f, DESKTOP, T0 - 1_000, true), T0 - 1_000).unwrap();
    let r = request(&f, ("tablet", TABLET), T0);
    station.create(&f, &r, T0);
    for at in [T0 + 20_000, T0 + 40_000] {
        station.run(&f, presence(&f, DESKTOP, at, true), at).unwrap();
    }
    let (now, notify) = station.notify(&f, &r, T0 + 59_999).unwrap();
    assert_eq!(now, T0 + 59_999);
    assert_eq!(notify, json!({"desktop": T0, "mobile": T0 + 60_000}));
    assert!(!station.phone_due(&f, &r, T0 + 59_999));
    assert!(station.phone_due(&f, &r, T0 + 60_000));
}

#[test]
fn phones_are_notified_at_once_when_no_desktop_manager_is_active() {
    let f = fixture();
    let cases: [&dyn Fn(&mut Station); 4] = [
        &|_: &mut Station| {},
        // The last report ended its presence before the request.
        &|s: &mut Station| drop(s.run(&f, presence(&f, DESKTOP, T0 - 31_000, true), T0 - 31_000).unwrap()),
        &|s: &mut Station| {
            s.run(&f, presence(&f, DESKTOP, T0 - 5_000, true), T0 - 5_000).unwrap();
            s.run(&f, presence(&f, DESKTOP, T0 - 500, false), T0 - 500).unwrap();
        },
        // Only a current manager's presence counts.
        &|s: &mut Station| {
            let refused = s.run(&f, presence(&f, ("tablet", TABLET), T0 - 500, true), T0 - 500).unwrap_err();
            assert_eq!(refused, (StatusCode::BAD_REQUEST, json!("invalid_manager_request")));
        },
    ];
    for setup in cases {
        let mut station = Station::default();
        setup(&mut station);
        let r = request(&f, ("tablet", TABLET), T0);
        station.create(&f, &r, T0);
        assert_eq!(station.notify(&f, &r, T0).unwrap().1, json!({"desktop": T0, "mobile": T0}));
        // Stays due when a desktop arrives later: the phones were already told.
        station.run(&f, presence(&f, DESKTOP, T0 + 1_000, true), T0 + 1_000).unwrap();
        assert!(station.phone_due(&f, &r, T0 + 1_000));
    }
}

#[test]
fn phones_take_over_when_every_desktop_goes_away_before_sixty_seconds() {
    let f = fixture();
    let mut station = Station::default();
    station.run(&f, presence(&f, DESKTOP, T0 - 1_000, true), T0 - 1_000).unwrap();
    let r = request(&f, ("tablet", TABLET), T0);
    station.create(&f, &r, T0);
    assert!(!station.phone_due(&f, &r, T0 + 28_999));
    // No report since: presence ends at T0 + 29 s.
    assert_eq!(station.notify(&f, &r, T0 + 29_000).unwrap().1["mobile"], json!(T0 + 29_000));
    assert!(station.phone_due(&f, &r, T0 + 29_000));

    let mut station = Station::default();
    station.run(&f, presence(&f, DESKTOP, T0 - 1_000, true), T0 - 1_000).unwrap();
    station.create(&f, &r, T0);
    station.run(&f, presence(&f, DESKTOP, T0 + 10_000, false), T0 + 10_000).unwrap();
    assert_eq!(station.notify(&f, &r, T0 + 10_000).unwrap().1["mobile"], json!(T0 + 10_000));
}

#[test]
fn a_phone_notice_stays_due_when_the_desktop_returns_or_sees_it() {
    let f = fixture();
    let mut station = Station::default();
    station.run(&f, presence(&f, DESKTOP, T0 - 1_000, true), T0 - 1_000).unwrap();
    let r = request(&f, ("tablet", TABLET), T0);
    let quiet = request(&f, ("laptop", LAPTOP), T0);
    station.create(&f, &r, T0);
    station.create(&f, &quiet, T0);
    // Presence lapsed at T0 + 29 s, so phones are due; the desktop is back at 40 s.
    assert!(station.phone_due(&f, &r, T0 + 35_000));
    station.run(&f, presence(&f, DESKTOP, T0 + 40_000, true), T0 + 40_000).unwrap();
    assert_eq!(station.notify(&f, &r, T0 + 40_000).unwrap().1["mobile"], json!(T0 + 29_000));
    assert_eq!(station.notify(&f, &quiet, T0 + 40_000).unwrap().1["mobile"], json!(T0 + 29_000));
    station.run(&f, seen(&f, &r, DESKTOP, T0 + 41_000), T0 + 41_000).unwrap();
    assert!(station.phone_due(&f, &r, T0 + 41_000));
    assert_eq!(station.records[&r.body.id].routing.mobile, Some(T0 + 29_000));

    // A request accepted while the desktop is active again waits the full 60 s.
    let later = request(&f, ("tablet", TABLET), T0 + 400_000);
    station.run(&f, presence(&f, DESKTOP, T0 + 399_000, true), T0 + 399_000).unwrap();
    station.create(&f, &later, T0 + 400_000);
    assert_eq!(station.notify(&f, &later, T0 + 400_000).unwrap().1["mobile"], json!(T0 + 460_000));
}

#[test]
fn the_schedule_starts_when_station_accepts_the_request() {
    let f = fixture();
    // The requester's clock runs 20 s behind Station's.
    let behind = request(&f, ("tablet", TABLET), T0 - 20_000);
    let mut station = Station::default();
    station.run(&f, presence(&f, DESKTOP, T0 - 1_000, true), T0 - 1_000).unwrap();
    station.create(&f, &behind, T0);
    station.run(&f, presence(&f, DESKTOP, T0 + 20_000, true), T0 + 20_000).unwrap();
    station.run(&f, presence(&f, DESKTOP, T0 + 40_000, true), T0 + 40_000).unwrap();
    assert_eq!(station.notify(&f, &behind, T0 + 40_000).unwrap().1, json!({"desktop": T0, "mobile": T0 + 60_000}));
    assert!(!station.phone_due(&f, &behind, T0 + 59_999));
    assert!(station.phone_due(&f, &behind, T0 + 60_000));

    let mut station = Station::default();
    station.create(&f, &behind, T0);
    assert_eq!(station.notify(&f, &behind, T0).unwrap().1, json!({"desktop": T0, "mobile": T0}));
}

#[test]
fn an_away_report_ends_presence_after_the_desktop_clock_steps_back() {
    let f = fixture();
    let mut station = Station::default();
    // The desktop's clock ran 20 s fast, then was corrected.
    station.run(&f, presence(&f, DESKTOP, T0 + 19_000, true), T0 - 1_000).unwrap();
    let r = request(&f, ("tablet", TABLET), T0);
    station.create(&f, &r, T0);
    assert_eq!(station.run(&f, presence(&f, DESKTOP, T0 + 5_000, false), T0 + 5_000).unwrap(), json!({"until": T0 + 5_000}));
    assert_eq!(station.notify(&f, &r, T0 + 5_000).unwrap().1["mobile"], json!(T0 + 5_000));
    // An older active report is still refused, and a later away report can't move the end.
    let stale = (StatusCode::CONFLICT, json!("manager_presence_stale"));
    assert_eq!(station.run(&f, presence(&f, DESKTOP, T0 + 9_000, true), T0 + 9_000).unwrap_err(), stale);
    station.run(&f, presence(&f, DESKTOP, T0 + 10_000, false), T0 + 10_000).unwrap();
    assert_eq!(station.presence["desk"], Desk { at: T0 + 19_000, until: T0 + 5_000 });
    assert_eq!(station.notify(&f, &r, T0 + 10_000).unwrap().1["mobile"], json!(T0 + 5_000));
    station.run(&f, presence(&f, DESKTOP, T0 + 20_000, true), T0 + 20_000).unwrap();
    assert!(station.phone_due(&f, &r, T0 + 20_000));
}

#[test]
fn names_with_control_or_format_characters_are_refused() {
    let f = fixture();
    let mut station = Station::default();
    for name in ["Hai\u{200b}", "\u{202e}iaH", "Hai\u{e0001}", "Hai\u{1d173}", "Hai\u{7}", "Hai\u{ad}s"] {
        let mut body = request(&f, ("tablet", TABLET), T0).body;
        body.name = name.into();
        let signed = sign(REQUEST, body, TABLET);
        let refused = station.run(&f, Command::Create(signed.body.id.clone(), signed), T0).unwrap_err();
        assert_eq!(refused, (StatusCode::BAD_REQUEST, json!("invalid_manager_request")), "{name:?}");
    }
    // ZWJ is Cf too, so emoji sequences joined by it are refused as on the clients.
    let mut body = request(&f, ("tablet", TABLET), T0).body;
    body.name = "Hai’s iPhone 👩\u{200d}💻".into();
    let signed = sign(REQUEST, body, TABLET);
    assert!(station.run(&f, Command::Create(signed.body.id.clone(), signed), T0).is_err());
    let mut body = request(&f, ("tablet", TABLET), T0).body;
    body.name = "Hai’s iPhone 📱".into();
    station.create(&f, &sign(REQUEST, body, TABLET), T0);
}

#[test]
fn a_seen_before_sixty_seconds_keeps_the_request_off_phones() {
    let f = fixture();
    let mut station = Station::default();
    station.run(&f, presence(&f, DESKTOP, T0 - 1_000, true), T0 - 1_000).unwrap();
    let r = request(&f, ("tablet", TABLET), T0);
    let late = request(&f, ("laptop", LAPTOP), T0);
    station.create(&f, &r, T0);
    station.create(&f, &late, T0);
    station.run(&f, presence(&f, DESKTOP, T0 + 25_000, true), T0 + 25_000).unwrap();
    station.run(&f, presence(&f, DESKTOP, T0 + 50_000, true), T0 + 50_000).unwrap();
    assert_eq!(station.run(&f, seen(&f, &r, DESKTOP, T0 + 59_999), T0 + 59_999).unwrap(), json!({"seen": T0 + 59_999}));
    // Seen is not a decision: the request stays listed and every desktop still notifies.
    assert_eq!(station.notify(&f, &r, T0 + 60_000).unwrap().1, json!({"desktop": T0, "mobile": null}));
    assert!(station.phone_due(&f, &late, T0 + 60_000));
    // A seen at 60 s comes after phones were due, so it doesn't withdraw their notice.
    station.run(&f, seen(&f, &late, DESKTOP, T0 + 60_000), T0 + 60_000).unwrap();
    assert_eq!(station.notify(&f, &late, T0 + 60_001).unwrap().1["mobile"], json!(T0 + 60_000));
    // A phone's seen counts too, and a repeat keeps the first time.
    assert_eq!(station.run(&f, seen(&f, &r, ("phone", PHONE), T0 + 61_000), T0 + 61_000).unwrap(), json!({"seen": T0 + 61_000}));
    assert_eq!(station.run(&f, seen(&f, &r, DESKTOP, T0 + 62_000), T0 + 62_000).unwrap(), json!({"seen": T0 + 59_999}));
}

#[test]
fn presence_and_seen_are_signed_reports_from_current_managers() {
    let f = fixture();
    let mut station = Station::default();
    station.run(&f, presence(&f, DESKTOP, T0 - 1_000, true), T0 - 1_000).unwrap();
    let r = request(&f, ("tablet", TABLET), T0);
    let other = request(&f, ("laptop", LAPTOP), T0);
    station.create(&f, &r, T0);
    station.create(&f, &other, T0);
    let now = T0 + 5_000;
    let id = || r.body.id.clone();
    let bad = (StatusCode::BAD_REQUEST, json!("invalid_manager_request"));
    let resigned = |edit: &dyn Fn(&mut Seen)| {
        let mut body = seen_body(&f, &r, "desk", now);
        edit(&mut body);
        Command::Seen(id(), sign(SEEN, body, DESK))
    };
    for refused in [
        // The requester can't see its own request away, and a manager can't sign for another.
        seen(&f, &r, ("tablet", TABLET), now),
        Command::Seen(id(), sign(SEEN, seen_body(&f, &r, "desk", now), PHONE)),
        // Another request's digest, Station, account or list.
        Command::Seen(id(), sign(SEEN, seen_body(&f, &other, "desk", now), DESK)),
        resigned(&|s| s.station = "https://other.test".into()),
        resigned(&|s| s.account = "other-account".into()),
        resigned(&|s| s.genesis = Hash32([3; 32]).to_hex()),
    ] {
        assert_eq!(station.run(&f, refused, now).unwrap_err(), bad);
    }
    let mut forged = sign(SEEN, seen_body(&f, &r, "desk", now), DESK);
    forged.sig = b64u(&[7; 64]);
    assert_eq!(station.run(&f, Command::Seen(id(), forged), now).unwrap_err(), bad);
    let skew = (StatusCode::BAD_REQUEST, json!("manager_clock_skew"));
    assert_eq!(station.run(&f, seen(&f, &r, DESKTOP, now - 30_001), now).unwrap_err(), skew);
    assert_eq!(station.run(&f, seen(&f, &r, DESKTOP, now + 30_001), now).unwrap_err(), skew);
    assert_eq!(station.notify(&f, &r, now).unwrap().1["mobile"], json!(T0 + 60_000));
    station.run(&f, seen(&f, &r, DESKTOP, now - 30_000), now).unwrap();
    assert_eq!(station.notify(&f, &r, now).unwrap().1["mobile"], Value::Null);

    // A replayed or older presence report can't extend presence.
    let report = presence(&f, DESKTOP, now, true);
    let Command::Presence(signed) = &report else { unreachable!() };
    let replay = Command::Presence(signed.clone());
    assert_eq!(station.run(&f, report, now).unwrap(), json!({"until": now + 30_000}));
    let stale = (StatusCode::CONFLICT, json!("manager_presence_stale"));
    assert_eq!(station.run(&f, replay, now + 20_000).unwrap_err(), stale);
    assert_eq!(station.run(&f, presence(&f, DESKTOP, now - 1, true), now + 20_000).unwrap_err(), stale);
    assert_eq!(station.run(&f, presence(&f, DESKTOP, now + 40_000, true), now).unwrap_err(), skew);
    let mut wrong = presence(&f, DESKTOP, now + 1, true);
    if let Command::Presence(signed) = &mut wrong {
        signed.body.station = "https://other.test".into();
    }
    assert_eq!(station.run(&f, wrong, now).unwrap_err(), bad);
    assert_eq!(station.presence["desk"], Desk { at: now, until: now + 30_000 });
}

#[test]
fn a_demoted_desktops_presence_no_longer_counts() {
    let mut f = fixture();
    let mut station = Station::default();
    station.run(&f, presence(&f, DESKTOP, T0 - 1_000, true), T0 - 1_000).unwrap();
    append(&mut f, Action::SetRoles { device_id: "desk".into(), change: RolesChange::Native([Role::View].into()) });
    let r = request(&f, ("tablet", TABLET), T0);
    let mut only_phone = r.body.clone();
    only_phone.commitments.remove("desk");
    let r = sign(REQUEST, only_phone, TABLET);
    station.create(&f, &r, T0);
    assert_eq!(station.notify(&f, &r, T0).unwrap().1["mobile"], json!(T0));
}

#[test]
fn decided_cancelled_expired_and_changed_requests_close_their_notices() {
    let mut f = fixture();
    let mut station = Station::default();
    let approved = request(&f, ("tablet", TABLET), T0);
    let cancelled = request(&f, ("laptop", LAPTOP), T0);
    station.create(&f, &approved, T0);
    station.create(&f, &cancelled, T0);
    station.run(&f, decision(&approved, DESKTOP, approve("desk")), T0 + 1_000).unwrap();
    station.run(&f, decision(&cancelled, ("laptop", LAPTOP), Answer::Cancel {}), T0 + 1_000).unwrap();
    let closed = (StatusCode::CONFLICT, json!("manager_request_changed"));
    for r in [&approved, &cancelled] {
        assert!(station.notify(&f, r, T0 + 2_000).is_none());
        assert_eq!(station.run(&f, seen(&f, r, DESKTOP, T0 + 2_000), T0 + 2_000).unwrap_err(), closed);
    }

    let denied = request(&f, ("laptop", LAPTOP), T0 + 3_000);
    station.create(&f, &denied, T0 + 3_000);
    station.run(&f, decision(&denied, ("phone", PHONE), Answer::Deny {}), T0 + 4_000).unwrap();
    assert!(station.notify(&f, &denied, T0 + 5_000).is_none());

    let expiring = request(&f, ("laptop", LAPTOP), T0 + 6_000);
    station.create(&f, &expiring, T0 + 6_000);
    let end = expiring.body.expires;
    assert!(station.notify(&f, &expiring, end - 1).is_some());
    let inbox = station.run(&f, Command::Inbox, end).unwrap();
    assert_eq!((inbox["requests"].as_array().unwrap().len(), &inbox["recently_expired"]), (0, &json!(true)));
    let gone = (StatusCode::GONE, json!("manager_request_expired"));
    assert_eq!(station.run(&f, seen(&f, &expiring, DESKTOP, end), end).unwrap_err(), gone);

    let open = request(&f, ("laptop", LAPTOP), end);
    station.create(&f, &open, end);
    add(&mut f, "watch", [13; 32]);
    assert!(station.notify(&f, &open, end + 1).is_none());
    assert_eq!(station.run(&f, seen(&f, &open, DESKTOP, end + 1), end + 1).unwrap_err(), closed);
}

/// Only a manager's explicit decision with the code's opening approves. Presence and
/// seen, the reports a notice or an agent's Always allow path could make, never decide.
#[test]
fn only_a_managers_opening_of_the_code_approves() {
    let f = fixture();
    let mut station = Station::default();
    let r = request(&f, ("tablet", TABLET), T0);
    station.create(&f, &r, T0);
    station.run(&f, presence(&f, DESKTOP, T0 + 1_000, true), T0 + 1_000).unwrap();
    station.run(&f, seen(&f, &r, DESKTOP, T0 + 1_000), T0 + 1_000).unwrap();
    let get = || Command::Get(r.body.id.clone());
    let receipt = station.run(&f, get(), T0 + 1_000).unwrap();
    // Routing stays on Station: the receipt is exactly the signed request and decision.
    assert_eq!(receipt, json!({"request": r, "decision": null}));
    let bad = (StatusCode::BAD_REQUEST, json!("invalid_manager_request"));
    for refused in [
        decision(&r, DESKTOP, approve("phone")),
        decision(&r, DESKTOP, Answer::Approve { opening: b64u(&[0; 32]) }),
        decision(&r, ("tablet", TABLET), approve("desk")),
        decision(&r, ("phone", PHONE), Answer::Cancel {}),
    ] {
        assert_eq!(station.run(&f, refused, T0 + 2_000).unwrap_err(), bad);
    }
    assert!(serde_json::from_value::<Answer>(json!({"action": "approve"})).is_err());
    assert!(serde_json::from_value::<Answer>(json!({"action": "always_allow"})).is_err());
    assert_eq!(station.run(&f, get(), T0 + 2_000).unwrap()["decision"], Value::Null);
    station.run(&f, decision(&r, ("phone", PHONE), approve("phone")), T0 + 3_000).unwrap();
    assert_eq!(station.run(&f, get(), T0 + 3_000).unwrap()["decision"]["body"]["answer"]["action"], "approve");
}

#[tokio::test]
#[ignore = "requires isolated Postgres"]
async fn postgres_routing_is_shared_by_replicas_and_survives_restart() {
    use crate::remote_api::recovery::{Operation, RecoveryStore};
    use crate::test_database::TestDatabase;
    use sqlx::PgPool;

    async fn at(pool: &PgPool, f: &Fixture, command: Command, now: u64) -> Result<Value, (StatusCode, Value)> {
        let mut tx = pool.begin().await.unwrap();
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(f.log.genesis_hash().to_hex())
            .execute(&mut *tx)
            .await
            .unwrap();
        let (status, Json(body)) = database(&mut *tx, &f.log, ORIGIN, command, now).await.unwrap();
        tx.commit().await.unwrap();
        match status {
            StatusCode::OK => Ok(body),
            status => Err((status, body["error"]["code"].clone())),
        }
    }
    async fn mobile(pool: &PgPool, f: &Fixture, r: &Signed<Request>, now: u64) -> Option<Value> {
        let inbox = at(pool, f, Command::Inbox, now).await.unwrap();
        assert_eq!(inbox["now"], json!(now));
        let rows = inbox["requests"].as_array().unwrap();
        rows.iter().find(|row| row["id"] == r.body.id.as_str()).map(|row| row["notify"]["mobile"].clone())
    }

    let database_ = TestDatabase::migrated("RECOVERY_TEST_DATABASE_URL", 2).await;
    let f = fixture();
    let store = RecoveryStore::postgres(database_.pool.clone());
    f.publish_for(&store, "alice").await;
    let (a, b) = (database_.pool.clone(), database_.reconnect(2).await);
    let watched = request(&f, ("tablet", TABLET), T0);
    let unseen = request(&f, ("laptop", LAPTOP), T0);

    // Presence reported on one replica routes a request created on the other.
    at(&a, &f, presence(&f, DESKTOP, T0 - 1_000, true), T0 - 1_000).await.unwrap();
    for r in [&watched, &unseen] {
        at(&b, &f, Command::Create(r.body.id.clone(), r.clone()), T0).await.unwrap();
    }
    at(&b, &f, presence(&f, DESKTOP, T0 + 25_000, true), T0 + 25_000).await.unwrap();
    at(&a, &f, presence(&f, DESKTOP, T0 + 50_000, true), T0 + 50_000).await.unwrap();
    assert_eq!(mobile(&a, &f, &unseen, T0 + 59_999).await, Some(json!(T0 + 60_000)));

    // Both managers' seens race on separate replicas; neither is lost.
    let (desk, phone) = tokio::join!(
        at(&a, &f, seen(&f, &watched, DESKTOP, T0 + 59_999), T0 + 59_999),
        at(&b, &f, seen(&f, &watched, ("phone", PHONE), T0 + 59_999), T0 + 59_999),
    );
    assert_eq!((desk.unwrap(), phone.unwrap()), (json!({"seen": T0 + 59_999}), json!({"seen": T0 + 59_999})));
    let stale = at(&b, &f, presence(&f, DESKTOP, T0 + 50_000, true), T0 + 55_000).await.unwrap_err();
    assert_eq!(stale, (StatusCode::CONFLICT, json!("manager_presence_stale")));
    drop((a, b));

    let restarted = database_.reconnect(1).await;
    assert_eq!(mobile(&restarted, &f, &watched, T0 + 60_000).await, Some(Value::Null));
    assert_eq!(mobile(&restarted, &f, &unseen, T0 + 60_000).await, Some(json!(T0 + 60_000)));
    let saved: Value = sqlx::query_scalar(
        "SELECT record->'routing' FROM station_manager_requests WHERE request_id=$1")
        .bind(&watched.body.id)
        .fetch_one(&restarted)
        .await
        .unwrap();
    assert_eq!(saved, json!({"received": T0, "desktop": true, "mobile": null,
        "seen": {"desk": T0 + 59_999, "phone": T0 + 59_999}}));
    // A presence report fixes, on every open request, a due time phones may have shown.
    at(&restarted, &f, presence(&f, DESKTOP, T0 + 60_500, true), T0 + 60_500).await.unwrap();
    let saved: Value = sqlx::query_scalar(
        "SELECT record->'routing'->'mobile' FROM station_manager_requests WHERE request_id=$1")
        .bind(&unseen.body.id)
        .fetch_one(&restarted)
        .await
        .unwrap();
    assert_eq!(saved, json!(T0 + 60_000));

    // A decision closes the request on every replica; an away desktop sends the next one to phones at once.
    at(&restarted, &f, decision(&unseen, ("phone", PHONE), approve("phone")), T0 + 61_000).await.unwrap();
    assert_eq!(mobile(&database_.pool, &f, &unseen, T0 + 61_000).await, None);
    let closed = at(&database_.pool, &f, seen(&f, &unseen, DESKTOP, T0 + 61_000), T0 + 61_000).await.unwrap_err();
    assert_eq!(closed, (StatusCode::CONFLICT, json!("manager_request_changed")));
    at(&restarted, &f, presence(&f, DESKTOP, T0 + 62_000, false), T0 + 62_000).await.unwrap();
    let next = request(&f, ("laptop", LAPTOP), T0 + 63_000);
    at(&database_.pool, &f, Command::Create(next.body.id.clone(), next.clone()), T0 + 63_000).await.unwrap();
    assert_eq!(mobile(&restarted, &f, &next, T0 + 63_000).await, Some(json!(T0 + 63_000)));

    // Expiry closes it too, and collection removes past requests and presence.
    let end = watched.body.expires;
    assert_eq!(mobile(&restarted, &f, &watched, end).await, None);
    let gone = at(&restarted, &f, seen(&f, &watched, DESKTOP, end), end).await.unwrap_err();
    assert_eq!(gone, (StatusCode::GONE, json!("manager_request_expired")));
    let reply = store.perform(&f.log.genesis_hash().to_hex(), "mallory", Operation::ManagerRequest {
        origin: ORIGIN.into(), command: Command::Inbox }).await;
    assert_eq!(reply.0, StatusCode::NOT_FOUND);
    store.collect_expired().await.unwrap();
    for table in ["station_manager_requests", "station_manager_presence"] {
        let rows: i64 = sqlx::query_scalar(&format!("SELECT count(*) FROM {table}"))
            .fetch_one(&restarted)
            .await
            .unwrap();
        assert_eq!(rows, 0, "{table}");
    }
    drop((store, restarted));
    database_.cleanup().await;
}

/// Shared with native-remote's and Android's routing tests: SHA-256 of each signing input.
#[test]
fn presence_and_seen_signing_inputs_match_the_shared_vector() {
    let (account, genesis) = ("account-test".to_owned(), "ab".repeat(32));
    let presence = Presence { station: ORIGIN.into(), account: account.clone(), genesis: genesis.clone(),
        device: "desk".into(), at: T0, active: true };
    let seen = Seen { station: ORIGIN.into(), account, genesis, request: "cd".repeat(32), device: "desk".into(),
        at: T0 + 59_999 };
    let digest = |label: &[u8], body: Value| Hash32::of_enc(&[label, jcs(&body).unwrap().as_bytes()]).to_hex();
    assert_eq!(digest(PRESENCE, serde_json::to_value(&presence).unwrap()),
        "b20d12619159032cd9987735e9dfc5233673c9919c1327b9627f71e5e6433789");
    assert_eq!(digest(SEEN, serde_json::to_value(&seen).unwrap()),
        "f872abb1339b8216f90c1bc04502b95e94af1d68de3fd0a0a7f2d6187ed11a91");
}
