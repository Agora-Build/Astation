#!/usr/bin/env python3
"""Isolated two-replica test Station for the Astation #64 routing matrix.

NON-PRODUCTION TEST TOOLING. Everything lives under RM_ROOT (a new temp
directory): a throwaway Postgres cluster and Redis on unusual loopback ports,
the loopback OIDC issuer (scripts/r9-test-issuer.mjs), two relay replicas built
from this checkout, and a small TCP front that stands in for the deployed nginx.
Only processes recorded in RM_ROOT/pids are ever signalled.

    station.py up | down | status
    station.py relays stop|start [a|b|all]
    station.py directory flush        # a fresh ephemeral directory (Redis)
    station.py directory lapse        # the bound host's room TTL runs out (Redis deletes it)
    station.py hold-atem on|off       # the front holds new host sockets
    station.py hold-proof on|off      # the front holds a host's route proof in transit
    station.py kick-host              # restart the replica holding the host's binding
    station.py pin-atem|pin-channels a|b|none   # the front sends host or channel sockets to one replica
    station.py front                  # (internal) run the front in the foreground
"""

import asyncio
import json
import os
import shutil
import signal
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ROOT = Path(os.environ.get("RM_ROOT", ""))
PORTS = {
    "pg": int(os.environ.get("RM_PG_PORT", "55471")),
    "redis": int(os.environ.get("RM_REDIS_PORT", "56391")),
    "issuer": int(os.environ.get("RM_ISSUER_PORT", "58460")),
    "front": int(os.environ.get("RM_FRONT_PORT", "58461")),
    "a": int(os.environ.get("RM_RELAY_A_PORT", "58462")),
    "b": int(os.environ.get("RM_RELAY_B_PORT", "58463")),
}
ORIGIN = f"http://127.0.0.1:{PORTS['front']}"
ISSUER = f"http://127.0.0.1:{PORTS['issuer']}"
RELAY_BIN = Path(os.environ.get(
    "RM_RELAY_BIN", REPO / "relay-server/target/release/station-relay-server"))
DB = "astation_routing_matrix"


def need_root():
    if not ROOT.is_absolute() or not ROOT.is_dir():
        sys.exit("Set RM_ROOT to an existing absolute directory created for this run")
    for sub in ("pids", "logs"):
        (ROOT / sub).mkdir(exist_ok=True)


def log(message):
    stamp = time.strftime("%H:%M:%S", time.gmtime()) + ".%03dZ" % (int(time.time() * 1000) % 1000)
    line = f"{stamp} station: {message}"
    print(line, flush=True)
    with open(ROOT / "logs" / "station-actions.log", "a") as out:
        out.write(line + "\n")


def pid_of(name):
    path = ROOT / "pids" / name
    if not path.exists():
        return None
    pid = int(path.read_text().strip())
    try:
        os.kill(pid, 0)
        return pid
    except ProcessLookupError:
        path.unlink()
        return None


def spawn(name, argv, env=None, cwd=None):
    assert pid_of(name) is None, f"{name} already runs"
    out = open(ROOT / "logs" / f"{name}.log", "ab", buffering=0)
    process = subprocess.Popen(argv, stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                               env=env, cwd=cwd, start_new_session=True)
    (ROOT / "pids" / name).write_text(str(process.pid))
    return process.pid


def stop(name, sig=signal.SIGTERM, wait=20, signalled=False):
    pid = pid_of(name)
    if pid is None:
        return False
    if not signalled:
        os.kill(pid, sig)
    deadline = time.time() + wait
    while time.time() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            break
        time.sleep(0.1)
    else:
        os.kill(pid, signal.SIGKILL)
        time.sleep(0.2)
    (ROOT / "pids" / name).unlink(missing_ok=True)
    return True


def wait_http(url, seconds=60):
    deadline = time.time() + seconds
    while time.time() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=2) as reply:
                return reply.status, reply.read()
        except Exception:
            time.sleep(0.25)
    raise SystemExit(f"{url} did not answer")


def database_url():
    return f"postgres://rm@127.0.0.1:{PORTS['pg']}/{DB}"


def relay_env(replica):
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ASTATION_", "STATION_", "ATEM_"))}
    env.update({
        "DATABASE_URL": database_url(),
        "REDIS_URL": f"redis://127.0.0.1:{PORTS['redis']}/0",
        "RELAY_REPLICAS_EXPECTED": "2",
        "ACCOUNT_OIDC_ISSUER": ISSUER,
        "ACCOUNT_OIDC_AUDIENCE": ORIGIN,
        "ACCOUNT_OIDC_REQUIRED_SCOPE": "astation.remote",
        "PUBLIC_BASE_URL": ORIGIN,
        "CORS_ORIGIN": ORIGIN,
        "RELAY_BIND_IP": "127.0.0.1",
        "PORT": str(PORTS[replica]),
        "RUST_LOG": os.environ.get("RM_RUST_LOG", "info,station_relay_server=debug,sqlx=warn"),
    })
    return env


