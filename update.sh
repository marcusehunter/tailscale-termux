#!/data/data/com.termux/files/usr/bin/bash
# =============================================================================
#  Termux node updater. Also upgrades a version 1 install in place.
#
#  node-update            update everything now (same as: bash update.sh)
#  node-update status     show version, last successful update and services
#
#  Used internally: run, launch, scheduler, install, finish
#  Used by fleet-update.py: start, report
#  Used by remoteupdatepatch.sh: patch
#  Used by install.sh and fleet-password-change.py: set-password (new password on stdin)
#
#  Releasing a change: bump UPDATER_VERSION, or phones will not pick it up.
#  Keep the last line of this file as it is; downloads are checked against it.
# =============================================================================
UPDATER_VERSION="2.6.0"
set -uo pipefail

DEFAULT_UPDATE_URL="https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/update.sh"

export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none

NODE_DIR="$HOME/.termux/node"
SELF="$NODE_DIR/update.sh"
CONFIG="$NODE_DIR/config"               # settings, edited by the user
LOCK="$NODE_DIR/lock"
INSTALLED="$NODE_DIR/installed"         # setup (install.sh) finished
APPLIED="$NODE_DIR/applied"             # updater version that wrote the autostart files
PENDING="$NODE_DIR/enable-pending"      # the scheduler service waits to be switched on
LAST_SUCCESS="$NODE_DIR/last-success"   # time of the last complete update (epoch seconds)
LAST_ATTEMPT="$NODE_DIR/last-attempt"   # epoch seconds of the last start
LAST_RESULT="$NODE_DIR/last-result"     # "<ok|failed|offline|interrupted> <version>"
AUTH_FILE="$HOME/.termux_authinfo"      # the SSH password, as Termux keeps it
DEFAULT_PASSWORD="localhost"            # what install.sh sets; change it afterwards
RUNNING="$NODE_DIR/running"             # exists from the start of a run until its result
BOOT_SCRIPT="$HOME/.termux/boot/00-autostart"
V1_WORKER="$HOME/.termux/autostart-worker.sh"
LOG_DIR="$HOME/autostart-logs"
SESSION="Autostart"
CHECK_INTERVAL=$((12 * 3600))   # seconds between the scheduler's checks
RETRY_AFTER=$((3 * 3600))       # seconds before a failed update is tried again
SERVICE="node-autoupdate"
SERVICE_DIR="${PREFIX:-}/var/service/$SERVICE"
TS_CACHE="$HOME/.cache/tailscale-termux"   # the Tailscale installer keeps its .deb here

APT_OPTS=(-y
    -o Dpkg::Options::=--force-confdef
    -o Dpkg::Options::=--force-confold
    -o DPkg::Lock::Timeout=300)

say() { echo "[$(date '+%F %T')] $*"; }
die() { echo "[x] $*" >&2; exit 1; }

# ----- versions and downloads ------------------------------------------------
version_of() { sed -n 's/^UPDATER_VERSION="\([0-9][0-9.]*\)"$/\1/p' "$1" 2>/dev/null | head -n1; }

