#!/data/data/com.termux/files/usr/bin/bash
# =============================================================================
#  Termux node setup: upgrade, sshd service, boot autostart, Tailscale
#  Native Termux only (no root, chroot or proot). apt-based Termux.
#
#  Run:  bash install.sh                set up, or update if already set up
#        bash install.sh --full         force the full setup again
#        bash install.sh --shizuku-boot only add the Shizuku-Next start at boot
#                                       (see "Shizuku-Next at boot" below)
#
#  Before running: install the Termux:Boot app from the SAME source as Termux
#  (F-Droid or GitHub) and open it once.
# =============================================================================
set -Eeuo pipefail

# ----- settings --------------------------------------------------------------
RELAY_PORT=40000
# Tailscale comes from GitHub, not the apt repo, so "apt upgrade" never touches
# it. "yes" = boot and scheduled updates also run tailscale-update.
UPDATE_TAILSCALE_ON_BOOT=yes
TS_INSTALLER_URL="https://raw.githubusercontent.com/bropines/tailscale-termux-cli/main/remote-install.sh"
# Where update.sh is published, and whether phones may replace it with a newer
# published version by themselves ("no" = only when you rerun install.sh).
UPDATE_URL="https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/update.sh"
SELF_UPDATE=yes
# Sign-in: show a QR code next to the login link, so that you can scan it with
# another device (handy for a TV box, where nobody can tap a link).
SHOW_QR=yes
# The device's name in Tailscale: the phone model plus this ending, for example
# "pixel-7-termux". A number is added when the name is already taken ("-2", "-3").
# Keeping "termux" in the name lets remoteupdatepatch.sh find the device.
# To pick the whole name yourself, run: NODE_HOSTNAME=livingroom-termux bash install.sh
HOSTNAME_SUFFIX="-termux"
# The SSH password set during setup. Everyone who knows it and is on the same
# network can log in, so change it afterwards: run fleet-password-change.py on
# your computer, or "passwd" on the phone. Leave this empty to be asked instead.
SSH_PASSWORD="localhost"
# Shizuku-Next at boot, for phones where it cannot start itself (Android 10 or
# older that are not a TV and not rooted). "yes" = also install adb here and a
# Termux:Boot script that connects to the phone's own "ADB over network" port and
# runs Shizuku-Next's start script. It only works if that port is open at boot:
# the phone must keep ADB over network switched on across restarts. Normally left
# to remote-install.sh, which sets it for the phones that need it:
#   SHIZUKU_BOOT=yes SHIZUKU_ADB_PORT=5555 bash install.sh
SHIZUKU_BOOT="${SHIZUKU_BOOT:-no}"
SHIZUKU_ADB_PORT="${SHIZUKU_ADB_PORT:-5555}"
SHIZUKU_PKG="moe.shizuku.privileged.api"
# -----------------------------------------------------------------------------

export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none

NODE_DIR="$HOME/.termux/node"
UPDATER="$NODE_DIR/update.sh"
BOOT_SCRIPT="$HOME/.termux/boot/00-autostart"
V1_WORKER="$HOME/.termux/autostart-worker.sh"
LOG_DIR="$HOME/autostart-logs"

# Never prompt; keep the existing config file when a package ships a new one.
APT_OPTS=(-y
    -o Dpkg::Options::=--force-confdef
    -o Dpkg::Options::=--force-confold
    -o DPkg::Lock::Timeout=300)

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

apt_do() { apt-get "${APT_OPTS[@]}" "$@" </dev/null; }

# Retry a command: retry <attempts> <delay-seconds> <command...>
retry() {
    local attempts=$1 delay=$2 i
    shift 2
    for ((i = 1; i <= attempts; i++)); do
        "$@" && return 0
        ((i < attempts)) || break
        warn "Attempt $i/$attempts failed; retrying in ${delay}s..."
        sleep "$delay"
    done
    return 1
}

# shellcheck disable=SC2329  # called through retry()
refresh_lists() {
    pkg update </dev/null || true          # lets pkg pick a working mirror
    apt-get update -o APT::Update::Error-Mode=any </dev/null
}

