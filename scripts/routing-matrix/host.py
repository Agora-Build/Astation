#!/usr/bin/env python3
"""The disposable actual Atem host of the Astation #64 routing matrix.

NON-PRODUCTION TEST TOOLING. The installed `atem` release binary is copied to
RM_ROOT/host/bin and runs with its own HOME, XDG_CONFIG_HOME and
XDG_RUNTIME_DIR under RM_ROOT/host: it never reads or writes the owner's
~/.config/atem or talks to the owner's runtime. Its agent is Atem's scripted
fake Claude Code (tests/fixtures/approvals/fake-agent.py), so no model runs.

    host.py setup                 # copy atem + fake agent, write the profile
    host.py runtime start|stop    # `atem runtime`, detached, pid recorded
    host.py pair                  # `atem pair` in a pty (see pair())
    host.py launch                # `atem agent launch claude` in a private tmux
    host.py fake complete|interrupt|ask <n> <tool>
    host.py atem <args...>        # any atem command in this host's environment
    host.py pids                  # every process running this host's binaries
    host.py cleanup               # stop all of the above, by pid
"""

import glob
import json
import os
import pty
import re
import select
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

RM_ROOT = Path(os.environ.get("RM_ROOT", ""))
ROOT = RM_ROOT / "host"
HOME = ROOT / "home"
CONFIG = HOME / ".config" / "atem"
RUN = ROOT / "run"
WORK = ROOT / "work" / "rm64"
FAKE = ROOT / "fake" / "rm64"
ATEM = ROOT / "bin" / "atem"
FAKE_AGENT = ROOT / "bin" / "fake-agent.py"
TMUX = ["tmux", "-L", "rm64host", "-f", "/dev/null"]


def origin():
    return os.environ.get("RM_ORIGIN", f"http://127.0.0.1:{os.environ.get('RM_FRONT_PORT', '58461')}")


def log(message):
    stamp = time.strftime("%H:%M:%S", time.gmtime()) + ".%03dZ" % (int(time.time() * 1000) % 1000)
    line = f"{stamp} host: {message}"
    print(line, flush=True)
    with open(RM_ROOT / "logs" / "host-actions.log", "a") as out:
        out.write(line + "\n")


def env():
    keep = {k: v for k, v in os.environ.items()
            if not k.startswith(("ATEM_", "ASTATION_", "CLAUDE_", "CODEX_", "FAKE_", "XDG_"))
            and k not in ("HOME", "PATH", "TMUX", "TMUX_PANE")}
    keep.update({
        "HOME": str(HOME),
        "XDG_CONFIG_HOME": str(HOME / ".config"),
        "XDG_RUNTIME_DIR": str(RUN),
        "PATH": f"{ROOT / 'bin'}:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
        "ATEM_RUNTIME_IDLE_SECS": "86400",
        "CLAUDE_CLI_BIN": str(FAKE_AGENT),
        "FAKE_DIR": str(FAKE),
        "TERM": "xterm-256color",
    })
    return keep


def find_fake_agent():
    explicit = os.environ.get("RM_FAKE_AGENT")
    if explicit:
        return explicit
    pin = "9a651cb"
    found = glob.glob(os.path.expanduser(f"~/.cargo/git/checkouts/atem-*/{pin}/tests/fixtures/approvals/fake-agent.py"))
    if not found:
        sys.exit("Set RM_FAKE_AGENT to Atem's tests/fixtures/approvals/fake-agent.py")
    return found[0]


def setup():
    source = os.environ.get("RM_ATEM_BIN") or os.path.realpath(shutil.which("atem") or "")
    if not os.path.isfile(source):
        sys.exit("Set RM_ATEM_BIN to the atem binary")
    for directory in (CONFIG, RUN, WORK, FAKE, ATEM.parent):
        directory.mkdir(parents=True, exist_ok=True)
    for directory in (HOME, HOME / ".config", CONFIG, RUN):
        os.chmod(directory, 0o700)
    shutil.copy2(source, ATEM)
    shutil.copy2(find_fake_agent(), FAKE_AGENT)
    os.chmod(FAKE_AGENT, 0o755)
    (FAKE / "echo").touch()
    config = CONFIG / "config.toml"
    if not config.exists():
        config.write_text(f'astation_relay_url = "{origin()}"\nastation_ws = "ws://127.0.0.1:1/ws"\n')
        os.chmod(config, 0o600)
    envfile = ROOT / "rm64.env"
    envfile.write_text(f"CLAUDE_CLI_BIN={FAKE_AGENT}\nFAKE_DIR={FAKE}\n")
    os.chmod(envfile, 0o600)
    runtime = CONFIG / "runtime.toml"
    if not runtime.exists():
        runtime.write_text(f"""version = 2
enabled = true

[workspaces]
roots = ["{ROOT / 'work'}"]

[[profiles]]
id = "rm64"
revision = 1
label = "Routing matrix (scripted fake agent)"
provider = "claude"
env_names = ["CLAUDE_CLI_BIN", "FAKE_DIR"]
env_file = "{envfile}"
""")
        os.chmod(runtime, 0o600)
    version = subprocess.run([str(ATEM), "--version"], env=env(), capture_output=True, text=True).stdout
    log(f"setup {ROOT}: atem {version.splitlines()[0] if version else '?'} relay {origin()}")


