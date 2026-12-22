#!/usr/bin/env bash
# =============================================================================
#  remoteupdatepatch.sh: add automatic updates to Termux devices from a host
#
#  Runs on a computer (or a Termux phone) that is signed in to the same tailnet.
#  It reads "tailscale status", takes every device with "termux" anywhere in its
#  name (any capitals), and over SSH patches an older tailscale-termux install:
#    - updates at every boot (Termux:Boot) and once a day (checked every 12 hours)
#    - the node-update command
#  Version 1 installs are upgraded in place; settings and the SSH password stay.
#  No package is updated by the patch itself; for that, use fleet-update.py.
#
#    bash remoteupdatepatch.sh --check     only show what would be patched
#    bash remoteupdatepatch.sh             patch everything that needs it
#
#  Needs: ssh, tailscale, and jq or python3. update.sh must sit next to this
#  script (or be downloadable from UPDATE_URL).
# =============================================================================
set -uo pipefail

# ----- settings --------------------------------------------------------------
UPDATE_URL="https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/update.sh"
MATCH="termux"                                    # part of a device name, any case
SSH_PORT=8022                                     # Termux sshd
SSH_USER=termux                                   # ignored by Termux sshd
SSH_KEY="$HOME/.ssh/termux_fleet_ed25519"         # used when it exists
KNOWN_HOSTS="$HOME/.ssh/termux_patch_known_hosts"
MIN_UPDATER="2.5.0"                               # first update.sh with the schedule= reply
# -----------------------------------------------------------------------------

CHECK_ONLY=no
FORCE=no
SCRIPT=""
TAILSCALE=""
ONLY=()

# ----- helpers ---------------------------------------------------------------
say() { printf '%s\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*" >&2; }
die() { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

usage() {
    cat <<'EOF'
usage: bash remoteupdatepatch.sh [options]

  --check          only list the devices and what each one needs
  --force          patch devices that are already up to date too
  --only TEXT      only devices whose name contains TEXT (repeatable)
  --match TEXT     what a device name must contain (default: termux)
  --script FILE    update.sh to push (default: the one next to this script)
  --key FILE       SSH key (default: ~/.ssh/termux_fleet_ed25519, if it exists)
  --port N         SSH port (default: 8022)
  --user NAME      SSH user (default: termux)
  -h, --help       this text
EOF
}

# 2.10.0 is newer than 2.9.0.
version_ge() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]; }

find_tailscale() {
    local candidate
    for candidate in "${TAILSCALE_CLI:-}" "$(command -v tailscale-cli || true)" "$(command -v tailscale || true)" \
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale"; do
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            TAILSCALE="$candidate"
            return
        fi
    done
    die "tailscale not found; set TAILSCALE_CLI to its path."
}

# ----- 1. the update.sh that gets pushed -------------------------------------
valid_updater() {
    [[ -s "$1" ]] && grep -q '^UPDATER_VERSION="' "$1" && grep -q '^patch_install()' "$1" &&
        [[ "$(tr -d '\r' <"$1" | tail -n1)" == 'main "$@"; exit' ]] &&
        tr -d '\r' <"$1" | bash -n /dev/stdin 2>/dev/null
}

load_updater() {
    local here
    here="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
    if [[ -n "$SCRIPT" ]]; then
        UPDATER_FILE="$SCRIPT"
    elif [[ -f "$here/update.sh" ]]; then
        UPDATER_FILE="$here/update.sh"
    else
        UPDATER_FILE="$(mktemp)"
        trap 'rm -f "$UPDATER_FILE"' EXIT
        curl -fsSL --connect-timeout 20 --max-time 120 "$UPDATE_URL" -o "$UPDATER_FILE" ||
            die "Could not download update.sh from $UPDATE_URL"
    fi
    [[ -r "$UPDATER_FILE" ]] || die "Cannot read $UPDATER_FILE"
    valid_updater "$UPDATER_FILE" ||
        die "$UPDATER_FILE is not a complete update.sh of version $MIN_UPDATER or newer."
    NEW_VERSION="$(sed -n 's/^UPDATER_VERSION="\(.*\)".*$/\1/p' "$UPDATER_FILE" | head -n1)"
    version_ge "$NEW_VERSION" "$MIN_UPDATER" || die "update.sh $NEW_VERSION is too old; need $MIN_UPDATER or newer."
}

# ----- 2. finding the devices ------------------------------------------------
status_json() {
    local out
    out="$("$TAILSCALE" status --json 2>&1)" || die "'tailscale status' failed: ${out%%$'\n'*}"
    # Some builds print a notice before the JSON.
    sed -n '/^{/,$p' <<<"$out"
}

