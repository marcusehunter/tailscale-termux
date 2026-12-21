#!/usr/bin/env python3
"""Find the Termux phones in your tailnet and update all of them.

Runs on the "host": Linux, macOS, Windows or Termux, signed in to the same
tailnet, with Python 3.8+ and the OpenSSH client.

  python3 fleet-update.py list         show what was found
  python3 fleet-update.py setup-keys   once per phone: install an SSH key
  python3 fleet-update.py              update every phone

Discovery: "tailscale status" lists the online Android peers, and each one is
then asked over SSH (port 8022) whether it was set up by install.sh.
"""
import argparse
import dataclasses
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import List, Optional, Tuple

DEFAULT_URL = "https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/update.sh"
MIN_VERSION = "2.1.0"  # first update.sh with "start" and "report"
REMOTE_UPDATER = "$HOME/.termux/node/update.sh"
REMOTE_PUSHED = "$HOME/.termux/node/update.push"
KEY = Path.home() / ".ssh" / "termux_fleet_ed25519"
KNOWN_HOSTS = Path.home() / ".ssh" / "termux_fleet_known_hosts"

# Sent ahead of every remote script. "sh -s" works whatever the login shell is.
REMOTE_ENV = """\
export PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
export HOME="${HOME:-/data/data/com.termux/files/home}"
export PATH="$PREFIX/bin:$PATH"
"""

IDENTIFY = """\
if ! command -v pkg >/dev/null 2>&1 || [ ! -d "$PREFIX" ]; then
    echo "FLEET not-termux"
elif [ -f "$HOME/.termux/node/update.sh" ]; then
    v=$(sed -n 's/^UPDATER_VERSION="\\(.*\\)"$/\\1/p' "$HOME/.termux/node/update.sh")
    echo "FLEET managed $v"
elif [ -f "$HOME/.termux/autostart-worker.sh" ]; then
    echo "FLEET managed v1"
elif command -v tailscale-cli >/dev/null 2>&1 || command -v tailscale >/dev/null 2>&1; then
    echo "FLEET unmanaged"
else
    echo "FLEET no-tailscale"
fi
"""


@dataclasses.dataclass
class Device:
    name: str
    ip: str
    online: bool
    state: str = ""   # offline, needs-key, no-ssh, not-termux, managed, unmanaged, no-tailscale
    detail: str = ""


def fail(message: str):
    sys.exit("error: " + message)


def is_termux() -> bool:
    return "com.termux" in os.environ.get("PREFIX", "")


def find_tailscale() -> str:
    candidates = [
        os.environ.get("TAILSCALE_CLI"),
        shutil.which("tailscale-cli"),  # Termux package: knows its socket
        shutil.which("tailscale"),
        r"C:\Program Files\Tailscale\tailscale.exe",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]
    for path in candidates:
        if path and os.path.exists(path):
            return path
    fail("tailscale not found; set TAILSCALE_CLI to its path")


def tailscale_status(args) -> dict:
    try:
        run = subprocess.run([args.tailscale, "status", "--json"],
                             capture_output=True, timeout=60)
    except subprocess.TimeoutExpired:
        fail("'tailscale status' timed out")
    text = run.stdout.decode("utf-8", "replace")
    try:
        if run.returncode or "{" not in text:  # a banner may come before the JSON
            raise ValueError
        return json.loads(text[text.index("{"):])
    except ValueError:
        detail = run.stderr.decode("utf-8", "replace").strip() or text.strip()
        fail("'tailscale status' failed: " + detail)


def discover(args) -> List[Device]:
    """Return the tailnet peers that could be Termux phones."""
    status = tailscale_status(args)
    devices = []
    for peer in (status.get("Peer") or {}).values():
        if peer.get("ShareeNode"):  # someone else's device shared into the tailnet
            continue
        if not args.all_os and peer.get("OS") != "android":
            continue
        ips = peer.get("TailscaleIPs") or []
        if not ips:
            continue
        ip = next((i for i in ips if ":" not in i), ips[0])
        name = (peer.get("DNSName") or "").split(".")[0] or peer.get("HostName") or ip
        if args.only and not {name, ip, peer.get("HostName")} & set(args.only):
            continue
        if args.tag and args.tag not in (peer.get("Tags") or []):
            continue
        devices.append(Device(name, ip, bool(peer.get("Online"))))
    return sorted(devices, key=lambda d: d.name)


def ssh_command(args, ip: str, batch: bool = True) -> List[str]:
    command = [
        "ssh", "-p", str(args.port),
        "-i", str(args.key),
        "-o", "IdentitiesOnly=yes",
        "-o", "ConnectTimeout=15",
        "-o", "ServerAliveInterval=15",
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", 'UserKnownHostsFile="%s"' % KNOWN_HOSTS.as_posix(),
    ]
    if batch:
        command += ["-o", "BatchMode=yes"]
    # Termux has no system network interface: go through tailscaled.
    if is_termux():
        command += ["-o", "ProxyCommand=%s nc %%h %%p" % args.tailscale]
    # Termux's sshd ignores the user name.
    return command + ["%s@%s" % (args.user, ip)]