def runtime_pid():
    path = ROOT / "runtime.pid"
    if not path.exists():
        return None
    pid = int(path.read_text())
    try:
        os.kill(pid, 0)
        return pid
    except ProcessLookupError:
        return None


def runtime(action):
    if action == "start":
        assert runtime_pid() is None, "runtime already runs"
        out = open(RM_ROOT / "logs" / "host-runtime.out", "ab", buffering=0)
        process = subprocess.Popen([str(ATEM), "runtime"], env=env(), stdout=out, stderr=subprocess.STDOUT,
                                   stdin=subprocess.DEVNULL, cwd=str(WORK), start_new_session=True)
        (ROOT / "runtime.pid").write_text(str(process.pid))
        log(f"runtime started pid {process.pid}")
    else:
        pid = runtime_pid()
        if pid:
            os.kill(pid, signal.SIGTERM)
            for _ in range(200):
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.05)
            log(f"runtime pid {pid} stopped")


def pair():
    """`atem pair` on a real pty (it asks on /dev/tty). Writes the pairing
    code and the host's safety code to files, then answers the code question
    with y only when the manager's safety code file shows the same code."""
    code_file, host_code, phone_code = ROOT / "pair-code", ROOT / "host-safety-code", ROOT / "phone-safety-code"
    for path in (code_file, host_code, phone_code):
        path.unlink(missing_ok=True)
    transcript = open(RM_ROOT / "logs" / "host-pair.log", "ab", buffering=0)
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(str(WORK))
        os.execve(str(ATEM), [str(ATEM), "pair"], env())
    seen, answered = b"", False
    deadline = time.time() + 600
    while time.time() < deadline:
        ready, _, _ = select.select([fd], [], [], 0.2)
        if ready:
            try:
                data = os.read(fd, 4096)
            except OSError:
                break
            if not data:
                break
            transcript.write(data)
            seen += data
            text = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", seen.decode("utf-8", "replace"))
            match = re.search(r"Pairing code: (\S+)", text)
            if match and not code_file.exists():
                code_file.write_text(match.group(1))
                log(f"pairing code {match.group(1)}")
            match = re.search(r"Safety code:\s+(\S+)", text)
            if match and not host_code.exists():
                host_code.write_text(match.group(1))
                log(f"host safety code {match.group(1)}")
        if host_code.exists() and not answered and phone_code.exists():
            mine, theirs = host_code.read_text().strip(), phone_code.read_text().strip()
            same = re.sub(r"[^0-9A-Za-z]", "", mine).upper() == re.sub(r"[^0-9A-Za-z]", "", theirs).upper()
            log(f"safety codes host {mine} manager {theirs}: {'match, answering y' if same else 'DIFFER, answering n'}")
            os.write(fd, b"y\r" if same else b"n\r")
            answered = True
        finished, status = os.waitpid(pid, os.WNOHANG)
        if finished:
            break
    else:
        os.kill(pid, signal.SIGTERM)
        sys.exit("atem pair timed out")
    try:
        while True:
            data = os.read(fd, 4096)
            if not data:
                break
            transcript.write(data)
    except OSError:
        pass
    _, status = os.waitpid(pid, 0) if not finished else (pid, status)
    code = os.waitstatus_to_exitcode(status)
    log(f"atem pair exited {code}")
    sys.exit(code)


def launch():
    command = f"cd {WORK} && exec {ATEM} agent launch claude"
    subprocess.run(TMUX + ["new-session", "-d", "-s", "agent", "-x", "120", "-y", "40", command],
                   env=env(), check=True)
    log("agent launched in tmux -L rm64host")


def fake(action, *rest):
    if action in ("complete", "interrupt"):
        (FAKE / action).touch()
    elif action == "ask":
        n, tool = rest
        (FAKE / f"ask-{n}.json").write_text(json.dumps(
            {"tool_name": tool, "tool_input": {"command": "echo routing-matrix"}}))
    log(f"fake {action} {' '.join(rest)}")


def pids():
    out = subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True).stdout
    mine = []
    for line in out.splitlines():
        pid, _, command = line.strip().partition(" ")
        if str(ROOT) in command and "host.py" not in command:
            mine.append((int(pid), command))
    return mine


def cleanup():
    runtime("stop")
    subprocess.run(TMUX + ["kill-server"], capture_output=True)
    for pid, command in pids():
        try:
            os.kill(pid, signal.SIGTERM)
            log(f"stopped pid {pid} {command[:120]}")
        except ProcessLookupError:
            pass
    time.sleep(1)
    for pid, command in pids():
        os.kill(pid, signal.SIGKILL)
        log(f"killed pid {pid} {command[:120]}")


def main():
    if not RM_ROOT.is_absolute() or not RM_ROOT.is_dir():
        sys.exit("Set RM_ROOT")
    (RM_ROOT / "logs").mkdir(exist_ok=True)
    command = sys.argv[1:]
    if not command:
        sys.exit(__doc__)
    if command[0] == "setup":
        setup()
    elif command[0] == "runtime":
        runtime(command[1])
    elif command[0] == "pair":
        pair()
    elif command[0] == "launch":
        launch()
    elif command[0] == "fake":
        fake(*command[1:])
    elif command[0] == "atem":
        sys.exit(subprocess.run([str(ATEM)] + command[1:], env=env(), cwd=str(WORK)).returncode)
    elif command[0] == "pids":
        for pid, line in pids():
            print(pid, line)
    elif command[0] == "cleanup":
        cleanup()
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
