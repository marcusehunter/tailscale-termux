#!/data/data/com.termux/files/usr/bin/bash
# =============================================================================
#  Termux node setup: upgrade, sshd service, boot autostart, Tailscale
#  Native Termux only (no root, chroot or proot). apt-based Termux.
#
#  Run:  bash install.sh          set up, or update if already set up
#        bash install.sh --full   force the full setup again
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
    step "2/6  Installing termux-services, OpenSSH and tmux"
    apt_do install termux-services openssh tmux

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

    info "Open the link below and sign in. The script continues by itself."
    ts up 2>&1 | while IFS= read -r line; do
        printf '%s\n' "$line"
        if [[ "$line" =~ https://[^[:space:]]+ ]]; then
            termux-open-url "${BASH_REMATCH[0]}" </dev/null >/dev/null 2>&1 || true
        fi
    done || die "'tailscale up' failed. Run the script again."

    for ((i = 0; i < 60; i++)); do
        [[ "$(ts_state)" == Running ]] && return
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

# ----- 6. cleanup and password -----------------------------------------------
cleanup() {
    step "6/6  Cleaning up"
    apt_do autoremove
    apt-get clean
    rm -rf "$HOME/.cache/tailscale-termux"
    rm -f "${TMPDIR:-$PREFIX/tmp}"/ts-install.*
}

set_password() {
    step "Set your SSH password"
    if [[ -f "$HOME/.termux_authinfo" ]]; then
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

    step "Done"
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
    info "In Android settings: set battery use to Unrestricted for Termux and Termux:Boot."
}

main() {
    local full=no
    case "${1:-}" in
        "") ;;
        --full) full=yes ;;
        *) die "usage: bash install.sh [--full]" ;;
    esac
    trap 'warn "Stopped at line $LINENO. Fix the problem and run the script again."' ERR
    preflight

    if [[ "$full" == no ]] && is_installed; then
        step "Already set up: updating instead (use --full to set up again)"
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
    summary
}

main "$@"
exit 0