#!/usr/bin/env python3
"""Change the SSH password on every Termux phone in your tailnet at once.

Runs on the "host", like fleet-update.py (it needs fleet-update.py in the same
folder, and uses its way of finding phones and its SSH key). It asks for the
new password, then sets it on each phone that can be reached.

  python3 fleet-password-change.py             ask for a password, change all phones
  python3 fleet-password-change.py --only NAME just that phone (repeatable)

Every phone must already accept your SSH key: run "python3 fleet-update.py
setup-keys" first (the phones' current password is "localhost" unless you chose
another one during setup).
"""
import argparse
import getpass
import importlib.util
import os
import secrets
import shutil
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

DEFAULT_PASSWORD = "localhost"   # what install.sh sets
MIN_UPDATER = "2.6.0"            # first update.sh with "set-password"


def load_fleet():
    """Load fleet-update.py from the folder this script is in."""
    path = Path(__file__).resolve().with_name("fleet-update.py")
    if not path.is_file():
        sys.exit("fleet-update.py must be in the same folder as this script.")
    spec = importlib.util.spec_from_file_location("fleet_update", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules["fleet_update"] = module
    spec.loader.exec_module(module)
    return module


def ask_password() -> str:
    """The new password, from FLEET_NEW_PASSWORD or typed twice (not shown)."""
    given = os.environ.get("FLEET_NEW_PASSWORD")
    if given is not None:
        return given
    while True:
        first = getpass.getpass("New SSH password for all phones: ")
        if not first:
            print("The password cannot be empty.")
            continue
        if first == DEFAULT_PASSWORD:
            print('That is the default password; pick another one.')
            continue
        if getpass.getpass("Type it again: ") != first:
            print("The two do not match.")
            continue
        return first


def change_one(fleet, args, device, script: str, password: str) -> str:
    """Send the updater to a phone and let it write the new password."""
    name, ip = device.name, device.ip

    def say(message):
        print("[%s] %s" % (name, message), flush=True)

    # The password travels on standard input only, never on a command line.
    delimiter = "__PW_%s__" % secrets.token_hex(8)
    push = (
        'mkdir -p "$HOME/.termux/node"\n'
        + 'cat >"%s" <<\'__FLEET_EOF__\'\n' % fleet.REMOTE_PUSHED
        + script
        + "__FLEET_EOF__\n"
        + 'bash "%s" set-password <<\'%s\'\n%s\n%s\n' % (fleet.REMOTE_PUSHED, delimiter, password, delimiter)
        + 'rm -f "%s"\n' % fleet.REMOTE_PUSHED
    )
    reply, error = "", ""
    for attempt in range(1, args.retries + 1):
        reply, error = fleet.remote(args, ip, push, timeout=300)
        if reply is not None:
            break
        if "Permission denied" in error or attempt == args.retries:
            break
        say("could not reach the phone (%s); trying again" % error)
        time.sleep(min(5 * 2 ** (attempt - 1), 60))
    if reply == "password-ok":
        say("password changed")
        return "changed"
    if reply is None:
        say("could not reach the phone: " + error)
        return "unreachable"
    say("failed: " + reply)
    return "failed"


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--only", action="append", metavar="NAME", help="name or IP; repeatable")
    parser.add_argument("--tag", help="only peers with this Tailscale tag, e.g. tag:termux")
    parser.add_argument("--all-os", action="store_true", help="do not filter on OS = android")
    parser.add_argument("--yes", action="store_true", help="do not ask before changing")
    parser.add_argument("--jobs", type=int, default=4, help="phones at once (default 4)")
    parser.add_argument("--retries", type=int, default=3, help="tries to reach a phone (default 3)")
    parser.add_argument("--port", type=int, default=8022)
    parser.add_argument("--user", default="termux", help="SSH user name (Termux ignores it)")
    parser.add_argument("--script", help="send this update.sh instead of the published one")
    parser.add_argument("--key", type=Path, help="private key (default: the one from setup-keys)")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be at least 1")

    fleet = load_fleet()
    args.key = args.key or fleet.KEY
    args.url = fleet.DEFAULT_URL
    if not shutil.which("ssh"):
        fleet.fail("OpenSSH client not found")
    args.tailscale = fleet.find_tailscale()

    fleet.MIN_VERSION = MIN_UPDATER   # load_updater checks against this
    script = fleet.load_updater(args)

    devices = fleet.scan(args)
    fleet.show(devices)
    targets = [d for d in devices if d.state in {"managed", "unmanaged"}]
    unreached = [d for d in devices if d.state in {"needs-key", "no-ssh", "offline"}]
    for device in unreached:
        if device.state == "needs-key":
            print("  %s: run \"python3 fleet-update.py setup-keys\" first" % device.name)
    if not targets:
        print("No phone to change.")
        return 1

    names = ", ".join(d.name for d in targets)
    print("\nThe password will be changed on %d phone(s): %s" % (len(targets), names))
    password = ask_password()
    if len(password) < 8 and not args.yes and os.environ.get("FLEET_NEW_PASSWORD") is None:
        if input("That password is short. Use it anyway? [y/N] ").strip().lower() not in {"y", "yes"}:
            print("Cancelled.")
            return 1
    if not args.yes and input("Change it now? [y/N] ").strip().lower() not in {"y", "yes"}:
        print("Cancelled.")
        return 1

    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        outcomes = list(pool.map(lambda d: change_one(fleet, args, d, script, password), targets))

    print("\nSummary")
    for device, outcome in zip(targets, outcomes):
        print("  %-24s %s" % (device.name, outcome))
    if unreached:
        print("  not reached: " + ", ".join(d.name for d in unreached))
    if all(o == "changed" for o in outcomes) and not unreached:
        return 0
    print("Run the script again for the phones that were not changed.")
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit("\ninterrupted; phones already changed keep the new password")