# Start the termux-services supervisor in THIS shell (no Termux restart needed).
start_service_daemon() {
    # shellcheck disable=SC1091
    . "$PREFIX/etc/profile.d/start-services.sh"
}

# runsvdir needs a few seconds to notice a newly installed service.
wait_for_service() {
    local i
    for ((i = 0; i < 30; i++)); do
        sv status "$1" >/dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}

ts() { tailscale-cli "$@" </dev/null; }

ts_state() {
    { ts status --json 2>/dev/null || true; } |
        sed -n 's/.*"BackendState": *"\([^"]*\)".*/\1/p'
}

# ----- the device's name in Tailscale ----------------------------------------
# Without a name of its own, Tailscale uses the one Android reports, which is
# "localhost" on most phones, so every phone would sign in under the same name.
slug() { tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]\{1,\}/-/g; s/^-//; s/-$//'; }

android_prop() {
    { getprop "$1" || /system/bin/getprop "$1"; } 2>/dev/null
}

# The name this device should get, before any number is added.
wanted_hostname() {
    local model name
    if [[ -n "${NODE_HOSTNAME:-}" ]]; then
        printf '%s' "$NODE_HOSTNAME" | slug
        return
    fi
    model="$(android_prop ro.product.model)"
    [[ -n "$model" ]] || model="$(android_prop ro.product.device)"
    [[ -n "$model" ]] || model=phone
    # The model is cut short if need be, never the ending: "termux" stays in the name.
    model="$(printf '%s' "$model" | slug)"
    name="$(printf '%s%s' "${model:0:40}" "$HOSTNAME_SUFFIX" | slug)"
    printf '%s' "$name"
}

# Names the other devices in the tailnet use, one per line, lower case.
taken_names() {
    { ts status --json 2>/dev/null || true; } |
        jq -r '.Peer[]? | (.DNSName // empty), (.HostName // empty)' 2>/dev/null |
        sed 's/\..*//' | tr '[:upper:]' '[:lower:]'
}

# The base name, or the first of base-2, base-3, ... that no other device uses.
unique_hostname() {
    local base="$1" taken n=2 name="$1"
    taken="$(taken_names)"
    while grep -qxF -- "$name" <<<"$taken"; do
        name="$base-$n"
        n=$((n + 1))
    done
    printf '%s' "$name"
}

# Once signed in, the name is final only if nobody else has it.
settle_hostname() {
    local want="$1" final current
    final="$(unique_hostname "$want")"
    current="$(ts status --json 2>/dev/null | jq -r '.Self.DNSName // empty' 2>/dev/null | sed 's/\..*//')"
    if [[ "$final" != "${current,,}" ]]; then
        if ts set --hostname="$final"; then
            info "Device name: $final"
        else
            warn "Could not set the device name to $final; it stays ${current:-unchanged}."
        fi
    else
        info "Device name: $final"
    fi
}

