#!/usr/bin/env python3
"""Read-only observer of the isolated routing-matrix Station (NON-PRODUCTION).

    observe.py snapshot <label>   # one JSON line, also appended to RM_ROOT/logs/observations.jsonl
    observe.py push               # the durable push events (codes, kinds, ack identity)

A snapshot records what the relays persisted and published, never secrets:
the durable host binding in Postgres (connection, replica, proved head, trust
generation), the membership head, the push ledger's summary, the Redis room
projection (created_at, TTL, owner, host connection), the live replicas and
the host's own `atem status` lines.
"""

import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(os.environ["RM_ROOT"])
PG = ["psql", "-h", "127.0.0.1", "-p", os.environ.get("RM_PG_PORT", "55471"), "-U", "rm",
      "-d", "astation_routing_matrix", "-At", "-c"]
REDIS = ["redis-cli", "-p", os.environ.get("RM_REDIS_PORT", "56391")]
HERE = Path(__file__).resolve().parent


def sql(query):
    return subprocess.run(PG + [query], capture_output=True, text=True).stdout.strip()


def redis(*args):
    return subprocess.run(REDIS + list(args), capture_output=True, text=True).stdout.strip()


def replicas():
    names = {}
    for replica in ("a", "b"):
        path = ROOT / "logs" / f"relay-{replica}.log"
        if path.exists():
            for line in path.read_text(errors="replace").splitlines():
                match = re.search(r"Relay replica (\w+) joined the cluster", line)
                if match:
                    names[match.group(1)] = replica
    return names


def root_state():
    raw = sql("select state::text from remote_recovery_roots limit 1")
    return json.loads(raw) if raw else {}


def push_events(state):
    events = []
    for event in state.get("push", {}).get("events", []):
        body = event.get("object", {}).get("body", {})
        ack = event.get("ack", {})
        events.append({
            "code": event.get("code"), "accepted": event.get("accepted"),
            "received_at": event.get("received_at"), "type": body.get("type"),
            "state": body.get("state"), "kind": body.get("kind"),
            "approval_id": body.get("approval_id"),
            "recipient": (body.get("recipient") or {}).get("device_id"),
            "created_at": body.get("created_at"),
            "ack": {k: ack.get(k) for k in ("kind", "code", "state", "approval_id") if k in ack},
        })
    return events


def snapshot(label):
    state = root_state()
    names = replicas()
    routes = {}
    for host, binding in state.get("routes", {}).items():
        proof = json.loads(binding.get("proof", "{}")).get("proof", {}).get("body", {})
        connection = binding.get("connection", {})
        routes[host] = {
            "conn": connection.get("conn"), "replica": connection.get("replica"),
            "replica_name": names.get(connection.get("replica")),
            "proved_head": proof.get("head", {}).get("seq"), "host_trust_gen": binding.get("host_trust_gen"),
            "room": binding.get("room"),
        }
    room_code = next((r["room"] for r in routes.values()), None)
    if not room_code and (ROOT / "phone/room").exists():
        room_code = (ROOT / "phone/room").read_text().strip()
    room = {}
    if room_code:
        key = f"relay:room:{room_code}"
        fields = redis("hgetall", key).splitlines()
        room = dict(zip(fields[0::2], fields[1::2]))
        room["ttl"] = redis("ttl", key)
        atems_key = key + ":atems"
        atems = redis("hgetall", atems_key).splitlines()
        room["atems"] = dict(zip(atems[0::2], atems[1::2]))
        if room.get("created_at"):
            room["age_s"] = int(time.time()) - int(room["created_at"])
    status = subprocess.run([sys.executable, str(HERE / "host.py"), "atem", "status"], capture_output=True,
                            text=True, env=dict(os.environ)).stdout
    host_lines = [line for line in status.splitlines() if line.split(":")[0].strip() in
                  ("Pairing", "Relay", "Device list", "Local agents")]
    events = push_events(state)
    record = {
        "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "label": label,
        "membership_head": state.get("membership", {}).get("head", {}).get("seq"),
        "routes": routes, "room": room,
        "replicas_live": sorted(names.get(r.split(":")[-1], r.split(":")[-1])
                                for r in redis("keys", "relay:replica:*").splitlines() if r),
        "push": {"events": len(events), "codes": sorted({e["code"] for e in events if e["code"]})},
        "host": host_lines,
    }
    line = json.dumps(record, sort_keys=True)
    with open(ROOT / "logs" / "observations.jsonl", "a") as out:
        out.write(line + "\n")
    print(line)


def main():
    if sys.argv[1:2] == ["snapshot"]:
        snapshot(" ".join(sys.argv[2:]) or "snapshot")
    elif sys.argv[1:2] == ["push"]:
        for event in push_events(root_state()):
            print(json.dumps(event, sort_keys=True))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
