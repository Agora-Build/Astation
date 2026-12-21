#!/usr/bin/env python3
"""Astation #64: the remaining actual-runtime routing matrix, end to end (NON-PRODUCTION).

    python3 scripts/routing-matrix/run.py [--keep] [--only s1,s4,s2,s3]

Starts an isolated two-replica Station (station.py: throwaway Postgres and Redis,
the loopback issuer, a TCP front) and a disposable actual Atem host (host.py: the
installed release binary with its own HOME and runtime), then drives the native
phone code with software keys (native-remote RoutingMatrixLiveTests) as the
host's sole manager and as an independent controller. No Mac/Astation app is
involved: the manager is only online while pairing or signing a removal.

Scenarios, in this order (the expiry wait reuses the room the restart rebuilt):
  s1  all relay replicas stopped, the Redis directory flushed, both restarted on
      the retained Postgres: the host re-proves its route and a fresh controller
      recovers the original receipt (the turn completed during the outage).
  s4  push: an approval's sealed hint ACKed before a second full restart, a
      second approval opened during the outage (resent until ACKed after the
      host re-proves), both answered after it (resolved hints ACKed), and the
      prompt's receipt recovered.
  s2  a: the room passes its 600 s ownerless deadline with the host live and no
      fixture action (the sweep's heartbeat keeps it); an approval crosses it.
      b: its TTL then runs out (Redis deletes the room; the fixture only
      shortens the TTL, never rewrites the room) and the next sweep republishes
      it from the durable binding with the host's socket untouched; an
      approval and a prompt receipt cross the repair.
  s3  removal while the host's route proof is in flight (held by the front):
      refused at admission; then the host is re-paired (a replacement
      generation) and removed again with a controller channel open on the other
      replica: no reply crosses the old binding after the commit.

Every action and observation lands in RM_ROOT/logs (observations.jsonl,
front.log with the relay control ops, phone.log, host-runtime.out, relay-*.log,
matrix.log). Without --keep, everything started is stopped and RM_ROOT removed
after the logs are copied to RM_EVIDENCE (default /private/tmp/rm64-evidence-<time>).
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
NATIVE = REPO / "native-remote"
RESULTS = []


def now():
    return time.strftime("%H:%M:%S", time.gmtime()) + ".%03dZ" % (int(time.time() * 1000) % 1000)


class Matrix:
    def __init__(self, root):
        self.root = root
        self.env = dict(os.environ, RM_ROOT=str(root))
        self.swift_runs = 0

    def log(self, message):
        line = f"{now()} matrix: {message}"
        print(line, flush=True)
        with open(self.root / "logs" / "matrix.log", "a") as out:
            out.write(line + "\n")

    def tool(self, script, *args, check=True):
        result = subprocess.run([sys.executable, str(HERE / script)] + list(args), env=self.env,
                                capture_output=True, text=True)
        for line in (result.stdout + result.stderr).strip().splitlines():
            print("   " + line, flush=True)
        if check and result.returncode != 0:
            raise SystemExit(f"{script} {' '.join(args)} failed ({result.returncode})")
        return result.stdout

    def station(self, *args):
        return self.tool("station.py", *args)

    def host(self, *args, check=True):
        return self.tool("host.py", *args, check=check)

    def snapshot(self, label):
        record = json.loads(self.tool("observe.py", "snapshot", label).strip().splitlines()[-1])
        return record

    def swift(self, test, tag=None, **extra):
        self.swift_runs += 1
        env = dict(self.env, **{k: str(v) for k, v in extra.items()})
        if tag:
            env["RM_TAG"] = tag
        self.log(f"phone step {test} {tag or ''}")
        out_path = self.root / "logs" / f"swift-{self.swift_runs:02d}-{test}.log"
        with open(out_path, "w") as out:
            result = subprocess.run(["swift", "test", "--skip-build", "--filter", f"RoutingMatrixLiveTests/{test}"],
                                    cwd=NATIVE, env=env, stdout=out, stderr=subprocess.STDOUT)
        text = out_path.read_text(errors="replace")
        for line in text.splitlines():
            if " phone: " in line and "registry applied" not in line:
                print("   " + (line if len(line) < 400 else line[:400] + "…"), flush=True)
        if result.returncode != 0 or " passed (" not in text:
            failures = [line for line in text.splitlines() if "error" in line.lower()][:10]
            raise SystemExit(f"phone step {test} failed: {failures}")

    def front_lines(self):
        return (self.root / "logs" / "front.log").read_text(errors="replace").splitlines()

    def wait_front(self, pattern, after, seconds):
        deadline = time.time() + seconds
        while time.time() < deadline:
            for line in self.front_lines()[after:]:
                if re.search(pattern, line):
                    return line
            time.sleep(0.5)
        raise SystemExit(f"no front line matching {pattern!r} within {seconds}s")

    def mark(self):
        return len(self.front_lines())

    def fake_events(self):
        path = self.root / "host" / "fake" / "rm64" / "events"
        return path.read_text().splitlines() if path.exists() else []

    def result(self, scenario, outcome, evidence):
        RESULTS.append({"scenario": scenario, "outcome": outcome, "evidence": evidence})
        self.log(f"RESULT {scenario}: {outcome} {json.dumps(evidence, sort_keys=True)}")


def setup(m):
    m.log(f"run directory {m.root}")
    m.station("up")
    m.host("setup")
    m.host("runtime", "start")
    m.swift("testStep1PairHost")
    m.host("launch")
    deadline = time.time() + 120
    while time.time() < deadline:
        record = m.snapshot("baseline")
        out = (m.root / "logs" / "host-runtime.out").read_text(errors="replace")
        if record["routes"] and "launched ses-" in out:
            break
        time.sleep(2)
    else:
        raise SystemExit("the host did not bind its route")
    m.log(f"baseline: host bound {record['routes']}; manager offline from here on")


def full_restart(m, during_outage=None, outage_seconds=10):
    """Stop both replicas, flush the ephemeral directory, keep Postgres, restart both."""
    mark = m.mark()
    m.station("relays", "stop", "all")
    m.station("directory", "flush")
    outage = m.snapshot("all relays stopped, directory flushed")
    if during_outage:
        during_outage()
    time.sleep(outage_seconds)
    started = time.time()
    m.station("relays", "start", "all")
    line = m.wait_front(r"station->host relay host_route_ok", mark, 240)
    proved = time.time()
    after = m.snapshot("after full restart")
    return outage, after, line, round(proved - started, 1)


def scenario_s1(m):
    m.log("=== s1: all relay replicas restarted with a fresh directory, durable Postgres retained, no Mac")
    m.swift("testStep2SubmitPrompt", "s1")
    before = m.snapshot("s1 before restart")
    inputs_before = [e for e in m.fake_events() if e.startswith("input")]
    outage, after, line, seconds = full_restart(m, during_outage=lambda: m.host("fake", "complete"))
    m.swift("testStep3RecoverReceipt", "s1", RM_EXPECT="completed")
    inputs_after = [e for e in m.fake_events() if e.startswith("input")]
    route_before = next(iter(before["routes"].values()))
    route_after = next(iter(after["routes"].values()))
    ok = (route_before["conn"] != route_after["conn"] and outage["room"] in ({}, {"ttl": "-2", "atems": {}})
          and len(inputs_after) == len(inputs_before))
    m.result("s1", "pass" if ok else "fail", {
        "binding_before": route_before, "binding_after": route_after, "reproved_after_restart_s": seconds,
        "verdict": line, "directory_during_outage": outage["room"], "replicas_after": after["replicas_live"],
        "agent_inputs_before_after": [len(inputs_before), len(inputs_after)],
        "recovered": (m.root / "phone" / "recovered-s1").read_text()[:600],
    })


def scenario_s4(m):
    m.log("=== s4: receipt and signed sealed-push ingress ACKs across a full restart")
    mark = m.mark()
    m.swift("testStepOpenApproval", "p1", RM_ASK="1")
    first = (m.root / "phone" / "approval-p1").read_text().split()
    ack = m.wait_front(rf"push_ack .*hint:open:{first[1]}", mark, 30)
    mark = m.mark()
    outage, after, line, seconds = full_restart(m, during_outage=lambda: m.host("fake", "ask", "2", "Bash"),
                                                outage_seconds=25)
    # The approval opened during the outage: its hint goes out on the re-proved route.
    late = m.wait_front(r"host->station relay push_hint .*approval:open:", mark, 60)
    second_id = re.search(r"approval:open:([0-9a-f-]{36})", late).group(1)
    late_ack = m.wait_front(rf"push_ack .*hint:open:{second_id}", mark, 30)
    (m.root / "phone" / "approval-p1b").write_text(f"{first[0]} {second_id}")
    mark = m.mark()
    m.swift("testStepAnswerApproval", "p1")
    m.swift("testStepAnswerApproval", "p1b")
    resolved = [m.wait_front(rf"push_ack .*hint:resolved:{a}", mark, 30) for a in (first[1], second_id)]
    m.host("fake", "complete")
    time.sleep(1)
    m.swift("testStep3RecoverReceipt", "p1", RM_EXPECT="completed")
    events = json.loads("[" + ",".join(m.tool("observe.py", "push").strip().splitlines()) + "]")
    durable = [e for e in events if e["approval_id"] in (first[1], second_id)]
    kinds = {(e["approval_id"], e["state"]) for e in durable if e["code"] == "accepted"}
    ok = kinds == {(a, st) for a in (first[1], second_id) for st in ("open", "resolved")}
    m.result("s4", "pass" if ok else "fail", {
        "ack_before_restart": ack, "reproved_after_restart_s": seconds, "verdict": line,
        "hint_opened_during_outage": late, "its_ack_after_reproof": late_ack, "resolved_acks": resolved,
        "durable_push_events": durable,
        "recovered": (m.root / "phone" / "recovered-p1").read_text()[:600],
    })


def poll(m, label):
    return json.loads(subprocess.run([sys.executable, str(HERE / "observe.py"), "snapshot", label],
                                     env=m.env, capture_output=True, text=True).stdout.strip())


def host_sockets(m):
    return len([line for line in m.front_lines() if "GET /ws?role=atem" in line])


def approval_round(m, tag, ask):
    """Open an approval (its hint ACKed), answer it (resolved hint ACKed), complete the turn, recover the receipt."""
    mark = m.mark()
    m.swift("testStepOpenApproval", tag, RM_ASK=str(ask))
    approval = (m.root / "phone" / f"approval-{tag}").read_text().split()[1]
    opened = m.wait_front(rf"push_ack .*hint:open:{approval}", mark, 30)
    return approval, opened


def finish_approval(m, tag, approval):
    mark = m.mark()
    m.swift("testStepAnswerApproval", tag)
    resolved = m.wait_front(rf"push_ack .*hint:resolved:{approval}", mark, 30)
    m.host("fake", "complete")
    time.sleep(1)
    m.swift("testStep3RecoverReceipt", tag, RM_EXPECT="completed")
    return resolved, (m.root / "phone" / f"recovered-{tag}").read_text()[:600]


def scenario_s2(m):
    m.log("=== s2a: the room passes its 600 s ownerless deadline with the host route live; no fixture action")
    start = m.snapshot("s2 start")
    route = next(iter(start["routes"].values()))
    created = int(start["room"]["created_at"])
    sockets = host_sockets(m)
    m.log(f"room created_at {created} (age {start['room'].get('age_s')} s); ownerless deadline at age 600, "
          f"sweeps every 60 s; waiting past age 670")
    approval = None
    last_snapshot = 0
    rooms = []
    while time.time() - created < 670:
        if approval is None and time.time() - created > 540:
            approval, opened = approval_round(m, "p2", 3)
        if time.time() - last_snapshot > 60:
            m.snapshot(f"s2a waiting, room age {int(time.time() - created)} s")
            last_snapshot = time.time()
        record = poll(m, "s2a poll")
        rooms.append((record["at"], record["room"].get("age_s"), record["room"].get("ttl")))
        if record["room"].get("created_at") != str(created):
            raise SystemExit(f"the room changed before its deadline: {record['room']}")
        time.sleep(5)
    past = m.snapshot("s2a past the ownerless deadline")
    route_past = next(iter(past["routes"].values()))
    refreshed = [r for r in rooms if r[1] and r[1] > 600]
    resolved, recovered = finish_approval(m, "p2", approval)
    ok = (route_past["conn"] == route["conn"] and host_sockets(m) == sockets
          and past["room"].get("created_at") == str(created) and past["room"]["atems"]
          and int(past["room"]["ttl"]) > 0)
    m.result("s2a", "pass" if ok else "fail", {
        "binding_before": route, "binding_after": route_past, "room_before": start["room"],
        "room_past_deadline": past["room"], "age_ttl_polls_past_600": refreshed[:3] + refreshed[-2:],
        "host_socket_reconnects": host_sockets(m) - sockets, "approval_opened_before_deadline": opened,
        "resolved_ack_after_deadline": resolved, "recovered": recovered,
    })

    m.log("=== s2b: the room's TTL runs out (Redis deletes it); the sweep republishes it from the durable binding")
    sockets = host_sockets(m)
    before = m.snapshot("s2b before lapse")
    m.station("directory", "lapse")
    gone = None
    republished = None
    deadline = time.time() + 150
    while time.time() < deadline:
        record = poll(m, "s2b poll")
        if not record["room"].get("created_at"):
            gone = gone or record
        elif record["room"]["created_at"] != before["room"]["created_at"]:
            republished = record
            break
        time.sleep(1)
    if not republished:
        raise SystemExit(f"the room was not republished (gone {bool(gone)})")
    gone_at = gone["at"] if gone else "not sampled"
    m.log(f"room gone at {gone_at}, republished at {republished['at']}: {republished['room']}")
    after = m.snapshot("s2b after the sweep")
    approval, opened = approval_round(m, "p3", 4)
    resolved, recovered = finish_approval(m, "p3", approval)
    route_before = next(iter(before["routes"].values()))
    route_after = next(iter(after["routes"].values()))
    held = republished["room"]["atems"].get(next(iter(before["routes"])), "").split("|")[0]
    ok = (route_after["conn"] == route_before["conn"] == held and host_sockets(m) == sockets)
    m.result("s2b", "pass" if ok else "fail", {
        "binding_before": route_before, "binding_after": route_after, "room_before": before["room"],
        "room_gone_at": gone_at, "room_republished": {"at": republished["at"], **republished["room"]},
        "host_socket_reconnects": host_sockets(m) - sockets, "approval_after_repair": opened,
        "resolved_ack": resolved, "recovered": recovered,
    })


def scenario_s3(m):
    m.log("=== s3a: removal while the host's route proof is in flight")
    mark = m.mark()
    before = m.snapshot("s3a before")
    m.swift("testStepRemoveWhileProofPending")
    time.sleep(45)
    after = m.snapshot("s3a after removal and release")
    lines = m.front_lines()[mark:]
    verdicts = [l for l in lines if "host_route_refused" in l or "host_route_ok" in l or "HOLD proof" in l
                or "RELEASE proof" in l or "close 1012" in l]
    refused = [l for l in verdicts if "host_route_refused" in l]
    ok = bool(refused) and not any("host_route_ok" in l for l in verdicts) and after["routes"] == {}
    m.result("s3a", "pass" if ok else "fail", {
        "binding_before": before["routes"], "membership_head_before_after": [before["membership_head"],
        after["membership_head"]], "front": verdicts, "binding_after": after["routes"], "room_after": after["room"],
        "host": after["host"]})

    m.log("=== s3b: replace (re-pair, new generation), then remove with a controller channel open")
    m.host("atem", "unpair", "--yes")
    m.station("pin-atem", "a")
    m.station("pin-channels", "b")
    mark = m.mark()
    m.swift("testStep1PairHost")
    m.wait_front(r"station->host relay host_route_ok", mark, 120)
    deadline = time.time() + 120
    while time.time() < deadline:
        replaced = m.snapshot("s3b replacement bound")
        if replaced["routes"] and not any(r["replica_name"] != "a" for r in replaced["routes"].values()):
            break
        time.sleep(2)
    mark = m.mark()
    m.swift("testStepRemovalFencesOpenChannel")
    time.sleep(3)
    after = m.snapshot("s3b after removal")
    lines = [l for l in m.front_lines()[mark:] if "role=atem" in l or "close" in l or "channels" in l]
    fence = [l for l in (m.root / "logs" / "phone.log").read_text().splitlines()
             if "fence:" in l and "session " not in l][-3:]
    ok = after["routes"] == {} and any("1013" in l for l in lines)
    m.result("s3b", "pass" if ok else "fail", {
        "replacement_binding": replaced["routes"], "membership_head_after": after["membership_head"],
        "front": lines, "controller": fence, "binding_after": after["routes"]})


def main():
    keep = "--keep" in sys.argv
    only = None
    if "--only" in sys.argv:
        only = set(sys.argv[sys.argv.index("--only") + 1].split(","))
    root = Path(tempfile.mkdtemp(prefix="rm64.", dir="/private/tmp"))
    (root / "logs").mkdir()
    m = Matrix(root)
    if not os.environ.get("RM_SKIP_BUILD"):
        m.log("building relay (host-work-api,host-senders) and the native tests")
        subprocess.run(["cargo", "build", "--release", "--features", "host-work-api,host-senders"],
                       cwd=REPO / "relay-server", check=True)
        subprocess.run(["swift", "build", "--build-tests"], cwd=NATIVE, check=True)
    started = time.time()
    try:
        setup(m)
        for name, run in (("s1", scenario_s1), ("s4", scenario_s4), ("s2", scenario_s2), ("s3", scenario_s3)):
            if only is None or name in only:
                try:
                    run(m)
                except SystemExit as error:
                    m.result(name, "fail", {"stopped": str(error)})
    finally:
        m.log(f"results after {int(time.time() - started)} s:")
        for result in RESULTS:
            m.log(f"  {result['scenario']}: {result['outcome']}")
        (root / "logs" / "results.json").write_text(json.dumps(RESULTS, indent=2, sort_keys=True))
        if not keep:
            m.host("cleanup", check=False)
            m.station("down")
            evidence = Path(os.environ.get("RM_EVIDENCE", f"/private/tmp/rm64-evidence-{int(started)}"))
            shutil.copytree(root / "logs", evidence)
            shutil.rmtree(root)
            print(f"evidence (logs only): {evidence}; removed {root}")
    sys.exit(0 if RESULTS and all(r["outcome"] == "pass" for r in RESULTS) else 1)


if __name__ == "__main__":
    main()