def remote(args, ip: str, script: str, timeout: int = 120) -> Tuple[Optional[str], str]:
    """Run a shell script on a phone. Returns (FLEET reply or None, error text)."""
    try:
        run = subprocess.run(ssh_command(args, ip) + ["sh -s"],
                             input=(REMOTE_ENV + script).encode("utf-8"),
                             capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, "timed out"
    for line in run.stdout.decode("utf-8", "replace").splitlines():
        if line.startswith("FLEET "):
            return line[6:].strip(), ""
    lines = (run.stderr or run.stdout).decode("utf-8", "replace").strip().splitlines()
    return None, lines[-1] if lines else "no reply (exit %d)" % run.returncode


def identify(args, device: Device) -> Device:
    """Ask a phone over SSH what it is, and return the device with its state."""
    if not device.online:
        return dataclasses.replace(device, state="offline")
    for attempt in range(1, max(args.retries, 1) + 1):
        reply, error = remote(args, device.ip, IDENTIFY, timeout=60)
        # A phone that just woke up or whose sshd is restarting answers on the next try.
        if reply is not None or "Permission denied" in error or attempt >= args.retries:
            break
        time.sleep(3 * attempt)
    if reply is None:
        if "Permission denied" in error:
            return dataclasses.replace(device, state="needs-key", detail="run: setup-keys")
        return dataclasses.replace(device, state="no-ssh", detail=error)
    state, _, detail = reply.partition(" ")
    if state == "unmanaged":
        detail = "set up by hand; use --adopt to update it"
    return dataclasses.replace(device, state=state, detail=detail)


def scan(args) -> List[Device]:
    devices = discover(args)
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        return list(pool.map(lambda d: identify(args, d), devices))


def show(devices: List[Device]) -> None:
    if not devices:
        print("No matching Android devices in this tailnet (see --all-os).")
    for d in devices:
        print("%-24s %-16s %-13s %s" % (d.name, d.ip, d.state, d.detail))


# ----- update.sh --------------------------------------------------------------
def version_of(text: str) -> Optional[Tuple[int, ...]]:
    match = re.search(r'^UPDATER_VERSION="([0-9][0-9.]*)"$', text, re.M)
    return tuple(int(n) for n in match.group(1).split(".")) if match else None


def check_script(data: bytes) -> Optional[Tuple[Tuple[int, ...], str]]:
    """Return (version, text) for a complete update.sh, otherwise None."""
    text = data.decode("utf-8", "replace").replace("\r\n", "\n")
    version = version_of(text)
    if version and text.rstrip("\n").endswith('\nmain "$@"; exit'):
        return version, text.rstrip("\n") + "\n"
    return None


def load_updater(args) -> str:
    """--script if given, else the newer of the published and the local copy."""
    found = []
    if args.script:
        try:
            found.append(check_script(Path(args.script).read_bytes()))
        except OSError as error:
            fail("cannot read --script: %s" % error)
    else:
        try:
            with urllib.request.urlopen(args.url, timeout=30) as response:
                found.append(check_script(response.read()))
        except OSError as error:
            print("note: could not download update.sh (%s)" % error)
        local = Path(__file__).resolve().parent / "update.sh"
        if local.is_file():
            found.append(check_script(local.read_bytes()))
    found = [f for f in found if f]
    needed = tuple(int(n) for n in MIN_VERSION.split("."))
    if not found or max(found)[0] < needed:
        fail("need update.sh %s or newer: publish it, or put it next to this script" % MIN_VERSION)
    return max(found)[1]


# ----- updating ---------------------------------------------------------------
def update_one(args, device: Device, script: str) -> str:
    """Push update.sh to a phone, start it there and wait for the result."""
    name, ip = device.name, device.ip

    def say(message):
        print("[%s] %s" % (name, message), flush=True)

    push = 'mkdir -p "$HOME/.termux/node"\n'
    if device.state == "unmanaged":  # only reached with --adopt
        push += "apt-get install -y tmux termux-services </dev/null >/dev/null 2>&1\n"
    # "start" copies the file to its place, so the pushed copy can go afterwards.
    push += (
        'cat >"%s" <<\'__FLEET_EOF__\'\n' % REMOTE_PUSHED
        + script
        + "__FLEET_EOF__\n"
        + 'bash "%s" start </dev/null\n' % REMOTE_PUSHED
        + 'rm -f "%s"\n' % REMOTE_PUSHED
    )
    def start() -> str:
        """Start the run, trying again if the connection fails. Safe to repeat:
        a phone that is already updating just answers "started" again."""
        reply, error = "", ""
        for attempt in range(1, args.retries + 1):
            reply, error = remote(args, ip, push, timeout=900)
            if (reply or "").startswith("started"):
                return "started"
            if "Permission denied" in error or attempt == args.retries:
                break
            say("could not reach the phone (%s); trying again" % (error or reply))
            time.sleep(min(5 * 2 ** (attempt - 1), 60))
        say("could not start: " + (error or reply))
        return "failed to start"

    if start() != "started":
        return "failed to start"
    say("update started")

    deadline = time.monotonic() + args.timeout * 60
    restarts = 0
    silent = 0       # polls in a row that found no run and no result
    lost = 0         # polls in a row that got no answer
    while time.monotonic() < deadline:
        # Wait longer the longer the phone has been out of reach (up to a minute).
        time.sleep(min(args.poll * (1 + lost), 60))
        reply, _ = remote(args, ip, 'bash "%s" report </dev/null\n' % REMOTE_UPDATER, 60)
        if reply is None:
            # Expected now and then: Tailscale restarts itself while it upgrades.
            if lost == 0:
                say("connection lost; the update carries on, waiting for the phone")
            lost += 1
            continue
        if lost:
            say("connection back")
            lost = 0
        if reply.startswith("done "):
            outcome = reply.split()[1]
            if outcome != "interrupted":
                say("finished: " + outcome)
                return outcome
            silent = 4       # killed on the phone (restart, out of memory): run it again
        else:
            silent = silent + 1 if reply == "none" else 0
        if silent >= 4:
            if restarts >= args.retries:
                say("stopped without a result")
                return "unknown"
            restarts += 1
            say("the run stopped early; starting it again (%d/%d)" % (restarts, args.retries))
            if start() != "started":
                return "failed to start"
            silent = 0
    say("still not finished; it carries on by itself on the phone")
    return "timed out"


def update(args) -> int:
    script = load_updater(args)
    devices = scan(args)
    show(devices)
    wanted = {"managed", "unmanaged"} if args.adopt else {"managed"}
    targets = [d for d in devices if d.state in wanted]
    skipped = [d.name for d in devices if d.state in {"needs-key", "offline", "no-ssh"}]
    if not targets:
        print("Nothing to update.")
        return 1 if skipped else 0

    print("\nUpdating %d device(s)..." % len(targets))
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        outcomes = list(pool.map(lambda d: update_one(args, d, script), targets))

    print("\nSummary")
    for device, outcome in zip(targets, outcomes):
        print("  %-24s %s" % (device.name, outcome))
    if skipped:
        print("  not reached: " + ", ".join(skipped))
    if any(o != "ok" for o in outcomes):
        print("Logs are on each phone in ~/autostart-logs/")
        return 1
    return 0


# ----- keys -------------------------------------------------------------------
def setup_keys(args) -> int:
    if not args.key.exists():
        args.key.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                        "-C", "termux-fleet", "-f", str(args.key)], check=True)
        print("Created %s (no passphrase: keep it private)" % args.key)
    public = Path(str(args.key) + ".pub").read_bytes().strip()
    install = ("sh -c 'umask 077; mkdir -p ~/.ssh; f=~/.ssh/authorized_keys; touch $f; "
               'k=$(cat); grep -qxF "$k" $f || { echo; echo "$k"; } >>$f\'')

    waiting = [d for d in scan(args) if d.state == "needs-key"]
    if not waiting:
        print("No online phone is waiting for the key.")
    for d in waiting:
        try:
            answer = input("Install the key on %s (%s)? [y/N] " % (d.name, d.ip))
        except EOFError:
            break
        if answer.strip().lower() != "y":
            continue
        print("Enter that phone's SSH password when asked.")
        run = subprocess.run(ssh_command(args, d.ip, batch=False) + [install], input=public)
        print("done" if run.returncode == 0 else "failed")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", nargs="?", default="update",
                        choices=["update", "list", "setup-keys"])
    parser.add_argument("--only", action="append", metavar="NAME", help="name or IP; repeatable")
    parser.add_argument("--tag", help="only peers with this Tailscale tag, e.g. tag:termux")
    parser.add_argument("--all-os", action="store_true", help="do not filter on OS = android")
    parser.add_argument("--adopt", action="store_true",
                        help="also install the updater on Termux phones not set up by install.sh")
    parser.add_argument("--jobs", type=int, default=4, help="phones at once (default 4)")
    parser.add_argument("--timeout", type=int, default=45, help="minutes per phone (default 45)")
    parser.add_argument("--retries", type=int, default=3,
                        help="tries to reach a phone, and restarts of a stopped update (default 3)")
    parser.add_argument("--poll", type=int, default=15, help=argparse.SUPPRESS)
    parser.add_argument("--port", type=int, default=8022)
    parser.add_argument("--user", default="termux", help="SSH user name (Termux ignores it)")
    parser.add_argument("--key", type=Path, default=KEY, help="private key (default %(default)s)")
    parser.add_argument("--script", help="send this update.sh instead of the published one")
    parser.add_argument("--url", default=DEFAULT_URL, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be at least 1")

    if not shutil.which("ssh"):
        fail("OpenSSH client not found")
    args.tailscale = find_tailscale()

    if args.command == "setup-keys":
        return setup_keys(args)
    if args.command == "list":
        show(scan(args))
        return 0
    return update(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit("\ninterrupted; updates already started carry on by themselves")