def start_relay(replica):
    pid = spawn(f"relay-{replica}", [str(RELAY_BIN)], env=relay_env(replica))
    status, body = wait_http(f"http://127.0.0.1:{PORTS[replica]}/health")
    log(f"relay {replica} started pid {pid} port {PORTS[replica]} health {status} {body.decode()[:200]}")


def relays(action, which):
    names = ["a", "b"] if which == "all" else [which]
    if action == "stop" and len(names) > 1:
        # Both at once: a host dropped by one must not re-prove on the other in between.
        pids = {name: pid_of("relay-" + name) for name in names}
        log(f"relays {names} stopping together (SIGTERM) pids {pids}")
        for name in names:
            if pids[name]:
                os.kill(pids[name], signal.SIGTERM)
        for name in names:
            stop(f"relay-{name}", signalled=True)
        log("relays stopped")
        return
    for replica in names:
        if action == "stop":
            log(f"relay {replica} stopping (SIGTERM) pid {pid_of('relay-' + replica)}")
            stop(f"relay-{replica}")
            log(f"relay {replica} stopped")
        else:
            start_relay(replica)


def redis_cli(*args):
    return subprocess.run(["redis-cli", "-p", str(PORTS["redis"])] + list(args),
                          check=True, capture_output=True, text=True).stdout


def psql(query):
    return subprocess.run(["psql", "-h", "127.0.0.1", "-p", str(PORTS["pg"]), "-U", "rm", "-d", DB, "-At", "-c", query],
                          capture_output=True, text=True).stdout.split()


def front_control(**changes):
    path = ROOT / "front-control.json"
    state = json.loads(path.read_text()) if path.exists() else {"hold_atem": False}
    state.update(changes)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(state))
    tmp.rename(path)


def up():
    need_root()
    data = ROOT / "pg"
    if not data.exists():
        subprocess.run(["initdb", "-D", str(data), "-U", "rm", "--auth=trust", "-E", "UTF8"],
                       check=True, capture_output=True)
    spawn("postgres", ["postgres", "-D", str(data), "-p", str(PORTS["pg"]), "-h", "127.0.0.1",
                       "-k", str(ROOT / "pg")])
    for _ in range(100):
        if subprocess.run(["pg_isready", "-h", "127.0.0.1", "-p", str(PORTS["pg"])],
                          capture_output=True).returncode == 0:
            break
        time.sleep(0.1)
    subprocess.run(["createdb", "-h", "127.0.0.1", "-p", str(PORTS["pg"]), "-U", "rm", DB],
                   capture_output=True)
    log(f"postgres pid {pid_of('postgres')} port {PORTS['pg']}")
    # No persistence: the directory is ephemeral by construction.
    spawn("redis", ["redis-server", "--port", str(PORTS["redis"]), "--bind", "127.0.0.1",
                    "--save", "", "--appendonly", "no", "--dir", str(ROOT)])
    for _ in range(100):
        try:
            if redis_cli("ping").strip() == "PONG":
                break
        except subprocess.CalledProcessError:
            pass
        time.sleep(0.1)
    log(f"redis pid {pid_of('redis')} port {PORTS['redis']}")
    env = dict(os.environ, R9_TEST_ISSUER_PORT=str(PORTS["issuer"]), R9_TEST_RESOURCE=ORIGIN)
    spawn("issuer", ["node", str(REPO / "scripts/r9-test-issuer.mjs")], env=env)
    wait_http(f"{ISSUER}/.well-known/openid-configuration")
    log(f"issuer pid {pid_of('issuer')} {ISSUER} resource {ORIGIN}")
    front_control(hold_atem=False)
    spawn("front", [sys.executable, "-I", str(Path(__file__).resolve()), "front"],
          env=dict(os.environ, RM_ROOT=str(ROOT)))
    start_relay("a")
    start_relay("b")
    status, body = wait_http(f"{ORIGIN}/health")
    log(f"front pid {pid_of('front')} {ORIGIN} health {status} {body.decode()[:200]}")


def down():
    need_root()
    for name in ["relay-a", "relay-b", "front", "issuer", "redis"]:
        if stop(name):
            log(f"{name} stopped")
    if pid_of("postgres"):
        subprocess.run(["pg_ctl", "-D", str(ROOT / "pg"), "stop", "-m", "fast"], capture_output=True)
        stop("postgres")
        log("postgres stopped")


def status():
    need_root()
    for name in ["postgres", "redis", "issuer", "front", "relay-a", "relay-b"]:
        print(f"{name:10} {pid_of(name) or '-'}")