version_gt() {
    [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

# Complete, parseable copy of this script (not an error page or half a download).
valid_script() {
    [[ -s "$1" && -n "$(version_of "$1")" ]] &&
        [[ "$(tail -n1 "$1")" == 'main "$@"; exit' ]] &&
        bash -n "$1" 2>/dev/null
}

fetch() {
    local tmp="$1.part"
    if curl -fsSL --connect-timeout 20 --max-time 120 "$UPDATE_URL" -o "$tmp" &&
        valid_script "$tmp"; then
        mv "$tmp" "$1"
    else
        rm -f "$tmp"
        return 1
    fi
}

# Make sure $SELF exists and is at least as new as the file being run.
install_self() {
    local src="${BASH_SOURCE[0]:-}"
    if [[ -f "$src" ]]; then
        [[ "$src" -ef "$SELF" ]] && return 0
        if [[ ! -f "$SELF" ]] || version_gt "$UPDATER_VERSION" "$(version_of "$SELF")"; then
            cp "$src" "$SELF.new" && mv "$SELF.new" "$SELF" || return 1
        fi
    elif [[ ! -f "$SELF" ]]; then   # piped: curl ... | bash
        fetch "$SELF" || return 1
    fi
}

# Replace $SELF if the published copy is newer. Returns 0 only if replaced.
self_update() {
    [[ "$SELF_UPDATE" == yes && -n "$UPDATE_URL" ]] || return 1
    local tmp="$NODE_DIR/update.download" new
    if ! fetch "$tmp"; then
        say "Could not check for a newer updater; continuing"
        return 1
    fi
    new="$(version_of "$tmp")"
    if ! version_gt "$new" "$UPDATER_VERSION"; then
        rm -f "$tmp"
        return 1
    fi
    say "Updating the updater: $UPDATER_VERSION -> $new"
    mv "$tmp" "$SELF"
}

# ----- settings --------------------------------------------------------------
load_config() {
    UPDATE_URL="${NODE_UPDATE_URL-$DEFAULT_UPDATE_URL}"
    SELF_UPDATE="${NODE_SELF_UPDATE-yes}"
    UPDATE_TAILSCALE="${NODE_UPDATE_TAILSCALE-yes}"
    # Version 1 stored this choice inside its worker script; carry it over.
    if [[ ! -f "$CONFIG" && -f "$V1_WORKER" ]]; then
        local old
        old="$(sed -n 's/^UPDATE_TAILSCALE=//p' "$V1_WORKER" | head -n1)"
        [[ "$old" == yes || "$old" == no ]] && UPDATE_TAILSCALE="$old"
    fi
    # shellcheck disable=SC1090
    [[ -f "$CONFIG" ]] && . "$CONFIG"
    return 0
}

save_config() {
    {
        echo "# Node settings. Edit freely; updates keep these values."
        printf 'UPDATE_URL=%q\n' "$UPDATE_URL"
        printf 'SELF_UPDATE=%q\n' "$SELF_UPDATE"
        printf 'UPDATE_TAILSCALE=%q\n' "$UPDATE_TAILSCALE"
    } >"$CONFIG"
}

# ----- generated files (rewritten whenever the version changes) --------------
v1_complete() {
    [[ -f "$V1_WORKER" && -f "$HOME/.termux_authinfo" ]] && command -v tailscale-cli >/dev/null
}

write_boot_script() {
    mkdir -p "$HOME/.termux/boot" || return 1
    {
        printf '#!%s/bin/bash\n' "$PREFIX"
        echo "# Generated by update.sh; changes here are overwritten."
        echo "termux-wake-lock"
        printf 'export PREFIX=%q\n' "$PREFIX"
        # shellcheck disable=SC2016
        printf 'export PATH=%q:"$PATH"\n' "$PREFIX/bin"
        printf '. %q\n' "$PREFIX/etc/profile.d/start-services.sh"
        printf 'exec bash %q launch\n' "$SELF"
    } >"$BOOT_SCRIPT" && chmod 700 "$BOOT_SCRIPT"
}

# A supervised service that starts the scheduled updates.
write_service() {
    local new=no
    [[ -d "$SERVICE_DIR" ]] || new=yes
    mkdir -p "$SERVICE_DIR/log" || return 1
    if [[ "$new" == yes ]]; then
        # Stay down until the current setup or update has finished.
        : >"$SERVICE_DIR/down"
        : >"$PENDING"
    fi
    {
        printf '#!%s/bin/sh\n' "$PREFIX"
        echo "exec 2>&1"
        echo "unset TMUX"
        printf 'export HOME=%q PREFIX=%q\n' "$HOME" "$PREFIX"
        printf 'exec bash %q scheduler\n' "$SELF"
    } >"$SERVICE_DIR/run" && chmod 700 "$SERVICE_DIR/run" || return 1
    ln -sf "$PREFIX/share/termux-services/svlogger" "$SERVICE_DIR/log/run" || return 1
    if [[ "$new" == no && ! -e "$SERVICE_DIR/down" ]]; then
        sv restart "$SERVICE" >/dev/null 2>&1 || true
    fi
}

write_command() {
    {
        printf '#!%s/bin/bash\n' "$PREFIX"
        printf 'exec bash %q "$@"\n' "$SELF"
    } >"$PREFIX/bin/node-update" && chmod 700 "$PREFIX/bin/node-update"
}

needs_apply() { [[ "$(cat "$APPLIED" 2>/dev/null)" != "$UPDATER_VERSION" || -f "$V1_WORKER" ]]; }

# Idempotent: brings any earlier layout up to this version.
apply() {
    mkdir -p "$NODE_DIR" "$LOG_DIR" || return 1
    if [[ -f "$V1_WORKER" ]]; then
        say "Upgrading a version 1 install"
        # Backups stay outside boot/: Termux:Boot runs every file in there.
        mkdir -p "$NODE_DIR/backup-v1" || return 1
        cp -p "$V1_WORKER" "$NODE_DIR/backup-v1/" || return 1
        [[ -f "$BOOT_SCRIPT" ]] && cp -p "$BOOT_SCRIPT" "$NODE_DIR/backup-v1/"
        if v1_complete; then
            : >"$INSTALLED"
        else
            say "WARNING: version 1 setup looks unfinished. Run: bash install.sh --full"
        fi
    fi
    write_boot_script && write_service && write_command || return 1
    rm -f "$V1_WORKER"   # only once its replacement is in place
    save_config
    echo "$UPDATER_VERSION" >"$APPLIED"
}

enable_service_if_pending() {
    [[ -f "$PENDING" ]] || return 0
    local i
    for ((i = 0; i < 20; i++)); do
        sv status "$SERVICE" >/dev/null 2>&1 && break
        sleep 1
    done
    if sv-enable "$SERVICE"; then
        rm -f "$PENDING"
        say "Scheduled updates enabled"
    else
        say "WARNING: could not enable scheduled updates yet; will retry on the next run"
    fi
}

start_service_daemon() {
    # shellcheck disable=SC1091
    . "$PREFIX/etc/profile.d/start-services.sh"
}

# ----- locking ---------------------------------------------------------------
# The lock is a symlink whose target is the owner's PID (created atomically).
lock_busy() {
    local pid
    pid="$(readlink "$LOCK" 2>/dev/null)" || return 1
    [[ "$pid" != "$$" ]] && kill -0 "$pid" 2>/dev/null &&
        tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -q 'update\.sh'
}

acquire_lock() {
    ln -s "$$" "$LOCK" 2>/dev/null && return 0
    [[ "$(readlink "$LOCK")" == "$$" ]] && return 0   # re-exec after self-update
    lock_busy && return 1
    rm -f "$LOCK"                                     # left over from a reboot
    ln -s "$$" "$LOCK" 2>/dev/null
}

# shellcheck disable=SC2329  # called by the EXIT trap
release_lock() {
    [[ "$(readlink "$LOCK" 2>/dev/null)" == "$$" ]] && rm -f "$LOCK"
}

# ----- the update itself -----------------------------------------------------
refresh_lists() {
    pkg update </dev/null || true
    apt-get update -o APT::Update::Error-Mode=any </dev/null
}

wait_for_lists() {
    local i
    for ((i = 1; i <= 60; i++)); do
        refresh_lists && return 0
        say "Network not ready (attempt $i/60); retrying in 10s"
        sleep 10
    done
    return 1
}

update_tailscale() {
    [[ "$UPDATE_TAILSCALE" == yes ]] || return 0
    command -v tailscale-update >/dev/null || return 0
    say "Checking for a Tailscale update"
    local rc=0
    tailscale-update </dev/null || rc=1
    rm -rf "$TS_CACHE"
    # The installer stops the daemon first; never leave it stopped.
    [[ -e "$PREFIX/var/service/tailscaled/down" ]] || sv up tailscaled
    return "$rc"
}

# Outcome of the latest run, read by fleet-update.py.
RESULT_WRITTEN=no
result() {
    echo "$1 $UPDATER_VERSION" >"$LAST_RESULT"
    rm -f "$RUNNING"
    RESULT_WRITTEN=yes
}

# Runs when a run ends by itself without a result. A run killed by a signal
# (a closed tmux window, a stop request, the phone running out of memory) cannot
# run this; "report" notices it from the leftover $RUNNING file instead.
# shellcheck disable=SC2329  # called by the EXIT trap
end_run() {
    [[ "$RESULT_WRITTEN" == yes ]] || result interrupted
    release_lock
}

do_run() {
    if ! acquire_lock; then
        say "An update is already running"
        return 0
    fi
    trap end_run EXIT
    date +%s >"$LAST_ATTEMPT"
    rm -f "$LAST_RESULT"
    date +%s >"$RUNNING"

    say "Update run (updater $UPDATER_VERSION)"
    termux-wake-lock || say "WARNING: no wake lock"
    start_service_daemon
    if needs_apply; then
        apply || say "ERROR: could not rewrite the autostart files"
    fi

    if ! wait_for_lists; then
        say "No network; will try again later"
        enable_service_if_pending
        result offline
        return 1
    fi

    if [[ "${1:-}" != --self-updated ]] && self_update; then
        exec bash "$SELF" run --self-updated
    fi

    local ok=yes
    say "Upgrading all packages"
    dpkg --force-confdef --force-confold --configure -a </dev/null
    apt-get "${APT_OPTS[@]}" full-upgrade </dev/null || ok=no
    apt-get clean
    update_tailscale || ok=no

    enable_service_if_pending
    sv status sshd tailscaled
    if [[ "$ok" == yes ]]; then
        date +%s >"$LAST_SUCCESS"
        result ok
        say "Update complete"
    else
        result failed
        say "ERROR: update finished with problems (see above)"
        return 1
    fi
}

# ----- running in tmux, and the scheduled trigger ----------------------------
prune_logs() {
    # Keep the 30 newest, counting the one about to be created.
    # shellcheck disable=SC2012  # our own timestamped names
    ls -1t "$LOG_DIR"/*.log 2>/dev/null | tail -n +30 | xargs -r rm -f
}

# Start a logged run in the tmux session "Autostart" (boot and scheduled).
launch() {
    lock_busy && return 0
    mkdir -p "$LOG_DIR"
    prune_logs
    date +%s >"$LAST_ATTEMPT"   # stops the scheduler starting a twin

    local log cmd pipe
    log="$LOG_DIR/autostart-$(date +%Y%m%d-%H%M%S).log"
    cmd="bash '$SELF' run"
    pipe="sed -u -e 's/\x1b\[[0-9;?]*[a-zA-Z]//g' -e 's/\r//g' >> '$log'"
    unset TMUX

    # pipe-pane goes in the same tmux call so that no output is missed.
    if tmux has-session -t "=$SESSION" 2>/dev/null; then
        tmux new-window -d -t "=$SESSION:" -n update "$cmd" \; \
            pipe-pane -o -t "=$SESSION:update" "$pipe" && return 0
    else
        tmux new-session -d -s "$SESSION" -x 200 -y 50 "$cmd; exec bash -il" \; \
            pipe-pane -o -t "=$SESSION:" "$pipe" && return 0
    fi
    # e.g. tmux was upgraded while an old server is still running
    nohup bash "$SELF" run >>"$log" 2>&1 </dev/null &
}

# When the last update completed, in epoch seconds (0 = never). Versions before
# 2.5.0 stored a date instead.
last_success() {
    local value
    value="$(cat "$LAST_SUCCESS" 2>/dev/null)"
    if [[ "$value" =~ ^[0-9]+$ ]]; then
        echo "$value"
    elif [[ -n "$value" ]]; then
        date -d "$value" +%s 2>/dev/null || echo 0
    else
        echo 0
    fi
}

# Due when no complete update has happened yet today; a failed or unfinished
# run is not tried again for 3 hours.
due() {
    local now attempt done_on
    now="$(date +%s)"
    attempt="$(cat "$LAST_ATTEMPT" 2>/dev/null)"
    done_on="$(date -d "@$(last_success)" +%F 2>/dev/null)"
    [[ "$done_on" != "$(date +%F)" ]] && ((now - ${attempt:-0} >= RETRY_AFTER))
}

scheduler() {
    say "Update scheduler started (checks every $((CHECK_INTERVAL / 3600)) hours; one update a day)"
    sleep 120
    while true; do
        due && bash "$SELF" launch </dev/null
        sleep "$CHECK_INTERVAL"
    done
}

# ----- commands for people and for fleet-update.py ---------------------------
# Start of "now" and "start": continue with the installed copy of this script,
# which may be newer than the file being run, then bring the autostart files up
# to date. Takes the original arguments so that it can start itself again.
prepare() {
    install_self || die "Could not install the updater to $SELF"
    [[ "${BASH_SOURCE[0]:-}" -ef "$SELF" ]] || exec bash "$SELF" "$@"
    start_service_daemon
    if needs_apply; then
        apply || die "Could not write the autostart files."
    fi
}

# Commands that people or fleet-update.py start over SSH must not die with the
# connection. Without this, a dropped connection ends the script halfway: SIGHUP
# when the session closes, SIGPIPE on the next line it prints. So the real work
# runs as a child that ignores SIGHUP and writes into a file; the output is
# shown afterwards, to whoever is still listening.
shield() {
    [[ -z "${NODE_SHIELDED:-}" && -f "${BASH_SOURCE[0]:-}" ]] || return 0
    local out rc
    find "$NODE_DIR" -maxdepth 1 -name 'out.*' -mmin +60 -delete 2>/dev/null
    out="$(mktemp "$NODE_DIR/out.XXXXXX")" || return 0   # better unshielded than not at all
    trap '' HUP
    NODE_SHIELDED=1 bash "${BASH_SOURCE[0]}" "$@" >"$out" 2>&1 </dev/null
    rc=$?
    trap '' PIPE
    cat "$out" 2>/dev/null
    rm -f "$out"
    exit "$rc"
}

# Start a run that does not depend on the SSH session, then return at once.
start() {
    prepare start
    lock_busy || rm -f "$LAST_RESULT" "$RUNNING"
    launch
    echo "FLEET started $UPDATER_VERSION"
}

report() {
    if lock_busy; then
        echo "FLEET running"
    elif [[ -f "$LAST_RESULT" ]]; then
        echo "FLEET done $(cat "$LAST_RESULT")"
    elif [[ -f "$RUNNING" ]]; then   # the run died without a word
        echo "FLEET done interrupted $UPDATER_VERSION"
    else
        echo "FLEET none"
    fi
}

# Bring an older install (version 1 or an earlier 2.x) up to this version
# without updating any packages: updates at boot, the scheduler and the
# node-update command. Called by remoteupdatepatch.sh.
patch_install() {
    prepare patch
    # The first scheduled update then comes hours later, not minutes after the patch.
    [[ -f "$LAST_ATTEMPT" ]] || date +%s >"$LAST_ATTEMPT"
    # A version 1 install that was never finished is enabled by install.sh later.
    [[ -f "$INSTALLED" ]] && enable_service_if_pending
    local schedule=on
    [[ -f "$PENDING" || -e "$SERVICE_DIR/down" ]] && schedule=pending
    echo "PATCH ok $UPDATER_VERSION boot=$([[ -x "$BOOT_SCRIPT" ]] && echo yes || echo no) schedule=$schedule"
}

# ----- the SSH password ------------------------------------------------------
# Termux's "passwd" asks on the terminal, so it cannot be scripted. It stores
# nothing but 20 raw bytes in $AUTH_FILE: PBKDF2-HMAC-SHA1 of the password with
# the salt "Termux!" and 65536 rounds (termux/termux-auth). The same bytes are
# written here directly.

# Prints the 40 hex digits of that hash for the password given as $1.
password_hash() {
    local hex
    if command -v python3 >/dev/null 2>&1; then
        printf '%s' "$1" | python3 -c "import hashlib, sys; print(hashlib.pbkdf2_hmac('sha1', sys.stdin.buffer.read(), b'Termux!', 65536, 20).hex())" 2>/dev/null
        return
    fi
    command -v openssl >/dev/null 2>&1 || return 1
    hex="$(printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n')"
    openssl kdf -keylen 20 -kdfopt digest:SHA1 -kdfopt "hexpass:$hex" -kdfopt hexsalt:5465726d757821 \
        -kdfopt iter:65536 -binary PBKDF2 2>/dev/null | od -An -v -tx1 | tr -d ' \n'
}

# Same, checked: exactly 40 hex digits or nothing.
valid_password_hash() {
    local hash
    hash="$(password_hash "$1")" || return 1
    [[ "$hash" =~ ^[0-9a-f]{40}$ ]] && echo "$hash"
}

# set-password: the new password is the first line of standard input.
set_password() {
    local password hash format
    IFS= read -r password
    if [[ -z "$password" ]]; then
        echo "FLEET password-failed empty"
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1 && ! command -v openssl >/dev/null 2>&1; then
        apt-get install "${APT_OPTS[@]}" openssl-tool </dev/null >/dev/null 2>&1 || true
    fi
    if ! hash="$(valid_password_hash "$password")"; then
        echo "FLEET password-failed no-openssl"
        return 1
    fi
    # shellcheck disable=SC2001  # a backreference is needed
    format="$(sed 's/../\\x&/g' <<<"$hash")"
    # shellcheck disable=SC2059  # the format is made of \xNN escapes on purpose
    if (umask 077 && printf "$format" >"$AUTH_FILE.new") && [[ "$(wc -c <"$AUTH_FILE.new")" -eq 20 ]] &&
        mv "$AUTH_FILE.new" "$AUTH_FILE"; then
        echo "FLEET password-ok"
    else
        rm -f "$AUTH_FILE.new"
        echo "FLEET password-failed write"
        return 1
    fi
}

# Is the default password still the one in use? Prints nothing if unknown.
default_password_state() {
    local want have
    [[ -f "$AUTH_FILE" ]] || { echo none; return; }
    want="$(valid_password_hash "$DEFAULT_PASSWORD")" || return 0
    have="$(od -An -v -tx1 <"$AUTH_FILE" | tr -d ' \n')"
    [[ "$have" == "$want" ]] && echo default || echo changed
}

offer_storage() {
    [[ -t 1 && ! -d "$HOME/storage" ]] || return 0
    say "Requesting storage access; tap Allow on the Android prompt"
    termux-setup-storage </dev/null || true
}

now() {
    trap '' HUP   # a closed connection must not stop the preparation either
    prepare now
    offer_storage

    # Inside tmux a dropped connection is harmless. Anywhere else, including
    # "ssh phone node-update", run detached.
    if [[ -n "${TMUX:-}" ]]; then
        do_run
        return
    fi

    # Detached, so a dropped SSH session cannot interrupt the upgrade.
    local log pid
    mkdir -p "$LOG_DIR"
    prune_logs
    log="$LOG_DIR/update-$(date +%Y%m%d-%H%M%S).log"
    nohup bash "$SELF" run >>"$log" 2>&1 </dev/null &
    pid=$!
    echo "Log: $log"
    echo "Ctrl+C stops watching; the update keeps going."
    tail -n +1 -f --pid="$pid" "$log"
    wait "$pid"
}

status() {
    start_service_daemon
    echo "Updater version : $UPDATER_VERSION"
    local last
    last="$(last_success)"
    echo "Last successful : $( ((last > 0)) && date -d "@$last" '+%F %T' || echo never)"
    echo "Last run        : $(report | sed 's/^FLEET //')"
    case "$(default_password_state)" in
        default) echo "SSH password    : still the default ($DEFAULT_PASSWORD). Change it: passwd, or fleet-password-change.py on your computer" ;;
        changed) echo "SSH password    : changed from the default" ;;
        none) echo "SSH password    : not set" ;;
    esac
    echo "Settings        : $CONFIG"
    sv status sshd tailscaled "$SERVICE"
}

main() {
    [[ "${PREFIX:-}" == /data/data/com.termux/* ]] || die "Run this inside native Termux."
    [[ "$(id -u)" != 0 ]] || die "Do not run this as root."
    mkdir -p "$NODE_DIR" || die "Cannot create $NODE_DIR"
    load_config
    case "${1:-}" in start | patch) shield "$@" ;; esac

    case "${1:-now}" in
        now) now ;;
        run) do_run "${2:-}" ;;
        launch) launch ;;
        scheduler) scheduler ;;
        install)    # called by install.sh: its settings win over saved ones
            UPDATE_URL="${NODE_UPDATE_URL-$UPDATE_URL}"
            SELF_UPDATE="${NODE_SELF_UPDATE-$SELF_UPDATE}"
            UPDATE_TAILSCALE="${NODE_UPDATE_TAILSCALE-$UPDATE_TAILSCALE}"
            install_self || die "Could not install the updater to $SELF"
            [[ "${BASH_SOURCE[0]:-}" -ef "$SELF" ]] || exec bash "$SELF" install
            start_service_daemon
            apply
            ;;
        finish)     # called by install.sh after a completed setup
            start_service_daemon
            : >"$INSTALLED"
            date +%s >"$LAST_SUCCESS"
            date +%s >"$LAST_ATTEMPT"
            enable_service_if_pending
            ;;
        status) status ;;
        patch) patch_install ;;
        set-password) set_password ;;
        start) start ;;
        report) report ;;
        version | --version) echo "$UPDATER_VERSION" ;;
        *)
            echo "usage: node-update [now|status|version]" >&2
            return 2
            ;;
    esac
}

main "$@"; exit