# ----- sign-in, with a QR code -------------------------------------------------
# Runs "tailscale up", shows its output, and opens the login link. The output
# is also kept in the file $1, for the caller. $2 = "qrencode" draws the QR code
# for the link itself, for a Tailscale that has no QR option.
login_run() {
    local log="$1" qrtool="$2"
    shift 2
    ts up "$@" 2>&1 | tee "$log" | while IFS= read -r line; do
        printf '%s\n' "$line"
        if [[ "$line" =~ https://[^[:space:]]+ ]]; then
            [[ "$qrtool" == qrencode ]] && qrencode -t UTF8 "${BASH_REMATCH[0]}" 2>/dev/null
            termux-open-url "${BASH_REMATCH[0]}" </dev/null >/dev/null 2>&1 || true
        fi
    done
    return "${PIPESTATUS[0]}"
}

sign_in() {
    local want="$1" log
    log="$(mktemp "${TMPDIR:-$PREFIX/tmp}/ts-login.XXXXXX")"
    if [[ "$SHOW_QR" == yes ]]; then
        info "Open the link below, or scan the QR code with another device. The script continues by itself."
        if login_run "$log" none --qr --qr-format=small --hostname="$want"; then
            rm -f "$log"
            return 0
        fi
        # An old Tailscale build rejects the QR option; draw the code ourselves.
        if grep -q 'flag provided but not defined' "$log"; then
            warn "This Tailscale build has no QR option; drawing the QR code here instead."
            apt_do install qrencode >/dev/null 2>&1 || warn "Could not install qrencode; showing the link only."
            login_run "$log" qrencode --hostname="$want" && { rm -f "$log"; return 0; }
        fi
    else
        info "Open the link below and sign in. The script continues by itself."
        login_run "$log" none --hostname="$want" && { rm -f "$log"; return 0; }
    fi
    rm -f "$log"
    die "'tailscale up' failed. Run the script again."
}

# ----- 0. sanity checks ------------------------------------------------------
preflight() {
    [[ "${PREFIX:-}" == /data/data/com.termux/* ]] || die "Run this inside native Termux."
    [[ "$(id -u)" != 0 ]] || die "Do not run this as root."
    command -v apt-get >/dev/null || die "This script supports apt-based Termux only."
    # Keep Android from suspending Termux while you are off signing in.
    termux-wake-lock || warn "Could not acquire a wake lock."
}

# ----- the updater -----------------------------------------------------------
# Setup finished before: either the v2 marker, or everything a completed
# version 1 run leaves behind (its worker, Tailscale and an SSH password).
is_installed() {
    [[ -f "$NODE_DIR/installed" ]] && return 0
    [[ -f "$V1_WORKER" && -f "$HOME/.termux_authinfo" ]] && command -v tailscale-cli >/dev/null
}

# Complete, parseable update.sh (not an error page or half a download).
valid_updater() {
    [[ -s "$1" ]] && grep -q '^UPDATER_VERSION="' "$1" &&
        [[ "$(tail -n1 "$1")" == 'main "$@"; exit' ]] &&
        bash -n "$1" 2>/dev/null
}

# Sets UPDATER_SRC to the update.sh to run: the one next to this script, else
# the installed one, else a download. update.sh itself keeps the newest copy.
get_updater() {
    local here="${BASH_SOURCE[0]:-}" tmp="$NODE_DIR/update.download"
    mkdir -p "$NODE_DIR"
    if [[ -f "$here" ]] && valid_updater "$(dirname "$here")/update.sh"; then
        UPDATER_SRC="$(dirname "$here")/update.sh"
    elif [[ -f "$UPDATER" ]]; then
        UPDATER_SRC="$UPDATER"
    else
        info "Downloading update.sh"
        if curl -fsSL --connect-timeout 20 --max-time 120 "$UPDATE_URL" -o "$tmp" &&
            valid_updater "$tmp"; then
            mv "$tmp" "$UPDATER"
            UPDATER_SRC="$UPDATER"
        else
            rm -f "$tmp"
            die "Could not get update.sh from $UPDATE_URL. Publish it there, or put it next to install.sh."
        fi
    fi
}

# Creates ~/storage (links to Downloads, DCIM, etc.). Asked early so that the
# Android permission prompt appears while you are still watching.
setup_storage() {
    step "Setting up shared storage access"
    # If ~/storage exists, running it again would stop to ask about rebuilding it.
    if [[ -d "$HOME/storage" ]]; then
        info "$HOME/storage already exists, leaving it as it is."
        return
    fi
    info "Tap Allow on the Android prompt."
    termux-setup-storage </dev/null || warn "termux-setup-storage reported an error."
    local i
    for ((i = 0; i < 60; i++)); do
        if [[ -d "$HOME/storage/shared" ]]; then
            info "Storage is ready."
            return
        fi
        sleep 1
    done
    warn "Storage access not granted; continuing. Run termux-setup-storage later if needed."
}

# ----- 1. update and upgrade -------------------------------------------------
upgrade_all() {
    step "1/6  Updating and upgrading all packages"
    # Finish anything a previously interrupted run left half-configured.
    dpkg --force-confdef --force-confold --configure -a </dev/null || true
    retry 5 10 refresh_lists || die "Could not refresh package lists. Check the network or run termux-change-repo."
    apt_do full-upgrade
}

# ----- 2. services, SSH, tmux ------------------------------------------------
# Stop only the listener (found through its pid file), so that SSH sessions
# already open, including the one running this script, stay up.
stop_manual_sshd() {
    local pid
    pid="$(cat "$PREFIX/var/run/sshd.pid" 2>/dev/null)" || return 0
    [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" == sshd ]] && kill "$pid" 2>/dev/null
    return 0
}

install_base() {
    step "2/6  Installing termux-services, OpenSSH, tmux and jq"
    apt_do install termux-services openssh tmux jq openssl-tool

    start_service_daemon
    wait_for_service sshd || die "The service supervisor did not start. Close Termux completely, reopen it and rerun."

    # A manually started sshd would hold port 8022 and make the service crash-loop.
    sv status sshd | grep -q '^run:' || stop_manual_sshd
    sv-enable sshd
    sleep 2
    sv status sshd | grep -q '^run:' || warn "sshd is not up yet; check: sv status sshd"
}

# ----- 3. boot and scheduled updates -------------------------------------------
setup_autostart() {
    step "3/6  Setting up boot and scheduled updates"
    get_updater
    NODE_UPDATE_URL="$UPDATE_URL" NODE_SELF_UPDATE="$SELF_UPDATE" \
        NODE_UPDATE_TAILSCALE="$UPDATE_TAILSCALE_ON_BOOT" \
        bash "$UPDATER_SRC" install </dev/null || die "Could not set up autostart."
    info "Boot script : $BOOT_SCRIPT"
    info "Logs        : $LOG_DIR/"
}

# ----- 4. Tailscale ----------------------------------------------------------
install_tailscale() {
    step "4/6  Installing Tailscale (bropines/tailscale-termux-cli)"
    if command -v tailscale-cli >/dev/null; then
        info "Already installed, skipping the installer."
    else
        # Dependencies of the .deb, installed up front so it configures cleanly.
        apt_do install curl wget procps coreutils zstd resolv-conf
        local installer
        installer="$(mktemp "${TMPDIR:-$PREFIX/tmp}/ts-install.XXXXXX")"
        retry 3 15 curl -fsSL "$TS_INSTALLER_URL" -o "$installer" ||
            die "Could not download the Tailscale installer."
        retry 3 30 bash "$installer" </dev/null ||
            die "Tailscale installation failed (GitHub may be rate-limiting; try again later)."
        rm -f "$installer"
    fi

    wait_for_service tailscaled || die "tailscaled service not found."
    sv-enable tailscaled

    local i
    for ((i = 0; i < 30; i++)); do
        [[ -S "$HOME/.tailscale/tailscaled.sock" ]] && break
        sleep 1
    done
    [[ -S "$HOME/.tailscale/tailscaled.sock" ]] || die "tailscaled did not start. Check: tailscaled-log"
    sleep 2

    if [[ "$(ts_state)" == Running ]]; then
        info "Already signed in."
        return
    fi

    local want
    want="$(wanted_hostname)"
    sign_in "$want"

    for ((i = 0; i < 60; i++)); do
        if [[ "$(ts_state)" == Running ]]; then
            settle_hostname "$want"
            return
        fi
        sleep 2
    done
    die "Tailscale is not connected (state: $(ts_state)). Finish signing in, then rerun."
}

# ----- 5. node settings ------------------------------------------------------
RELAY_OK=yes
configure_node() {
    step "5/6  Enabling exit node, accept-routes and peer relay"
    ts set --advertise-exit-node=true --accept-routes=true ||
        die "Could not set exit node / accept routes."
    if ! ts set --relay-server-port="$RELAY_PORT"; then
        RELAY_OK=no
        warn "The daemon refused the peer relay setting; continuing without it."
    fi
}

# ----- optional: Shizuku-Next at boot -----------------------------------------
# Shizuku-Next starts itself at boot only on Android 11+, Android TV or root. On
# older phones this does it from here: adb (from the android-tools package) talks
# to the phone's own ADB-over-network port and runs Shizuku-Next's start script.
write_shizuku_start() {
    local helper="$NODE_DIR/shizuku-start.sh"
    mkdir -p "$NODE_DIR" "$HOME/.termux/boot" "$LOG_DIR"
    cat >"$helper" <<HELPER
#!$PREFIX/bin/bash
# Starts Shizuku-Next through adb over the network. Written by install.sh.
PKG="$SHIZUKU_PKG"
SERIAL="127.0.0.1:$SHIZUKU_ADB_PORT"
export PATH="$PREFIX/bin:\$PATH"
exec >>"$LOG_DIR/shizuku-start.log" 2>&1
echo "== \$(date)"
termux-wake-lock 2>/dev/null
running() { adb -s "\$SERIAL" shell "ps -A 2>/dev/null || ps" | grep -q shizuku_server; }
for _ in \$(seq 1 90); do
    adb connect "\$SERIAL" >/dev/null 2>&1
    if [ "\$(adb -s "\$SERIAL" get-state 2>&1)" = device ]; then
        if running; then echo "already running"; adb disconnect "\$SERIAL" >/dev/null 2>&1; exit 0; fi
        script="/sdcard/Android/data/\$PKG/start.sh"
        if adb -s "\$SERIAL" shell "test -f \$script"; then
            adb -s "\$SERIAL" shell "sh \$script"
        else
            apk="\$(adb -s "\$SERIAL" shell pm path "\$PKG" | tr -d '\r' | sed -n 's/^package://p' | head -n1)"
            for abi in arm64 arm x86_64 x86; do
                if adb -s "\$SERIAL" shell "test -f \${apk%/*}/lib/\$abi/libshizuku.so"; then
                    adb -s "\$SERIAL" shell "\${apk%/*}/lib/\$abi/libshizuku.so"
                    break
                fi
            done
        fi
        sleep 5
        if running; then echo "started"; else echo "did not start"; fi
        adb disconnect "\$SERIAL" >/dev/null 2>&1
        exit 0
    fi
    sleep 10
done
echo "gave up: no adb connection to \$SERIAL (is ADB over network on, and allowed?)"
HELPER
    chmod 700 "$helper"
    cat >"$HOME/.termux/boot/10-shizuku" <<BOOT
#!$PREFIX/bin/bash
nohup bash "$helper" >/dev/null 2>&1 &
BOOT
    chmod 700 "$HOME/.termux/boot/10-shizuku"
}

# Connect once so that the phone shows its "Allow USB debugging?" box, which has to
# be answered with "Always allow", otherwise the boot script is refused every time.
authorize_shizuku_adb() {
    local serial="127.0.0.1:$SHIZUKU_ADB_PORT" out answer state
    while true; do
        out="$(adb connect "$serial" 2>&1 </dev/null || true)"
        state="$(adb -s "$serial" get-state 2>&1 </dev/null || true)"
        [[ "$state" == device ]] && return 0
        if [[ "$out" == *refused* || "$out" == *"cannot connect"* || "$out" == *"failed to connect"* ]]; then
            warn "Nothing is listening on $serial: ADB over network is off on this phone."
            warn "Switch it on (Developer options > ADB over network / network debugging)."
        else
            info "On the phone: tick \"Always allow from this computer\" and tap Allow on the box that appeared."
        fi
        read -r -p "Enter = try again, s = skip (the boot script stays, but is refused until allowed): " answer </dev/tty || return 1
        [[ "$answer" =~ ^[Ss] ]] && return 1
    done
}

shizuku_boot() {
    step "Shizuku-Next at boot, through adb"
    retry 3 5 apt_do install android-tools || { warn "Could not install android-tools; skipping."; return 0; }
    write_shizuku_start
    info "Boot script : $HOME/.termux/boot/10-shizuku  (log: $LOG_DIR/shizuku-start.log)"
    if authorize_shizuku_adb; then
        info "Allowed. Starting Shizuku-Next now."
        bash "$NODE_DIR/shizuku-start.sh" </dev/null || true
        info "Result: $(tail -n1 "$LOG_DIR/shizuku-start.log" 2>/dev/null)"
    else
        warn "Not allowed yet. Run later: bash $NODE_DIR/shizuku-start.sh"
    fi
    warn "This works after a restart only while the phone keeps ADB over network on."
}

# ----- 6. cleanup and password -------------------------------------------------
cleanup() {
    step "6/6  Cleaning up"
    apt_do autoremove
    apt-get clean
    rm -rf "$HOME/.cache/tailscale-termux"
    rm -f "${TMPDIR:-$PREFIX/tmp}"/ts-install.*
}

set_password() {
    step "SSH password"
    if [[ -n "$SSH_PASSWORD" ]]; then
        # A password that is already there is never replaced by the default.
        if [[ -f "$HOME/.termux_authinfo" ]]; then
            info "A password is already set; leaving it as it is."
            return 0
        fi
        if printf '%s\n' "$SSH_PASSWORD" | bash "$UPDATER" set-password >/dev/null; then
            info "Password set to the default \"$SSH_PASSWORD\". Change it soon: fleet-password-change.py or passwd."
            return 0
        fi
        warn "Could not set the default password; please choose one now."
    elif [[ -f "$HOME/.termux_authinfo" ]]; then
        local answer
        read -r -p "A password is already set. Change it? [y/N] " answer </dev/tty
        [[ "$answer" =~ ^[Yy] ]] || return 0
    fi
    until passwd </dev/tty; do
        warn "Password was not set, try again (Ctrl+C to give up)."
    done
}

summary() {
    local ip
    ip="$(ts ip -4 2>/dev/null | head -n1 || true)"

    local name
    name="$(ts status --json 2>/dev/null | jq -r '.Self.DNSName // empty' 2>/dev/null | sed 's/\..*//')"

    step "Done"
    info "Device name        : ${name:-unknown}"
    info "SSH over Tailscale : ssh -p 8022 $(whoami)@${ip:-<tailscale-ip>}"
    info "Update now         : node-update"
    info "Update status      : node-update status"
    info "Autostart log      : tmux attach -t Autostart   (detach: Ctrl+B, D)"
    echo
    info "Finish in the admin console (https://login.tailscale.com/admin):"
    info " a) Machines > this phone > Edit route settings > allow 'Use as exit node'"
    if [[ "$RELAY_OK" == yes ]]; then
        info " b) Access controls: grant peer relay use, for example:"
        info "      {\"src\": [\"autogroup:member\"], \"dst\": [\"${ip:-<tailscale-ip>}\"],"
        info "       \"app\": {\"tailscale.com/cap/relay\": []}}"
        warn "Tailscale does not officially support peer relays on Android. Verify it"
        warn "from another device with: tailscale status | grep peer-relay"
    fi
    echo
    local state
    state="$(bash "$UPDATER" status </dev/null 2>/dev/null || true)"
    if [[ "$state" == *"still the default"* ]]; then
        warn "The SSH password is still the default \"$SSH_PASSWORD\"; anyone on your network"
        warn "who knows it can log in. Change it: fleet-password-change.py, or passwd here."
    fi
    info "In Android settings: set battery use to Unrestricted for Termux and Termux:Boot."
}

main() {
    local full=no
    case "${1:-}" in
        "") ;;
        --full) full=yes ;;
        --shizuku-boot)
            preflight
            shizuku_boot
            exit 0
            ;;
        *) die "usage: bash install.sh [--full | --shizuku-boot]" ;;
    esac
    trap 'warn "Stopped at line $LINENO. Fix the problem and run the script again."' ERR
    preflight

    if [[ "$full" == no ]] && is_installed; then
        step "Already set up: updating instead (use --full to set up again)"
        if [[ "$SHIZUKU_BOOT" == yes ]]; then shizuku_boot; fi
        get_updater
        exec bash "$UPDATER_SRC" now </dev/null
    fi

    { : </dev/tty; } 2>/dev/null || die "Run from an interactive terminal (needed for the password)."
    setup_storage
    upgrade_all
    install_base
    setup_autostart
    install_tailscale
    configure_node
    cleanup
    set_password
    # Marks setup as complete and switches scheduled updates on.
    bash "$UPDATER" finish </dev/null || warn "Could not enable scheduled updates; run: node-update"
    if [[ "$SHIZUKU_BOOT" == yes ]]; then shizuku_boot; fi
    summary
}

main "$@"
exit 0