# The front: nginx's role in a deployment. Each TCP connection goes to the first
# replica that accepts it, rotating the starting replica. While hold_atem is set
# it keeps a new host WebSocket (GET /ws?role=atem...) waiting before connecting
# upstream: the host's reconnect is pending, its proof not yet sent.
async def pipe(reader, writer):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


class RelayTap:
    """Passive WebSocket reader of one direction of a host socket. Logs only the
    relay-only control ops (route proof and verdicts, push hints, seen and acks)
    with their identities: never a signature, nonce or sealed part."""

    def __init__(self, n, direction, skip_http):
        self.n, self.direction, self.skip_http = n, direction, skip_http
        self.buffer, self.message, self.ops = b"", b"", []

    def feed(self, data):
        self.ops = []
        self.buffer += data
        if self.skip_http:
            end = self.buffer.find(b"\r\n\r\n")
            if end < 0:
                return
            status = self.buffer.split(b"\r\n", 1)[0].decode("latin-1")
            if not status.startswith("HTTP/1.1 101"):
                front_log(f"#{self.n} upgrade refused: {status}")
            self.buffer, self.skip_http = self.buffer[end + 4:], False
        while len(self.buffer) >= 2:
            first, second = self.buffer[0], self.buffer[1]
            length, offset = second & 0x7F, 2
            if length == 126:
                if len(self.buffer) < 4:
                    return
                length, offset = int.from_bytes(self.buffer[2:4], "big"), 4
            elif length == 127:
                if len(self.buffer) < 10:
                    return
                length, offset = int.from_bytes(self.buffer[2:10], "big"), 10
            mask = None
            if second & 0x80:
                mask, offset = self.buffer[offset:offset + 4], offset + 4
            if len(self.buffer) < offset + length:
                return
            payload = self.buffer[offset:offset + length]
            self.buffer = self.buffer[offset + length:]
            if mask:
                payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
            opcode = first & 0x0F
            if opcode == 8:
                code = int.from_bytes(payload[:2], "big") if len(payload) >= 2 else None
                front_log(f"#{self.n} {self.direction} close {code} {payload[2:].decode('utf-8', 'replace')}")
            if opcode in (0, 1):
                self.message += payload
                if first & 0x80:
                    self.inspect(self.message)
                    self.message = b""

    def inspect(self, raw):
        if b'"relay"' not in raw:
            return
        try:
            value = json.loads(raw)
        except ValueError:
            return
        if not isinstance(value, dict) or value.get("type") != "relay":
            return
        op = value.get("op")
        self.ops.append(op)
        detail = ""
        if op == "host_route":
            body = (value.get("proof") or {}).get("body", {})
            detail = f"head {body.get('head', {}).get('seq')} host {body.get('host_id')}"
        elif op == "host_route_ok":
            detail = f"head {(value.get('head') or {}).get('seq')}"
        elif op == "host_route_refused":
            detail = f"code {value.get('code')}"
        elif op == "push_hint":
            hints = []
            for hint in value.get("hints", []):
                body = hint.get("body", {})
                hints.append(f"{body.get('kind') or 'approval'}:{body.get('state')}:{body.get('approval_id')}")
            detail = f"{len(hints)} hint(s) {hints}"
        elif op == "push_ack":
            acks = [f"{a.get('kind')}:{a.get('state')}:{a.get('approval_id') or a.get('id')}"
                    for a in value.get("acks", [])]
            detail = f"{len(acks)} ack(s) {acks}"
        front_log(f"#{self.n} {self.direction} relay {op} {detail}")


def control_value(key):
    try:
        return json.loads((ROOT / "front-control.json").read_text()).get(key)
    except (OSError, ValueError):
        return None


async def pipe_tap(reader, writer, tap):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            seen = len(tap.ops)
            try:
                tap.feed(data)
            except Exception as error:
                front_log(f"#{tap.n} tap error {error!r}")
            if "host_route" in tap.ops[seen:] and control_value("hold_proof"):
                # Proof admission pending: the proof is in transit until released.
                front_log(f"#{tap.n} HOLD proof")
                while control_value("hold_proof"):
                    await asyncio.sleep(0.02)
                front_log(f"#{tap.n} RELEASE proof")
            writer.write(data)
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


COUNTER = {"n": 0}


def front_log(message):
    stamp = time.strftime("%H:%M:%S", time.gmtime()) + ".%03dZ" % (int(time.time() * 1000) % 1000)
    print(f"{stamp} {message}", flush=True)