# Prints "name<TAB>ip<TAB>online(1|0)" for every peer whose host name or DNS name
# contains $MATCH. Devices shared with you from another tailnet are left out.
list_matches() {
    local json="$1"
    if have jq; then
        jq -r --arg m "$MATCH" '
            (.Peer // {}) | to_entries[] | .value
            | select((.ShareeNode // false) | not)
            | select(((.HostName // "") + " " + (.DNSName // "")) | ascii_downcase | contains($m | ascii_downcase))
            | (((.DNSName // "") | split(".")[0]) as $label
               | (if $label == "" then (.HostName // "?") else $label end)) as $name
            | [$name,
               ((.TailscaleIPs // []) | (map(select(test("^[0-9.]+$"))) + .)[0] // ""),
               (if .Online then "1" else "0" end)]
            | @tsv' <<<"$json"
    elif have python3; then
        MATCH="$MATCH" python3 -I -c '
import json, os, sys
match = os.environ["MATCH"].lower()
for peer in (json.load(sys.stdin).get("Peer") or {}).values():
    if peer.get("ShareeNode"):
        continue
    host, dns = peer.get("HostName") or "", peer.get("DNSName") or ""
    if match not in (host + " " + dns).lower():
        continue
    ips = peer.get("TailscaleIPs") or []
    ip = next((i for i in ips if i.replace(".", "").isdigit()), ips[0] if ips else "")
    print("%s\t%s\t%d" % (dns.split(".")[0] or host or "?", ip, 1 if peer.get("Online") else 0))
' <<<"$json"
    else
        die "Need jq or python3 to read the tailscale status."
    fi
}

# ----- 3. talking to a device ------------------------------------------------
SSH_OPTS=()
build_ssh_opts() {
    SSH_OPTS=(-p "$SSH_PORT" -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=4
        -o StrictHostKeyChecking=accept-new
        -o "UserKnownHostsFile=$KNOWN_HOSTS" -o LogLevel=ERROR)
    mkdir -p "$(dirname "$KNOWN_HOSTS")"
    if [[ -r "$SSH_KEY" ]]; then
        SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
    fi
    # Termux's Tailscale has no network interface; the SSH client has to go
    # through the tailscale command.
    if [[ "${PREFIX:-}" == */com.termux/* ]]; then
        SSH_OPTS+=(-o "ProxyCommand=$TAILSCALE nc %h %p")
    fi
}

# can_ask: is there a terminal to type a password on?
can_ask() { { : </dev/tty; } 2>/dev/null; }

# remote IP SCRIPTFILE -> prints the device's output; the exit status is ssh's.
# Keys and the agent first; if that is refused and a terminal is there, ssh asks
# for the device's SSH password.
remote() {
    local ip="$1" file="$2" out rc
    out="$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SSH_USER@$ip" bash -s <"$file" 2>&1)"
    rc=$?
    if ((rc != 0)) && [[ "$out" == *"Permission denied"* ]] && can_ask; then
        say "    key refused; enter the SSH password of that device" >&2
        out="$(ssh "${SSH_OPTS[@]}" -o PreferredAuthentications=password,keyboard-interactive \
            "$SSH_USER@$ip" bash -s <"$file" 2>&1)"
        rc=$?
    fi
    printf '%s\n' "$out"
    return "$rc"
}

# The script that runs on the device. Reports with "PATCH ..." lines.
build_remote_script() {
    local mode="$1"
    printf 'MODE=%s\nFORCE=%s\nNEW_VERSION=%s\n' "$mode" "$FORCE" "$NEW_VERSION"
    cat <<'EOF'
say() { echo "PATCH $*"; }
: "${PREFIX:=/data/data/com.termux/files/usr}"
export PREFIX PATH="$PREFIX/bin:$PATH"
if ! command -v pkg >/dev/null 2>&1 || [ ! -d "$PREFIX" ]; then
    say not-termux
    exit 0
fi
node="$HOME/.termux/node"
if [ -f "$node/update.sh" ]; then
    have=$(sed -n 's/^UPDATER_VERSION="\(.*\)"$/\1/p' "$node/update.sh")
    kind="v$have"
    newest=$(printf '%s\n%s\n' "$have" "$NEW_VERSION" | sort -V | tail -n1)
    if [ "$FORCE" != yes ] && [ "$have" = "$newest" ] && [ -n "$have" ]; then
        say "current $have"
        exit 0
    fi
elif [ -f "$HOME/.termux/autostart-worker.sh" ]; then
    kind=v1
else
    say unmanaged
    exit 0
fi
if [ "$MODE" = check ]; then
    say "needs-patch $kind"
    exit 0
fi
mkdir -p "$node" || { say "failed mkdir"; exit 0; }
cat >"$node/update.push" <<'__PATCH_EOF__'
EOF
    tr -d '\r' <"$UPDATER_FILE"
    cat <<'EOF'
__PATCH_EOF__
bash "$node/update.push" patch </dev/null
rc=$?
rm -f "$node/update.push"
[ "$rc" -eq 0 ] || say "failed $rc"
EOF
}

# ----- main ------------------------------------------------------------------
patch_device() {
    local ip="$2" mode="$3" file out line attempt=1 tries=3
    file="$(mktemp)"
    build_remote_script "$mode" >"$file"
    # A connection that drops is tried again. The patch on the device keeps
    # going when the connection is lost, and running it twice does no harm.
    while :; do
        out="$(remote "$ip" "$file")"
        grep -q '^PATCH ' <<<"$out" && break
        [[ "$out" == *"Permission denied"* ]] && break        # retrying cannot help
        ((attempt >= tries)) && break
        attempt=$((attempt + 1))
        say "    no answer from the device; trying again ($attempt/$tries)"
        sleep $((attempt * 4))
    done
    rm -f "$file"
    line="$(grep '^PATCH ' <<<"$out" | tail -n1)"
    line="${line#PATCH }"
    # The first try applied the patch but its answer got lost: the device now
    # reports that it is current.
    if [[ "$mode" == patch && "$attempt" -gt 1 && "$line" == "current "* ]]; then
        say "  patched: updater ${line#current } (finished while the connection was down)"
        return 0
    fi
    case "$line" in
        "not-termux") say "  not a Termux device, skipped"; return 2 ;;
        "unmanaged") say "  Termux, but not set up by tailscale-termux (run install.sh there), skipped"; return 2 ;;
        "current "*) say "  already patched (updater ${line#current })"; return 3 ;;
        "needs-patch "*) say "  needs the patch (${line#needs-patch })"; return 0 ;;
        "ok "*)
            # ok VERSION boot=yes schedule=on|pending
            say "  patched: updater ${line#ok }"
            [[ "$line" == *"schedule=pending"* ]] &&
                say "  scheduled updates start once setup is finished (bash install.sh on the device)"
            return 0
            ;;
        "failed "*)
            say "  the patch failed on the device (${line#failed }); its output:"
            grep -v '^PATCH ' <<<"$out" | tail -n 8 | sed 's/^/    /'
            return 1
            ;;
    esac
    # No PATCH line: ssh itself failed.
    say "  could not run on the device: $(head -n1 <<<"$out")"
    [[ "$out" == *"Permission denied"* ]] &&
        say "  no SSH access: install a key (fleet-update.py setup-keys) or run in a terminal to type the password"
    return 1
}

matches_only() { # name
    local text
    ((${#ONLY[@]})) || return 0
    for text in "${ONLY[@]}"; do
        [[ "${1,,}" == *"${text,,}"* ]] && return 0
    done
    return 1
}

main() {
    while (($#)); do
        case "$1" in
            --check) CHECK_ONLY=yes ;;
            --force) FORCE=yes ;;
            --only) shift; [[ -n "${1:-}" ]] || die "--only needs a value"; ONLY+=("$1") ;;
            --match) shift; [[ -n "${1:-}" ]] || die "--match needs a value"; MATCH="$1" ;;
            --script) shift; SCRIPT="${1:-}" ;;
            --key) shift; SSH_KEY="${1:-}" ;;
            --port) shift; SSH_PORT="${1:-}" ;;
            --user) shift; SSH_USER="${1:-}" ;;
            -h | --help) usage; exit 0 ;;
            *) usage >&2; exit 2 ;;
        esac
        shift
    done
    have ssh || die "ssh is not installed."
    find_tailscale
    load_updater
    build_ssh_opts

    local lines name ip online mode=patch
    [[ "$CHECK_ONLY" == yes ]] && mode=check
    lines="$(list_matches "$(status_json)")" || exit 1
    if [[ -z "$lines" ]]; then
        say "No device with \"$MATCH\" in its name on this tailnet."
        exit 0
    fi

    local patched=0 current=0 skipped=0 failed=0 offline=0 rc
    while IFS=$'\t' read -r name ip online; do
        matches_only "$name" || continue
        say "$name ($ip)"
        if [[ "$online" != 1 || -z "$ip" ]]; then
            say "  offline, skipped"
            offline=$((offline + 1))
            continue
        fi
        patch_device "$name" "$ip" "$mode"
        rc=$?
        case "$rc" in
            0) patched=$((patched + 1)) ;;
            2) skipped=$((skipped + 1)) ;;
            3) current=$((current + 1)) ;;
            *) failed=$((failed + 1)) ;;
        esac
    done <<<"$lines"

    echo
    if [[ "$CHECK_ONLY" == yes ]]; then
        say "$patched need the patch, $current already patched, $skipped skipped, $offline offline, $failed unreachable"
    else
        say "$patched patched, $current already patched, $skipped skipped, $offline offline, $failed failed"
    fi
    ((failed == 0))
}

main "$@"