async def serve(client_reader, client_writer):
    COUNTER["n"] += 1
    n = COUNTER["n"]
    head = b""
    try:
        while b"\r\n\r\n" not in head and len(head) < 65536:
            chunk = await client_reader.read(4096)
            if not chunk:
                client_writer.close()
                return
            head += chunk
    except Exception:
        client_writer.close()
        return
    line = head.split(b"\r\n", 1)[0].decode("latin-1")
    path = line.split(" ")[1] if " " in line else "?"
    short = path.split("?")[0]
    is_atem = short == "/ws" and "role=atem" in path
    control = json.loads((ROOT / "front-control.json").read_text())
    if is_atem:
        held = False
        while json.loads((ROOT / "front-control.json").read_text()).get("hold_atem"):
            if not held:
                front_log(f"#{n} HOLD host socket {path}")
                held = True
            await asyncio.sleep(0.05)
        if held:
            front_log(f"#{n} RELEASE host socket")
    order = ["a", "b"] if n % 2 else ["b", "a"]
    pinned = control.get("pin_atem") if is_atem else control.get("pin_channels") if "/channels" in short else None
    if pinned in ("a", "b"):
        order = [pinned]
    for replica in order:
        try:
            up_reader, up_writer = await asyncio.open_connection("127.0.0.1", PORTS[replica])
        except OSError:
            continue
        if short == "/ws" or "/channels" in short:
            front_log(f"#{n} {line.split(' ')[0]} {path if short == '/ws' else short} -> {replica}")
        up_writer.write(head)
        await up_writer.drain()
        if is_atem:
            await asyncio.gather(pipe_tap(client_reader, up_writer, RelayTap(n, "host->station", False)),
                                 pipe_tap(up_reader, client_writer, RelayTap(n, "station->host", True)))
        else:
            await asyncio.gather(pipe(client_reader, up_writer), pipe(up_reader, client_writer))
        if short == "/ws" or "/channels" in short:
            front_log(f"#{n} closed ({replica})")
        return
    front_log(f"#{n} no replica for {short}")
    client_writer.write(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    await client_writer.drain()
    client_writer.close()


async def front():
    server = await asyncio.start_server(serve, "127.0.0.1", PORTS["front"])
    async with server:
        await server.serve_forever()


def main():
    command = sys.argv[1:] or ["status"]
    if command[0] == "front":
        asyncio.run(front())
        return
    need_root()
    if command[0] == "up":
        up()
    elif command[0] == "down":
        down()
    elif command[0] == "status":
        status()
    elif command[0] == "relays":
        relays(command[1], command[2] if len(command) > 2 else "all")
    elif command[0] == "directory" and command[1] == "flush":
        before = redis_cli("dbsize").strip()
        redis_cli("flushall")
        log(f"directory flushed (Redis keys before {before}, after {redis_cli('dbsize').strip()})")
    elif command[0] == "directory" and command[1] == "lapse":
        # The TTL a missed heartbeat would let run out: Redis deletes the room itself; nothing is rewritten.
        room = psql("select distinct value->>'room' from remote_recovery_roots, jsonb_each(state->'routes')")
        if not room:
            sys.exit("no bound host room")
        key = f"relay:room:{room[0]}"
        ttls = {k: redis_cli("pttl", k).strip() for k in (key, key + ":atems", key + ":pending")}
        for k in ttls:
            redis_cli("pexpire", k, "1000")
        log(f"directory lapse: room {room[0]} keys expire in 1 s (PTTL before {ttls})")
    elif command[0] == "hold-atem":
        front_control(hold_atem=command[1] == "on")
        log(f"front hold-atem {command[1]}")
    elif command[0] == "hold-proof":
        front_control(hold_proof=command[1] == "on")
        log(f"front hold-proof {command[1]}")
    elif command[0] == "kick-host":
        # Restart the replica holding the host's durable binding: its socket closes (1012).
        replica = psql("select value->'connection'->>'replica' from remote_recovery_roots, jsonb_each(state->'routes')")
        names = {}
        for name in ("a", "b"):
            for line in (ROOT / "logs" / f"relay-{name}.log").read_text(errors="replace").splitlines():
                if "joined the cluster" in line:
                    names[line.split("Relay replica ")[1].split()[0]] = name
        target = names.get(replica[0]) if replica else None
        if not target:
            sys.exit(f"no bound host replica ({replica})")
        log(f"kick host: restarting replica {target} ({replica[0]})")
        relays("stop", target)
        relays("start", target)
    elif command[0] in ("pin-atem", "pin-channels"):
        key = command[0].replace("-", "_")
        front_control(**{key: None if command[1] == "none" else command[1]})
        log(f"front {command[0]} {command[1]}")
    elif command[0] == "front-restart":
        stop("front")
        spawn("front", [sys.executable, "-I", str(Path(__file__).resolve()), "front"],
              env=dict(os.environ, RM_ROOT=str(ROOT)))
        wait_http(f"{ORIGIN}/health")
        log(f"front restarted pid {pid_of('front')}")
    elif command[0] == "env":
        print(json.dumps({"origin": ORIGIN, "issuer": ISSUER, "database_url": database_url(),
                          "ports": PORTS}))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
