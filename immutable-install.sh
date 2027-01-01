#!/usr/bin/env bash
# =============================================================================
#  immutable-install.sh: install and configure ONLY TailSocks, from a computer
#  or from Termux, over ADB.
#
#    1. pairs/connects, then turns off the adb authorization timeout
#    2. installs TailSocks from your APK folder
#    3. pre-authorizes its VPN, imports a generated settings profile
#    4. sets it as the always-on VPN, starts it, and prints the sign-in link
#
#  usage: bash immutable-install.sh [APK_FOLDER] [--scan] [--target IP[:PORT]]
#     or: curl -fsSL https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/immutable-install.sh | bash
#         (options go after "bash -s --")
#
#  Self-contained: the first part is a copy of remote-install.sh (discovery,
#  pairing, screen driving); the TailSocks-only part follows it. A fix made in
#  remote-install.sh has to be copied here too.
# =============================================================================
[ -n "${BASH_VERSION:-}" ] || { echo "This script needs bash: pipe it into bash, not sh." >&2; exit 1; }

# ##### copied from remote-install.sh ########################################
set -uo pipefail

# ----- settings --------------------------------------------------------------
# What gets typed into Termux. Letters, digits and  / : . _ - = + , @  only.
INSTALL_URL="https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/install.sh"
# Where this script is published (used when it is run through "curl | bash").
SCRIPT_URL="https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/remote-install.sh"
# Seconds: Termux:Boot stays open; Termux gets to unpack itself; curl gets to finish.
BOOT_WAIT="${BOOT_WAIT:-10}"
SETTLE_WAIT="${SETTLE_WAIT:-25}"
CURL_WAIT="${CURL_WAIT:-10}"
MDNS_WAIT="${MDNS_WAIT:-8}"                  # how long to listen for phones
UI_WAIT="${UI_WAIT:-25}"                     # seconds to wait for a screen or control
UI_SETTLE="${UI_SETTLE:-1}"                  # pause after each tap
PEER_RELAY_PORT="${PEER_RELAY_PORT:-40000}"  # same as install.sh
SCAN_PORTS="5555,32768-60999"                # ports tried by the network scan
# -----------------------------------------------------------------------------

STATE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/termux-remote-install"
CONFIG="$STATE_DIR/config"
SAVED_SCRIPT="$STATE_DIR/remote-install.sh"
BLOCK_BEGIN="# >>> termux-remote-install (reg) >>>"
BLOCK_END="# <<< termux-remote-install (reg) <<<"

TERMUX_PKG="com.termux"
BOOT_PKG="com.termux.boot"
# applicationId of Shizuku-Next (rushiranpise/Shizuku-Next) and the receiver its
# "Start on boot" setting switches on. Other builds are found by name instead.
SHIZUKU_PKG="moe.shizuku.privileged.api"
SHIZUKU_BOOT_RECEIVER="moe.shizuku.manager.receiver.BootCompleteReceiver"
# Shizuku-Next (rushiranpise/Shizuku-Next) can also be the phone's Device Owner and share
# that with apps through the Dhizuku API; this is its admin receiver. The separate Dhizuku
# app (iamr0s/Dhizuku) has its own.
SHIZUKU_ADMIN_RECEIVER="moe.shizuku.manager.dhizuku.DhizukuAdminReceiver"
DHIZUKU_PKG="com.rosan.dhizuku"
DHIZUKU_ADMIN_RECEIVER=".server.DhizukuDAReceiver"

DISTROS=(termux debian arch ubuntu fedora alpine void)
ROUTES=(termux tailsocks)
# What each route installs (in this order) and what it cannot do without. The
# other apps are skipped when their APK is missing.
# ("all" exists only for removing: every app the script knows.)
declare -A ROUTE_ROLES=([termux]="termux boot droidify shizuku" [tailsocks]="droidify shizuku obtainium tailsocks"
    [all]="termux boot droidify shizuku obtainium tailsocks")
declare -A ROUTE_REQUIRED=([termux]="termux boot" [tailsocks]="tailsocks" [all]="")
declare -A ROUTE_TEXT=(
    [termux]="Termux: Termux, Termux:Boot, Droid-ify, Shizuku-Next, and Tailscale inside Termux"
    [tailsocks]="TailSocks: Droid-ify, Shizuku-Next, Obtainium, TailSocks (no Termux)"
    [all]="Everything: all six apps above"
)
declare -A ROLE_NAME=([termux]="Termux" [boot]="Termux:Boot" [droidify]="Droid-ify" [shizuku]="Shizuku-Next"
    [obtainium]="Obtainium" [tailsocks]="TailSocks" [dhizuku]="Dhizuku")
# The package of each app (Shizuku-Next and Termux are above), and a pattern to
# find another build of it when that one is not installed (Obtainium's F-Droid
# build, for one, has its own id).
declare -A ROLE_PKG=([termux]="$TERMUX_PKG" [boot]="$BOOT_PKG" [shizuku]="$SHIZUKU_PKG" [droidify]="com.looker.droidify"
    [obtainium]="dev.imranr.obtainium" [tailsocks]="io.github.bropines.tailscaled" [dhizuku]="$DHIZUKU_PKG")
declare -A ROLE_PKG_RE=([termux]="^com\.termux$" [boot]="^com\.termux\.boot$" [shizuku]="shizuku" [droidify]="droidify"
    [obtainium]="obtainium" [tailsocks]="tailscaled|tailsocks" [dhizuku]="dhizuku")
ROUTE=""

# State of the current run.
DISTRO=""
APK_DIR=""
UI_TMP=""
NOTES=()
TAILSOCKS_NOTE=""
SHIZUKU_PKG_NOW=""
UI_ON=yes                    # set per phone: can the apps' screens be driven?
declare -A APK_FILES=()      # role -> newline-separated list of APK paths
declare -A CONNECT_PORT=()   # ip -> wireless debugging port
declare -A PAIR_PORT=()      # ip -> pairing port (only while the pairing dialog is open)
declare -A LABEL=()          # ip:port -> "Pixel 7" / "needs pairing"
TARGETS=()                   # ip:port chosen by the user
READY=()                     # ip:port paired and reachable
RESULTS=()                   # summary lines
FORCE_SCAN=no
NO_TYPE=no
NO_UI=no
UNINSTALL=no
SHIZUKU_BOOT_MODE=ask        # ask | yes | no
PRIVILEGE_MODE=ask           # ask | shizuku | dhizuku | owner  (see privilege_choice)
PRIV_MODE=shizuku            # what this phone got: shizuku | dhizuku | owner
SHIZUKU_BOOT_NOW=no
SHIZUKU_BOOT_PORT=5555
MANUAL=()                    # steps left for the user, "ip:port  text"
REG_MODE=no
MANUAL_TARGETS=()

# ----- small helpers ---------------------------------------------------------
step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# Read answers from the terminal even when the script itself comes from a pipe.
TTY=/dev/tty
{ : </dev/tty; } 2>/dev/null || TTY=/dev/stdin

# ask VAR PROMPT [DEFAULT]
ask() {
    local reply
    printf '%s%s: ' "$2" "${3:+ [$3]}" >&2
    IFS= read -r reply <"$TTY" || die "No input available."
    printf -v "$1" '%s' "${reply:-${3:-}}"
}

# confirm PROMPT y|n  (the second argument is the default answer)
confirm() {
    local reply default="${2:-y}" hint="Y/n"
    [[ "$default" == n ]] && hint="y/N"
    printf '%s [%s] ' "$1" "$hint" >&2
    IFS= read -r reply <"$TTY" || die "No input available."
    reply="${reply:-$default}"
    [[ "$reply" =~ ^[Yy] ]]
}

# Run a command with a time limit when `timeout` exists.
limit() {
    local seconds=$1
    shift
    if have timeout; then timeout "$seconds" "$@"; else "$@"; fi
}

# adb for one phone. stdin is closed, or adb would swallow our input.
phone() {
    local serial=$1
    shift
    adb -s "$serial" "$@" </dev/null
}

# Output of a command on the phone, without carriage returns.
phone_sh() {
    local serial=$1
    shift
    phone "$serial" shell "$@" 2>&1 | tr -d '\r'
}

as_root() {
    if [[ "$(id -u)" == 0 ]]; then
        "$@"
    elif have sudo; then
        sudo "$@"
    elif have doas; then
        doas "$@"
    else
        die "Need root to install packages, and neither sudo nor doas is installed."
    fi
}

# ----- 1. your system and the packages ---------------------------------------
detect_distro() {
    local id
    if [[ "${PREFIX:-}" == */com.termux/* ]]; then
        echo termux
        return
    fi
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        for id in $(. /etc/os-release && echo "${ID:-} ${ID_LIKE:-}"); do
            case "$id" in
                debian | ubuntu | arch | fedora | alpine | void)
                    echo "$id"
                    return
                    ;;
                rhel | centos) echo fedora; return ;;
            esac
        done
    fi
}

choose_distro() {
    step "Which system are you running this on?"
    local i choice default="${DISTRO:-$(detect_distro)}"
    for i in "${!DISTROS[@]}"; do
        info "$((i + 1))) ${DISTROS[i]}"
    done
    while true; do
        ask choice "Number or name" "$default"
        choice="${choice,,}"
        if [[ "$choice" =~ ^[1-7]$ ]]; then
            choice="${DISTROS[choice - 1]}"
        fi
        for i in "${DISTROS[@]}"; do
            [[ "$i" == "$choice" ]] && { DISTRO="$choice"; return; }
        done
        warn "Pick one of: ${DISTROS[*]}"
    done
}

install_packages() {
    local update=() install=() core=() extra=()
    case "$DISTRO" in
        termux) install=(pkg install -y); core=(android-tools curl); extra=(nmap) ;;
        debian | ubuntu)
            update=(apt-get update); install=(apt-get install -y)
            core=(adb curl); extra=(nmap avahi-utils) ;;
        arch) install=(pacman -S --needed --noconfirm); core=(android-tools curl); extra=(nmap avahi) ;;
        fedora) install=(dnf install -y); core=(android-tools curl); extra=(nmap avahi-tools) ;;
        alpine)
            update=(apk update); install=(apk add)
            core=(android-tools curl bash); extra=(nmap avahi-tools) ;;
        void) install=(xbps-install -Sy); core=(android-tools curl); extra=(nmap avahi-utils) ;;
    esac

    local run=as_root
    [[ "$DISTRO" == termux ]] && run=""
    if ((${#update[@]})); then
        $run "${update[@]}" || warn "Could not refresh the package lists; trying anyway."
    fi
    $run "${install[@]}" "${core[@]}" || die "Could not install ${core[*]}.$(hint_install_failed)"
    # Only needed for finding phones; the script works without them.
    $run "${install[@]}" "${extra[@]}" || warn "Could not install ${extra[*]}; phone discovery may be limited."
}

hint_install_failed() {
    case "$DISTRO" in
        alpine) echo " Enable the community repository in /etc/apk/repositories." ;;
        arch) echo " Try a full system upgrade first: sudo pacman -Syu" ;;
    esac
}

install_deps() {
    step "Installing ADB and other required packages"
    if have adb && have curl && have nmap; then
        info "adb, curl and nmap are already installed."
        return
    fi
    install_packages
    have adb || die "adb is still missing after the installation."
}

# ----- 2. the APK folder -----------------------------------------------------
# Termux can only read shared storage after termux-setup-storage.
enable_termux_storage() {
    [[ -d "$HOME/storage" ]] && return
    info "Tap Allow on the Android prompt."
    termux-setup-storage </dev/null || warn "termux-setup-storage reported an error."
    local i
    for ((i = 0; i < 60; i++)); do
        [[ -d "$HOME/storage/shared" ]] && return
        sleep 1
    done
    warn "Storage access was not granted; only folders inside Termux will work."
}

# On Termux, turn /sdcard/..., /storage/emulated/0/... or Download/... into the
# folder under ~/storage/shared. Elsewhere, only expand ~.
resolve_path() {
    local path="$1" rel
    path="${path/#\~/$HOME}"
    if [[ "$DISTRO" == termux ]]; then
        case "$path" in
            /sdcard | /sdcard/*) rel="${path#/sdcard}" ;;
            /storage/emulated/0 | /storage/emulated/0/*) rel="${path#/storage/emulated/0}" ;;
            /storage/self/primary | /storage/self/primary/*) rel="${path#/storage/self/primary}" ;;
            /*) rel="" ;;
            *) [[ -d "$path" ]] || rel="/$path" ;;   # "Download/apks" means shared storage
        esac
        if [[ -n "${rel:-}" || "$path" == /sdcard || "$path" == /storage/emulated/0 ]]; then
            path="$HOME/storage/shared$rel"
        fi
    fi
    echo "$path"
}

# classify FILE -> termux | boot | droidify | dhizuku | shizuku | obtainium | tailsocks | (nothing)
# Other files (F-Droid.apk, say) are ignored.
classify() {
    local name
    name="$(basename "$1")"
    name="${name,,}"
    case "$name" in
        *tailsocks* | *tailscaled*) echo tailsocks ;;
        *obtainium*) echo obtainium ;;
        *droid*ify*) echo droidify ;;
        *dhizuku*) echo dhizuku ;;
        *shizuku*) echo shizuku ;;
        *termux*boot*) echo boot ;;
        *termux*)
            case "$name" in
                *api* | *widget* | *styling* | *float* | *tasker* | *x11* | *gui* | *keyboard* | *monitor*) ;;
                *) echo termux ;;
            esac
            ;;
    esac
}

scan_apks() {
    local dir="$1" file role
    APK_FILES=()
    while IFS= read -r file; do
        role="$(classify "$file")"
        [[ -n "$role" ]] || continue
        APK_FILES[$role]+="$file"$'\n'
    done < <(find -H "$dir" -mindepth 1 -name '.*' -prune -o -type f -iname '*.apk' -print 2>/dev/null | sort)
}

# Newest APK of a role for a phone with the given ABI list (comma separated).
pick_apk() {
    local role="$1" abis="$2" abi name i
    local -a files
    mapfile -t files < <(printf '%s' "${APK_FILES[$role]:-}" | sed '/^$/d' | awk -F/ '{
            name = tolower($NF); gsub(/arm64[-_]?v8a|armeabi[-_]?v7a|x86_64|x86/, "", name)
            v = ""
            if (match(name, /[0-9]+([.][0-9]+)+/) || match(name, /[0-9]+/)) v = substr(name, RSTART, RLENGTH)
            print v "\t" name "\t" $0 }' | sort -t "$(printf '\t')" -k1,1V -k2,2V | cut -f3-)
    ((${#files[@]})) || return 1
    for abi in ${abis//,/ }; do
        for ((i = ${#files[@]} - 1; i >= 0; i--)); do
            name="${files[i]##*/}"
            name="${name,,}"
            # "x86" must not match "x86_64"
            if [[ "$name" =~ (^|[^a-z0-9])"$abi"([^a-z0-9_]|$) ]]; then
                echo "${files[i]}"
                return 0
            fi
        done
    done
    for ((i = ${#files[@]} - 1; i >= 0; i--)); do
        [[ "${files[i],,}" == *universal* ]] && { echo "${files[i]}"; return 0; }
    done
    echo "${files[${#files[@]} - 1]}"
}

show_apks() {
    local role count name
    MISSING_ROLES=()
    for role in ${ROUTE_ROLES[$ROUTE]}; do
        count="$(printf '%s' "${APK_FILES[$role]:-}" | sed '/^$/d' | wc -l | tr -d ' ')"
        name="$(printf '%-13s' "${ROLE_NAME[$role]}")"
        if ((count == 0)); then
            if [[ " ${ROUTE_REQUIRED[$ROUTE]} " == *" $role "* ]]; then
                info "$name not found"
                MISSING_ROLES+=("$role")
            else
                info "$name not found, will be skipped"
            fi
        elif ((count == 1)); then
            info "$name $(basename "${APK_FILES[$role]%$'\n'}")"
        else
            info "$name $count files (the one matching each phone's CPU is used)"
        fi
    done
}

check_sources() {
    [[ "$ROUTE" == termux ]] || return 0
    local t b
    t="$(basename "$(printf '%s' "${APK_FILES[termux]:-}" | sed '/^$/d' | sort -V | tail -n1)")"
    b="$(basename "$(printf '%s' "${APK_FILES[boot]:-}" | sed '/^$/d' | sort -V | tail -n1)")"
    [[ -n "$t" && -n "$b" ]] || return 0
    local t_fdroid=no b_fdroid=no
    [[ "${t,,}" == com.termux* ]] && t_fdroid=yes
    [[ "${b,,}" == com.termux* ]] && b_fdroid=yes
    if [[ "$t_fdroid" != "$b_fdroid" ]]; then
        warn "Termux and Termux:Boot look like they come from different sources (F-Droid vs GitHub)."
        warn "They must match, or Android will refuse to run them together."
    fi
}

choose_route() {
    local i choice default="${ROUTE:-termux}" choices=("${ROUTES[@]}")
    if [[ "$UNINSTALL" == yes ]]; then
        choices+=(all)
        step "Which apps should be removed?"
    else
        step "What should be set up on the phones?"
    fi
    for i in "${!choices[@]}"; do
        info "$((i + 1))) ${ROUTE_TEXT[${choices[i]}]}"
    done
    while true; do
        ask choice "Number or name" "$default"
        choice="${choice,,}"
        if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#choices[@]})); then
            choice="${choices[choice - 1]}"
        fi
        for i in "${choices[@]}"; do
            [[ "$i" == "$choice" ]] && { ROUTE="$choice"; return; }
        done
        warn "Pick one of: ${choices[*]}"
    done
}

choose_apk_dir() {
    step "Where are your APK files?"
    local role names=""
    for role in ${ROUTE_ROLES[$ROUTE]}; do names+="${names:+, }${ROLE_NAME[$role]}"; done
    info "A folder with the APKs of the ${ROUTE} route: $names."
    if [[ "$DISTRO" == termux ]]; then
        info "Termux needs storage access first."
        enable_termux_storage
        info "You can type /sdcard/Download/apks or Download/apks; it is mapped to ~/storage/shared."
    fi
    local input dir
    while true; do
        ask input "Folder" "$APK_DIR"
        dir="$(resolve_path "$input")"
        if [[ ! -d "$dir" ]]; then
            warn "No such folder: $dir"
            continue
        fi
        scan_apks "$dir"
        info "Using $(cd "$dir" && pwd -P)"
        show_apks
        if ((${#MISSING_ROLES[@]})); then
            warn "Missing: ${MISSING_ROLES[*]}"
            confirm "Use this folder anyway?" n || continue
        fi
        check_sources
        APK_DIR="$dir"
        return
    done
}

# ----- saved settings and the "reg" command ----------------------------------
save_config() {
    mkdir -p "$STATE_DIR"
    {
        printf 'DISTRO=%q\n' "$DISTRO"
        printf 'APK_DIR=%q\n' "$APK_DIR"
        printf 'ROUTE=%q\n' "$ROUTE"
    } >"$CONFIG"
}

load_config() {
    # shellcheck disable=SC1090
    [[ -f "$CONFIG" ]] && . "$CONFIG"
    [[ -n "$DISTRO" && -n "$APK_DIR" ]]
}

# Keep a copy of this script for "reg", also when it was started by "curl | bash".
save_script() {
    local self="${BASH_SOURCE[0]:-}" tmp="$SAVED_SCRIPT.part"
    mkdir -p "$STATE_DIR"
    if [[ -f "$self" ]]; then
        [[ "$self" -ef "$SAVED_SCRIPT" ]] || cp "$self" "$SAVED_SCRIPT" || die "Could not save the script."
    else
        if curl -fsSL --connect-timeout 20 --max-time 120 "$SCRIPT_URL" -o "$tmp" &&
            bash -n "$tmp" &&
            grep -q 'remote-install.sh: set up Termux' "$tmp"; then
            mv "$tmp" "$SAVED_SCRIPT"
        else
            rm -f "$tmp"
            die "Could not download remote-install.sh from $SCRIPT_URL"
        fi
    fi
}

# Replace the marked block in a shell startup file (or add it).
write_block() {
    local file="$1" body="$2" tmp
    mkdir -p "$(dirname "$file")"
    [[ -f "$file" ]] || : >"$file"
    tmp="$(mktemp)"
    awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
        $0 == b { skip = 1; next }
        $0 == e { skip = 0; next }
        !skip
    ' "$file" >"$tmp"
    { cat "$tmp"; printf '%s\n%s\n%s\n' "$BLOCK_BEGIN" "$body" "$BLOCK_END"; } >"$file"
    rm -f "$tmp"
}

remove_block() {
    local file="$1" tmp
    [[ -f "$file" ]] && grep -qxF "$BLOCK_BEGIN" "$file" || return 0
    tmp="$(mktemp)"
    awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
        $0 == b { skip = 1; next }
        $0 == e { skip = 0; next }
        !skip
    ' "$file" >"$tmp"
    cat "$tmp" >"$file"
    rm -f "$tmp"
}

# The startup files that get the reg command: bash always; the others when the
# shell is installed or its file already exists.
reg_files() {
    echo "$HOME/.bashrc"
    echo "$HOME/.profile"
    if have zsh || [[ -f "$HOME/.zshrc" ]]; then echo "$HOME/.zshrc"; fi
    if have ksh || have oksh || [[ -f "$HOME/.kshrc" ]]; then echo "$HOME/.kshrc"; fi
    if have mksh || [[ -f "$HOME/.mkshrc" ]]; then echo "$HOME/.mkshrc"; fi
    if have fish || [[ -d "$HOME/.config/fish" ]]; then echo "${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish"; fi
}

install_reg() {
    step "Adding the reg command to your shells"
    local file body existing
    existing="$(type -P reg || true)"
    [[ -n "$existing" ]] && warn "A program named reg exists ($existing); the shell function will take precedence."
    while IFS= read -r file; do
        if [[ "$file" == */fish/config.fish ]]; then
            body="function reg --description 'Run remote-install.sh again'; bash $(printf '%q' "$SAVED_SCRIPT") --reg \$argv; end"
        else
            body="reg() { bash $(printf '%q' "$SAVED_SCRIPT") --reg \"\$@\"; }"
        fi
        write_block "$file" "$body"
        info "$file"
    done < <(reg_files)
    info "Open a new terminal, then run: reg"
}

uninstall_reg() {
    local file
    while IFS= read -r file; do
        remove_block "$file"
        info "cleaned $file"
    done < <(reg_files; echo "$HOME/.zshrc"; echo "$HOME/.kshrc"; echo "$HOME/.mkshrc")
    rm -f "$SAVED_SCRIPT"
    info "Removed. Your saved settings are in $STATE_DIR"
}

# ----- 3. finding phones -----------------------------------------------------
add_service() {   # add_service connect|pairing IP PORT
    case "$1" in
        connect) CONNECT_PORT[$2]="$3" ;;
        pairing) PAIR_PORT[$2]="$3" ;;
    esac
}

# adb lists "name  _adb-tls-connect._tcp  ip:port" for phones that announce themselves.
discover_adb_mdns() {
    local type addr
    while read -r type addr; do
        [[ "$addr" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):([0-9]+)$ ]] || continue
        case "$type" in
            _adb-tls-connect._tcp*) add_service connect "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" ;;
            _adb-tls-pairing._tcp*) add_service pairing "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" ;;
        esac
    done < <(adb mdns services 2>/dev/null </dev/null | awk 'NF >= 2 { print $(NF - 1), $NF }')
}

discover_avahi() {
    have avahi-browse || return 0
    local kind mark proto ip port
    for kind in connect pairing; do
        while IFS=';' read -r mark _ proto _ _ _ _ ip port _; do
            [[ "$mark" == "=" && "$proto" == IPv4 && "$port" =~ ^[0-9]+$ ]] && add_service "$kind" "$ip" "$port"
        done < <(limit 6 avahi-browse -rpt "_adb-tls-$kind._tcp" 2>/dev/null </dev/null)
    done
}

# Listen for a few seconds: phones answer one after the other.
discover_mdns() {
    local i
    adb start-server >/dev/null 2>&1 </dev/null
    for ((i = 0; i < MDNS_WAIT; i += 2)); do
        discover_adb_mdns
        ((${#CONNECT_PORT[@]})) && ((i >= 2)) && break
        sleep 2
    done
    discover_avahi
}

# This host's network, as a /24 to scan.
local_network() {
    local addr=""
    if have ip; then
        addr="$(ip -o -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)"
        [[ -n "$addr" ]] || addr="$(ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
    fi
    if [[ -z "$addr" ]] && have ifconfig; then
        addr="$(ifconfig 2>/dev/null | awk '/inet / { sub("addr:", "", $2); print $2 }' |
            grep -E '^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' | head -n1)"
    fi
    [[ -n "$addr" ]] && echo "${addr%.*}.0/24"
}

# True if this ip:port answers as an adb wireless debugging port.
is_adb_port() {
    local out
    out="$(limit 12 adb connect "$1" 2>&1 </dev/null)"
    [[ "$out" =~ (connected\ to|already\ connected|authenticate|unauthorized) ]]
}

# Old-style "ADB over network" (Android 9 TVs and the like) listens on 5555 and
# does not announce itself, so look for that port on this host's network.
discover_legacy() {
    have nmap || return 0
    local net ip
    net="$(local_network)" || return 0
    [[ -n "$net" ]] || return 0
    info "Checking $net for old-style ADB on port 5555"
    while read -r ip; do
        [[ -n "${CONNECT_PORT[$ip]:-}" ]] && continue
        is_adb_port "$ip:5555" && add_service connect "$ip" 5555
    done < <(nmap -n -Pn --open -p 5555 "$net" -oG - 2>/dev/null | awk '/Ports:/ { print $2 }')
}

scan_network() {
    have nmap || { warn "nmap is not installed; cannot scan."; return 1; }
    local net hosts ip port
    net="$(local_network)"
    ask net "Network to scan" "$net"
    [[ -n "$net" ]] || return 1
    info "Looking for devices on $net ..."
    hosts="$(nmap -sn -n "$net" -oG - 2>/dev/null | awk '/Status: Up/ { print $2 }')"
    [[ -n "$hosts" ]] || { warn "No devices answered."; return 1; }
    info "Checking ports $SCAN_PORTS on $(wc -w <<<"$hosts") device(s); this can take a few minutes."
    # shellcheck disable=SC2086
    while read -r ip port; do
        if is_adb_port "$ip:$port"; then
            add_service connect "$ip" "$port"
            info "ADB found at $ip:$port"
        fi
    done < <(nmap -n -Pn --open -p "$SCAN_PORTS" --min-rate 2000 -T4 -oG - $hosts 2>/dev/null |
        awk '/Ports:/ {
            ip = $2; sub(/.*Ports: /, ""); sub(/\t.*/, "")
            n = split($0, a, ", ")
            for (i = 1; i <= n; i++) { split(a[i], p, "/"); if (p[2] == "open") print ip, p[1] }
        }')
}

# How far a phone is along: ready | approve | pair | down
#   ready    adb can use it
#   approve  connected, but the device has not accepted this computer yet
#            (old-style ADB shows an "Allow USB debugging?" dialog)
#   pair     Android 11+ Wireless debugging that must be paired first
#   down     nothing answers
link_state() {
    local target="$1" out
    out="$(limit 15 adb connect "$target" 2>&1 </dev/null)"
    if [[ "$out" =~ (connected\ to|already\ connected) ]]; then
        [[ "$(phone "$target" get-state 2>/dev/null)" == device ]] && echo ready || echo approve
    elif [[ "$out" =~ (authenticate|unauthorized) ]]; then
        echo pair
    else
        echo down
    fi
}

# Fill LABEL[ip:port] with what the user needs to know about that phone.
probe() {
    local target="$1" model
    case "$(link_state "$target")" in
        ready)
            model="$(phone_sh "$target" getprop ro.product.model)"
            LABEL[$target]="${model:-device} (ready)"
            ;;
        approve) LABEL[$target]="old-style ADB: approve on its screen" ;;
        pair) LABEL[$target]="needs pairing" ;;
        *) LABEL[$target]="not answering" ;;
    esac
}

list_candidates() {
    local ip
    CANDIDATES=()
    for ip in $(printf '%s\n' "${!CONNECT_PORT[@]}" | sort -V); do
        CANDIDATES+=("$ip:${CONNECT_PORT[$ip]}")
    done
    local c
    for c in "${CANDIDATES[@]+"${CANDIDATES[@]}"}"; do
        [[ -n "${LABEL[$c]:-}" ]] || probe "$c"
    done
}

# Let the user choose phones. Sets TARGETS.
choose_targets() {
    step "Looking for phones with Wireless debugging on"
    info "On each phone: Settings > Developer options > Wireless debugging > on."
    local scanned=no
    if ((${#MANUAL_TARGETS[@]})); then
        local t
        for t in "${MANUAL_TARGETS[@]}"; do add_service connect "${t%:*}" "${t##*:}"; done
    else
        discover_mdns
        discover_legacy
        if [[ "$FORCE_SCAN" == yes ]] || { ((${#CONNECT_PORT[@]} == 0)) && confirm "Nothing announced itself. Scan the network for open ADB ports? (slow)" y; }; then
            scan_network || true
            scanned=yes
        fi
    fi

    local answer tokens token n c
    while true; do
        list_candidates
        if ((${#CANDIDATES[@]} == 0)); then
            warn "No phone found."
        else
            echo
            for n in "${!CANDIDATES[@]}"; do
                c="${CANDIDATES[n]}"
                info "$(printf '%2d) %-22s %s' "$((n + 1))" "$c" "${LABEL[$c]}")"
            done
        fi
        echo
        info "Numbers separated by spaces, a = all, m = type ip[:port], r = look again, s = scan, q = quit"
        ask answer "$([[ "$UNINSTALL" == yes ]] && echo "Remove from" || echo "Install on")"
        TARGETS=()
        tokens=()
        read -r -a tokens <<<"${answer,,}"
        for token in "${tokens[@]+"${tokens[@]}"}"; do
            case "$token" in
                a) TARGETS=("${CANDIDATES[@]+"${CANDIDATES[@]}"}") ;;
                q) exit 0 ;;
                r) CONNECT_PORT=(); PAIR_PORT=(); LABEL=(); discover_mdns; TARGETS=(); continue 2 ;;
                s) scan_network || true; TARGETS=(); continue 2 ;;
                m)
                    ask c "ip:port from the Wireless debugging screen (port 5555 if left out)"
                    if [[ "$c" =~ ^([0-9.]+)(:([0-9]+))?$ ]]; then
                        add_service connect "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]:-5555}"
                    else
                        warn "Expected something like 192.168.1.20:37123"
                    fi
                    TARGETS=(); continue 2
                    ;;
                *[!0-9]*) warn "Not understood: $token" ;;
                *)
                    if ((token >= 1 && token <= ${#CANDIDATES[@]})); then
                        TARGETS+=("${CANDIDATES[token - 1]}")
                    else
                        warn "No phone number $token"
                    fi
                    ;;
            esac
        done
        ((${#TARGETS[@]})) && break
    done
    [[ "$scanned" == yes ]] || true
}

# ----- 4. pairing ------------------------------------------------------------
# Old-style ADB: the device shows "Allow USB debugging?" for this computer.
# "Always allow from this computer" is what makes the approval permanent.
# You decide when to go on: no timer.
approve_legacy() {
    local target="$1" answer
    step "Approve this computer on $target"
    info "Look at that device's screen: a dialog asks to allow USB debugging."
    info "Tick 'Always allow from this computer', then tap Allow."
    info "Without the tick it asks again every time."
    while true; do
        ask answer "Done? y = continue, n = skip the permanent approval and carry on, a = abort"
        case "${answer,,}" in
            y | yes)
                if [[ "$(link_state "$target")" == ready ]]; then
                    info "Approved."
                    return 0
                fi
                warn "The device has not accepted this computer yet. Tap Allow on its screen, then answer again."
                ;;
            n | no)
                # No permanent approval wanted: go on if a plain Allow already worked.
                if [[ "$(link_state "$target")" == ready ]]; then
                    info "Carrying on without the 'always' approval; it may ask again next time."
                    return 0
                fi
                warn "The device has not accepted this computer at all, so it is skipped."
                return 1
                ;;
            a | abort)
                warn "Aborted."
                exit 1
                ;;
            *) warn "Answer y, n or a." ;;
        esac
    done
}

# Android 11+: pair with the code from the "Pair device with pairing code" dialog.
pair_with_code() {
    local target="$1" ip="${1%:*}" pport code out
    step "Pair with $target"
    info "On that phone: Wireless debugging > Pair device with pairing code."
    info "Leave that dialog open. It shows a six digit code and its own IP address and port."
    for _ in 1 2 3; do
        # The pairing port is announced only while the dialog is open.
        if [[ -z "${PAIR_PORT[$ip]:-}" ]]; then
            discover_adb_mdns
            discover_avahi
        fi
        ask pport "Pairing port (the one in the dialog)" "${PAIR_PORT[$ip]:-}"
        [[ "$pport" =~ ^[0-9]+$ ]] || { warn "Enter the port number."; continue; }
        ask code "Pairing code"
        [[ "$code" =~ ^[0-9]{6}$ ]] || { warn "The code has six digits."; continue; }
        out="$(limit 40 adb pair "$ip:$pport" "$code" 2>&1 </dev/null)"
        if [[ "$out" == *"Successfully paired"* ]]; then
            info "Paired."
            [[ "$(link_state "$target")" == ready ]] && return 0
            warn "Paired, but $target does not answer. Is Wireless debugging still on?"
            return 1
        fi
        warn "Pairing failed: ${out##*$'\n'}"
        PAIR_PORT[$ip]=""
    done
    return 1
}

# Bring one phone to "ready": nothing to do, approve on screen, or pair.
pair_one() {
    local target="$1"
    case "$(link_state "$target")" in
        ready) info "$target is already set up for this computer." ;;
        approve) approve_legacy "$target" ;;
        pair) pair_with_code "$target" ;;
        *)
            warn "$target does not answer. Is Wireless debugging (or ADB over network) still on?"
            return 1
            ;;
    esac
}

pair_all() {
    local t
    READY=()
    for t in "${TARGETS[@]}"; do
        if pair_one "$t"; then
            READY+=("$t")
        else
            RESULTS+=("$t  not paired")
        fi
    done
}

# ----- 5. installing on a phone ----------------------------------------------
# Type text into the focused app. Only a safe set of characters is allowed, and
# the text is quoted for the phone's shell.
type_text() {
    local serial="$1" text="$2" chunk
    [[ "$text" =~ ^[A-Za-z0-9/:._=+,@\ -]+$ ]] || die "Refusing to type unusual characters: $text"
    while [[ -n "$text" ]]; do
        chunk="${text:0:20}"
        text="${text:20}"
        phone "$serial" shell "input text '${chunk// /%s}'" || return 1
        sleep 0.3
    done
}

press() { phone "$1" shell input keyevent "$2" >/dev/null 2>&1; }

# The launcher activity of a package, asked from the phone itself, so it works
# whatever the app is called inside and whatever launcher the maker ships.
# Android TV apps are listed under LEANBACK_LAUNCHER instead.
launcher_component() {
    local serial="$1" pkg="$2" category line
    for category in LAUNCHER LEANBACK_LAUNCHER; do
        line="$(phone_sh "$serial" cmd package resolve-activity --brief \
            -a android.intent.action.MAIN -c "android.intent.category.$category" -p "$pkg" | tail -n1)"
        if [[ "$line" =~ ^[A-Za-z0-9_.]+/[A-Za-z0-9_.$]+$ ]]; then
            echo "$line"
            return 0
        fi
    done
    return 1
}

# Open an app without touching the screen: start its launcher activity by name;
# if the phone cannot tell us, let monkey pick one.
launch_app() {
    local serial="$1" pkg="$2" component category out
    if component="$(launcher_component "$serial" "$pkg")"; then
        out="$(phone "$serial" shell am start -n "$component" 2>&1)"
        [[ "$out" == *Error* || "$out" == *Exception* ]] || return 0
    fi
    for category in LAUNCHER LEANBACK_LAUNCHER; do
        out="$(phone "$serial" shell monkey -p "$pkg" -c "android.intent.category.$category" 1 2>&1)"
        [[ "$out" == *"No activities found"* ]] || return 0
    done
    return 1
}

wait_for_focus() {
    local serial="$1" pkg="$2" i
    for ((i = 0; i < 30; i++)); do
        phone_sh "$serial" dumpsys window | grep -E 'mCurrentFocus|mFocusedApp' | grep -q "$pkg" && return 0
        sleep 1
    done
    return 1
}

wake_phone() {
    press "$1" KEYCODE_WAKEUP
    phone "$1" shell wm dismiss-keyguard >/dev/null 2>&1
}

install_apks() {
    local serial="$1" abis role apk out failed=()
    abis="$(phone_sh "$serial" getprop ro.product.cpu.abilist)"
    for role in ${ROUTE_ROLES[$ROUTE]}; do
        if ! apk="$(pick_apk "$role" "$abis")"; then
            info "${ROLE_NAME[$role]}: no APK in the folder, skipped"
            failed+=("$role")
            continue
        fi
        info "Installing ${ROLE_NAME[$role]} ($(basename "$apk"))"
        if ! out="$(phone "$serial" install -r "$apk" 2>&1)" || [[ "$out" != *Success* ]]; then
            warn "${ROLE_NAME[$role]}: ${out##*$'\n'}"
            [[ "$out" == *UPDATE_INCOMPATIBLE* ]] &&
                warn "A copy from another source is installed. Uninstall it on the phone first."
            failed+=("$role")
        fi
    done
    INSTALL_FAILED=("${failed[@]+"${failed[@]}"}")
}

has_role_failed() {
    local r
    for r in "${INSTALL_FAILED[@]+"${INSTALL_FAILED[@]}"}"; do
        [[ "$r" == "$1" ]] && return 0
    done
    return 1
}

# Android 11+ forgets computers that have not connected for a while (7 days by
# default). Turning that off keeps the pairing for good.
keep_authorization() {
    local serial="$1" sdk
    sdk="$(phone_sh "$serial" getprop ro.build.version.sdk)"
    [[ "$sdk" =~ ^[0-9]+$ ]] && ((sdk >= 30)) || return 0
    phone "$serial" shell settings put global adb_allowed_connection_time 0 >/dev/null 2>&1
    if [[ "$(phone_sh "$serial" settings get global adb_allowed_connection_time)" == 0 ]]; then
        info "Pairing kept: the authorization timeout is off."
    else
        warn "Could not turn off the authorization timeout. By hand: Developer options >"
        warn "Disable adb authorization timeout."
    fi
}

# Termux:Boot has to be opened once or Android never lets it run at boot. It is
# closed with Back, not force-stopped: a force-stopped app does not get the boot
# broadcast either.
open_boot_once() {
    local serial="$1"
    info "Opening Termux:Boot for $BOOT_WAIT seconds"
    wake_phone "$serial"
    launch_app "$serial" "$BOOT_PKG" || warn "Could not open Termux:Boot."
    sleep "$BOOT_WAIT"
    press "$serial" KEYCODE_BACK
    sleep 1
}

# Generated from the apps' own translation files (Shizuku-Next, Droid-ify, Obtainium,
# TailSocks): per language, what each English label reads there. "|" separates readings.
# shellcheck disable=SC1111  # typographic quotes belong to the translations
declare -A UI_TR=(
    # af
    ["af:Settings"]="Instellings"
    ["af:Start on boot"]="Begin met opstart"
    ["af:Watchdog"]="Waghond"
    ["af:TCP mode"]="TCP-modus"
    ["af:Allow all the time"]="Laat heeltyd toe"
    # ar
    ["ar:Settings"]="الإعدادات|الاعدادات"
    ["ar:Startup"]="البداية"
    ["ar:Wireless debugging"]="تصحيح الأخطاء عن طريق الشبكه اللاسلكية"
    ["ar:Start on boot"]="البدء عند التمهيد|التشغيل تلقائيًا عند بدء تشغيل الجهاز"
    ["ar:Watchdog"]="مراقب|مراقب النظام"
    ["ar:TCP mode"]="وضع TCP"
    ["ar:Skip"]="تخطي"
    ["ar:Auto-update apps"]="حدِّث التطبيقات تلقائيًّا"
    ["ar:Sync repositories automatically"]="زامن المستودعات تلقائيًا"
    ["ar:Always"]="دائمًا"
    ["ar:Installer"]="المثبِّت"
    ["ar:Shizuku/Sui installer"]="مثبِّت شيزوكو"
    ["ar:Installation method"]="طريقة التثبيت"
    ["ar:Privileged installer backend"]="واجهة المثبّت ذي الصلاحيات"
    ["ar:Dhizuku only"]="Dhizuku فقط"
    ["ar:Save"]="احفظ"
    ["ar:Cancel"]="ألغِ"
    ["ar:OK"]="حسنًا"
    ["ar:Allow"]="السماح"
    ["ar:Allow all the time"]="السماح في كل وقت"
    ["ar:Yes"]="نعم"
    ["ar:Continue"]="استمر|متابعة"
    # az
    ["az:Settings"]="Parametrlər"
    ["az:Start on boot"]="Bootda başla"
    ["az:Watchdog"]="Nəzarətçi"
    ["az:TCP mode"]="TCP rejimi"
    ["az:Auto-update apps"]="Applikasiyaları avtomatik güncəllə"
    ["az:Sync repositories automatically"]="Repozitoriyaları avtomatik sinxronlaşdırın"
    ["az:Always"]="Hər zaman"
    ["az:Installer"]="Quraşdırıcı"
    ["az:Shizuku/Sui installer"]="Shizuku Quraşdırıcısı"
    ["az:Save"]="Yadda saxla"
    ["az:Cancel"]="Ləğv et"
    ["az:OK"]="Tamam"
    ["az:Allow all the time"]="Hər zaman icazə ver"
    # be
    ["be:Settings"]="Налады"
    ["be:Auto-update apps"]="Аўтаабнаўленне праграм"
    ["be:Sync repositories automatically"]="Аўтасінхранізацыя рэпазіторыяў"
    ["be:Always"]="Заўсёды"
    ["be:Installer"]="Устаноўшчык"
    ["be:Shizuku/Sui installer"]="Усталёўшчык праз Shizuku/Sui"
    ["be:Save"]="Захаваць"
    ["be:Cancel"]="Скасаваць"
    ["be:OK"]="Добра"
    # bg
    ["bg:Settings"]="Настройки"
    ["bg:Auto-update apps"]="Автоматично актуализиране на приложения"
    ["bg:Sync repositories automatically"]="Автоматично синхронизиране на хранилища"
    ["bg:Always"]="Винаги"
    ["bg:Installer"]="Инсталатор"
    ["bg:Shizuku/Sui installer"]="Shizuku/Sui инсталатор"
    ["bg:Save"]="Запази"
    ["bg:Cancel"]="Отказ"
    ["bg:OK"]="Добре"
    # bn
    ["bn:Settings"]="সেটিংস"
    ["bn:Auto-update apps"]="স্বয়ংক্রিয়ভাবে অ্যাপ্লিকেশন হালনাগাদ"
    ["bn:Sync repositories automatically"]="সংগ্রহস্থলগুলি স্বয়ংক্রিয়ভাবে সিঙ্ক করুন"
    ["bn:Always"]="সর্বদা"
    ["bn:Installer"]="ইনস্টলার"
    ["bn:Shizuku/Sui installer"]="Shizuku ইনস্টলার"
    ["bn:Installation method"]="ইনস্টলেশন পদ্ধতি"
    ["bn:Privileged installer backend"]="প্রিভিলেজড ইনস্টলার ব্যাকএন্ড"
    ["bn:Dhizuku only"]="শুধুমাত্র Dhizuku"
    ["bn:Save"]="সংরক্ষণ"
    ["bn:Cancel"]="বাতিল"
    ["bn:OK"]="ঠিক আছে"
    ["bn:Yes"]="হ্যাঁ"
    ["bn:Continue"]="চালিয়ে যান"
    # bs
    ["bs:Settings"]="Postavke"
    ["bs:Installation method"]="Metod instalacije"
    ["bs:Privileged installer backend"]="Privilegovan način za upravljanje instalacijom"
    ["bs:Dhizuku only"]="Samo Dhizuku"
    ["bs:Cancel"]="Otkaži"
    ["bs:Yes"]="Da"
    ["bs:Continue"]="Nastavite"
    # ca
    ["ca:Settings"]="Paràmetres"
    ["ca:Auto-update apps"]="Actualització automàtica d'aplicacions"
    ["ca:Sync repositories automatically"]="Sincronitza repositoris automàticament"
    ["ca:Always"]="Sempre"
    ["ca:Installer"]="Instal·lador"
    ["ca:Shizuku/Sui installer"]="Shizuku Instal·lador"
    ["ca:Save"]="Salva"
    ["ca:Cancel"]="Anul·la|Cancel·la"
    ["ca:OK"]="D'acord"
    ["ca:Yes"]="Sí"
    ["ca:Continue"]="Continua"
    # cs
    ["cs:Settings"]="Nastavení"
    ["cs:Startup"]="Po spuštění"
    ["cs:Wireless debugging"]="Bezdrátové ladění"
    ["cs:Start on boot"]="Spustit při startu systému|Začněte na botě"
    ["cs:Watchdog"]="Hlídací pes"
    ["cs:TCP mode"]="TCP režim"
    ["cs:Skip"]="Přeskočit"
    ["cs:Auto-update apps"]="Automaticky aktualizovat aplikace"
    ["cs:Sync repositories automatically"]="Synchronizovat zdroje automaticky"
    ["cs:Always"]="Vždy"
    ["cs:Installer"]="Instalátor"
    ["cs:Shizuku/Sui installer"]="Instalátor Shizuku/Sui"
    ["cs:Save"]="Uložit"
    ["cs:Cancel"]="Zrušit"
    ["cs:Allow"]="Povolit"
    ["cs:Allow all the time"]="Povolit vždy"
    ["cs:Yes"]="Ano"
    ["cs:Continue"]="Pokračovat"
    # da
    ["da:Settings"]="Indstillinger"
    ["da:Auto-update apps"]="Auto-opdater apps"
    ["da:Sync repositories automatically"]="Synkroniser repositories automatisk"
    ["da:Always"]="Altid"
    ["da:Installer"]="Installatør"
    ["da:Shizuku/Sui installer"]="Shizuku-/Sui-installatør"
    ["da:Save"]="Gem"
    ["da:Cancel"]="Annuller"
    ["da:Yes"]="Ja"
    ["da:Continue"]="Fortsæt"
    # de
    ["de:Settings"]="Einstellungen"
    ["de:Startup"]="Start"
    ["de:Wireless debugging"]="Debugging über WLAN"
    ["de:Start on boot"]="Beim Gerätestart starten|Start beim Booten"
    ["de:Watchdog"]="Wachhund"
    ["de:TCP mode"]="TCP-Modus"
    ["de:Auto-update apps"]="Apps automatisch aktualisieren"
    ["de:Sync repositories automatically"]="Paketquellen automatisch synchronisieren"
    ["de:Always"]="Immer"
    ["de:Installer"]="Installation"
    ["de:Shizuku/Sui installer"]="Shizuku/Sui-Installation"
    ["de:Installation method"]="Installationsmethode"
    ["de:Privileged installer backend"]="Backend für privilegierte Installation"
    ["de:Dhizuku only"]="Nur Dhizuku"
    ["de:Save"]="Speichern"
    ["de:Cancel"]="Abbrechen"
    ["de:Allow"]="Zulassen"
    ["de:Allow all the time"]="Immer zulassen"
    ["de:Yes"]="Ja"
    ["de:Continue"]="Weiter"
    # el
    ["el:Settings"]="Ρυθμίσεις"
    ["el:Start on boot"]="Ξεκινήστε από την εκκίνηση"
    ["el:Watchdog"]="Άγρυπνος φρουρός"
    ["el:TCP mode"]="Λειτουργία TCP"
    ["el:Auto-update apps"]="Αυτόματη ενημέρωση εφαρμογών"
    ["el:Sync repositories automatically"]="Αυτόματος συγχρονισμός αποθετηρίων"
    ["el:Always"]="Πάντα"
    ["el:Installer"]="Πρόγραμμα Εγκατάστασης"
    ["el:Shizuku/Sui installer"]="Πρόγραμμα Εγκατάστασης Shizuku/Sui"
    ["el:Installation method"]="Μέθοδος εγκατάστασης"
    ["el:Privileged installer backend"]="Backend εγκατάστασης με προνόμια"
    ["el:Dhizuku only"]="Μόνο Dhizuku"
    ["el:Save"]="Αποθήκευση"
    ["el:Cancel"]="Ακύρωση"
    ["el:OK"]="ΟΚ"
    ["el:Allow all the time"]="Επιτρέπεται συνεχώς"
    ["el:Yes"]="Ναι"
    ["el:Continue"]="Συνέχεια"
    # eo
    ["eo:Settings"]="Agordoj"
    ["eo:Auto-update apps"]="Aŭtomate ĝisdatigi aplikaĵojn"
    ["eo:Sync repositories automatically"]="Sinkronigi deponejojn aŭtomate"
    ["eo:Always"]="Ĉiam"
    ["eo:Installer"]="Instalilo"
    ["eo:Shizuku/Sui installer"]="Instalilo Shizuku/Sui"
    ["eo:Save"]="Konservi"
    ["eo:Cancel"]="Nuligi"
    # es
    ["es:Settings"]="Ajustes|Configuración"
    ["es:Startup"]="Inicio"
    ["es:Wireless debugging"]="Depuración inalámbrica"
    ["es:Start on boot"]="Iniciar al arrancar"
    ["es:Watchdog"]="Perro guardián"
    ["es:TCP mode"]="Modo TCP"
    ["es:Skip"]="Saltar"
    ["es:Auto-update apps"]="Actualizar automáticamente las aplicaciones"
    ["es:Sync repositories automatically"]="Sincronizar automáticamente los repositorios"
    ["es:Always"]="Siempre"
    ["es:Installer"]="Instalador"
    ["es:Shizuku/Sui installer"]="Instalador de Shizuku/Sui"
    ["es:Installation method"]="Método de instalación"
    ["es:Privileged installer backend"]="Backend del instalador con privilegios"
    ["es:Dhizuku only"]="Solo Dhizuku"
    ["es:Save"]="Guardar"
    ["es:Cancel"]="Cancelar"
    ["es:OK"]="Aceptar"
    ["es:Allow"]="Permitir"
    ["es:Allow all the time"]="Permitir siempre"
    ["es:Yes"]="Si|Sí"
    ["es:Continue"]="Continuar"
    # et
    ["et:Settings"]="Seaded"
    ["et:Auto-update apps"]="Uuenda rakendusi automaatselt"
    ["et:Sync repositories automatically"]="Sünkrooni hoidlad automaatselt"
    ["et:Always"]="Alati"
    ["et:Installer"]="Paigaldaja"
    ["et:Shizuku/Sui installer"]="Shizuku/Sui-paigaldaja"
    ["et:Save"]="Salvesta"
    ["et:Cancel"]="Tühista"
    # eu
    ["eu:Auto-update apps"]="Eguneratu aplikazioak automatikoki"
    ["eu:Always"]="Beti"
    ["eu:Cancel"]="Utzi"
    # fa
    ["fa:Settings"]="تنظیمات"
    ["fa:Start on boot"]="شروع در بوت"
    ["fa:Watchdog"]="دیده‌بان"
    ["fa:TCP mode"]="حالت TCP"
    ["fa:Auto-update apps"]="به‌روزرسانی خودکار کاره‌ها"
    ["fa:Sync repositories automatically"]="به‌روزرسانی خودکار مخازن"
    ["fa:Always"]="همیشه"
    ["fa:Installer"]="نصاب"
    ["fa:Shizuku/Sui installer"]="نصاب شیزوکو یا Sui"
    ["fa:Save"]="ذخیره"
    ["fa:Cancel"]="لغو"
    ["fa:OK"]="تایید"
    ["fa:Allow all the time"]="همیشه اجازه داده شود"
    ["fa:Yes"]="بله"
    ["fa:Continue"]="ادامه دهید"
    # fi
    ["fi:Settings"]="Asetukset"
    ["fi:Wireless debugging"]="Langaton virheenkorjaus"
    ["fi:Start on boot"]="Aloita käynnistyksestä"
    ["fi:Watchdog"]="Vahtikoira"
    ["fi:TCP mode"]="TCP-tila"
    ["fi:Auto-update apps"]="Päivitä sovelluksia automaattisesti"
    ["fi:Sync repositories automatically"]="Synkronoi ohjelmalähteet automaattisesti"
    ["fi:Always"]="Aina"
    ["fi:Installer"]="Asentaja"
    ["fi:Shizuku/Sui installer"]="Shizuku-asentaja"
    ["fi:Save"]="Tallenna"
    ["fi:Cancel"]="Peruuta"
    ["fi:Allow"]="Salli"
    ["fi:Allow all the time"]="Anna koko ajan"
    ["fi:Yes"]="Kyllä"
    # fil
    ["fil:Settings"]="Mga Setting|Mga setting"
    ["fil:Wireless debugging"]="Awángkáwad na pagdepurá"
    ["fil:Start on boot"]="Magsimula sa boot"
    ["fil:Watchdog"]="Tagapagbantay"
    ["fil:Allow all the time"]="Laging payagan"
    # fr
    ["fr:Settings"]="Paramètres"
    ["fr:Start on boot"]="Démarrez au démarrage"
    ["fr:Watchdog"]="Chien de garde"
    ["fr:TCP mode"]="Mode TCP"
    ["fr:Auto-update apps"]="Mise à jour automatique des applis"
    ["fr:Sync repositories automatically"]="Synchroniser les dépôts automatiquement"
    ["fr:Always"]="Toujours"
    ["fr:Installer"]="Installateur"
    ["fr:Shizuku/Sui installer"]="Installateur Shizuku/Sui"
    ["fr:Installation method"]="Méthode d'installation"
    ["fr:Privileged installer backend"]="Moteur d'installation privilégié"
    ["fr:Dhizuku only"]="Dhizuku uniquement"
    ["fr:Save"]="Enregistrer"
    ["fr:Cancel"]="Annuler"
    ["fr:Allow all the time"]="Autoriser tout le temps"
    ["fr:Yes"]="Oui"
    ["fr:Continue"]="Continuer"
    # gl
    ["gl:Settings"]="Axustes|Configuración"
    ["gl:Auto-update apps"]="Actualizar automaticamente as aplicacións"
    ["gl:Sync repositories automatically"]="Sincronizar repositorios automaticamente"
    ["gl:Always"]="Sempre"
    ["gl:Installer"]="Instalador"
    ["gl:Shizuku/Sui installer"]="Instalador de Shizuku"
    ["gl:Save"]="Gardar"
    ["gl:Cancel"]="Cancelar"
    ["gl:Yes"]="Si"
    ["gl:Continue"]="Continuar"
    # got
    ["got:Settings"]="𐌻𐌰𐌲𐌴𐌹𐌽𐍉𐍃"
    ["got:Always"]="𐍃𐌹𐌽𐍄𐌴𐌹𐌽𐍉"
    ["got:Installer"]="𐌲𐌰𐍃𐌿𐌻𐌾𐌰"
    ["got:Save"]="𐌱𐌰𐌹𐍂𐌲𐌰𐌽"
    ["got:Cancel"]="𐌱𐌹𐍅𐌰𐌽𐌳𐌾𐌰𐌽"
    ["got:OK"]="𐌾𐌰𐌹"
    # he
    ["he:Settings"]="הגדרות"
    ["he:Auto-update apps"]="עדכן אפליקציות אוטומטי"
    ["he:Sync repositories automatically"]="סנכרון מאגרים באופן אוטומטי"
    ["he:Always"]="תמיד"
    ["he:Installer"]="מתקין"
    ["he:Shizuku/Sui installer"]="מתקין Shizuku/Sui"
    ["he:Save"]="שמור"
    ["he:Cancel"]="ביטול"
    ["he:OK"]="אוקיי"
    # hi
    ["hi:Settings"]="सेटिंग"
    ["hi:Auto-update apps"]="ऐप्स को ऑटो अपडेट करें"
    ["hi:Sync repositories automatically"]="रिपोजिटरी स्वचालित रूप से सिंक्रनाइज़ करें"
    ["hi:Always"]="हमेशा"
    ["hi:Installer"]="इंस्टालर"
    ["hi:Shizuku/Sui installer"]="शिज़ुकु इंस्टालर"
    ["hi:Save"]="सहेजें"
    ["hi:Cancel"]="रद्द करें"
    ["hi:OK"]="ठीक है"
    # hr
    ["hr:Settings"]="Postavke"
    ["hr:Auto-update apps"]="Automatsko ažuriranje aplikacija"
    ["hr:Sync repositories automatically"]="Automatski sinkroniziraj repozitorije"
    ["hr:Always"]="Uvijek"
    ["hr:Installer"]="Instalacijski program"
    ["hr:Shizuku/Sui installer"]="Instalacijski program Shizuku/Sui"
    ["hr:Save"]="Spremi"
    ["hr:Cancel"]="Otkaži"
    ["hr:OK"]="U redu"
    # hu
    ["hu:Settings"]="Beállítások"
    ["hu:Startup"]="Indítás"
    ["hu:Wireless debugging"]="Vezeték nélküli hibakeresés"
    ["hu:Start on boot"]="Indítás rendszerindításkor"
    ["hu:Watchdog"]="Önvédelem|Őrzőkutya"
    ["hu:TCP mode"]="TCP mód"
    ["hu:Skip"]="Kihagyás"
    ["hu:Auto-update apps"]="Alkalmazások automatikus frissítése"
    ["hu:Sync repositories automatically"]="Tárolók automatikus szinkronizálása"
    ["hu:Always"]="Mindig"
    ["hu:Installer"]="Telepítő"
    ["hu:Shizuku/Sui installer"]="Shizuku/Sui telepítő"
    ["hu:Installation method"]="Telepítési eljárás"
    ["hu:Privileged installer backend"]="Kiemelt jogosultságú telepítési háttérprogram"
    ["hu:Dhizuku only"]="Csak Dhizuku"
    ["hu:Save"]="Mentés"
    ["hu:Cancel"]="Mégse"
    ["hu:Allow"]="Engedélyezés"
    ["hu:Allow all the time"]="Mindig engedje meg"
    ["hu:Yes"]="Igen"
    ["hu:Continue"]="Folytatás"
    # hy
    ["hy:Settings"]="Կարգավորումներ"
    ["hy:Start on boot"]="Սկսել boot-ից"
    ["hy:Watchdog"]="Հսկիչ"
    ["hy:TCP mode"]="TCP ռեժիմ"
    ["hy:Allow all the time"]="Միշտ թույլատրել"
    # ia
    ["ia:Settings"]="Parametros"
    ["ia:Auto-update apps"]="Actualisation automatic de applicationes"
    ["ia:Sync repositories automatically"]="Synchronisar repositorios automaticamente"
    ["ia:Always"]="Sempre"
    ["ia:Installer"]="Installator"
    ["ia:Shizuku/Sui installer"]="Installator Shizuku"
    ["ia:Save"]="Salveguardar"
    ["ia:Cancel"]="Cancellar"
    # id
    ["id:Settings"]="Pengaturan"
    ["id:Startup"]="Pengaktifan"
    ["id:Wireless debugging"]="Debugging nirkabel"
    ["id:Start on boot"]="Mulai saat boot"
    ["id:Watchdog"]="Penjaga"
    ["id:TCP mode"]="modus TCP"
    ["id:Skip"]="Lewati"
    ["id:Auto-update apps"]="Perbarui aplikasi secara otomatis"
    ["id:Sync repositories automatically"]="Sinkron repositori secara otomatis"
    ["id:Always"]="Selalu"
    ["id:Installer"]="Pemasang"
    ["id:Shizuku/Sui installer"]="Pemasang Shizuku/Sui"
    ["id:Save"]="Simpan"
    ["id:Cancel"]="Batal"
    ["id:OK"]="Oke"
    ["id:Allow"]="Izinkan"
    ["id:Allow all the time"]="Selalu izinkan"
    ["id:Yes"]="Ya"
    ["id:Continue"]="Lanjut|Lanjutkan"
    # it
    ["it:Settings"]="Impostazioni"
    ["it:Startup"]="Avvio"
    ["it:Wireless debugging"]="Debug wireless"
    ["it:Start on boot"]="Avvia all'accensione|Avvia all'avvio"
    ["it:Watchdog"]="Cane da guardia"
    ["it:TCP mode"]="Modalità TCP"
    ["it:Skip"]="Salta"
    ["it:Auto-update apps"]="Aggiornamento automatico delle app"
    ["it:Sync repositories automatically"]="Sincronizza automaticamente i repository"
    ["it:Always"]="Sempre"
    ["it:Installer"]="Installatore"
    ["it:Shizuku/Sui installer"]="Installatore Shizuku/Sui"
    ["it:Installation method"]="Metodo di installazione"
    ["it:Privileged installer backend"]="Backend dell'installatore privilegiato"
    ["it:Dhizuku only"]="Solo Dhizuku"
    ["it:Save"]="Salva"
    ["it:Cancel"]="Annulla"
    ["it:Allow"]="Consenti"
    ["it:Allow all the time"]="Consenti sempre"
    ["it:Yes"]="Sì"
    ["it:Continue"]="Continua"
    # ja
    ["ja:Settings"]="設定"
    ["ja:Startup"]="起動"
    ["ja:Wireless debugging"]="ワイヤレスデバッグ"
    ["ja:Start on boot"]="端末の起動時に開始|起動時にスタート"
    ["ja:Watchdog"]="ウォッチドッグ"
    ["ja:TCP mode"]="TCPモード"
    ["ja:Skip"]="スキップ"
    ["ja:Auto-update apps"]="アプリを自動更新"
    ["ja:Sync repositories automatically"]="自動的にリポジトリを同期"
    ["ja:Always"]="常に"
    ["ja:Installer"]="インストーラー"
    ["ja:Shizuku/Sui installer"]="Shizuku/Suiインストーラー"
    ["ja:Installation method"]="インストール方法"
    ["ja:Privileged installer backend"]="特権インストーラーのバックエンド"
    ["ja:Dhizuku only"]="Dhizukuのみ"
    ["ja:Import a profile"]="プロファイルを読み込む"
    ["ja:Accept subnet routes"]="サブネットのルートを受け入れる"
    ["ja:Run as exit node"]="出口ノードとして実行"
    ["ja:Enable Web UI"]="Web UI を有効化"
    ["ja:Auto-start on Boot"]="起動時に自動開始"
    ["ja:Save"]="保存"
    ["ja:Cancel"]="キャンセル"
    ["ja:Allow"]="許可する"
    ["ja:Allow all the time"]="常に許可"
    ["ja:Yes"]="はい"
    ["ja:Continue"]="続行"
    ["ja:Turn on"]="オンにする"
    # ka
    ["ka:Settings"]="პარამეტრები"
    ["ka:Start on boot"]="ჩატვირთვისას დაწყება"
    ["ka:Watchdog"]="მაკონტროლებელი"
    ["ka:TCP mode"]="TCP რეჟიმი"
    ["ka:Allow all the time"]="ნება დართეთ ყველა დროის"
    # kk
    ["kk:Auto-update apps"]="Қолданбаларды автоматты түрде жаңарту"
    ["kk:Always"]="Әрқашан"
    ["kk:Cancel"]="Бас тарту"
    # kmr
    ["kmr:Settings"]="Sazkarî"
    ["kmr:Auto-update apps"]="Sepanan xweber rojane bike"
    ["kmr:Sync repositories automatically"]="Xweber embaran hevdem bike"
    ["kmr:Always"]="Her dem"
    ["kmr:Installer"]="Sazker"
    ["kmr:Shizuku/Sui installer"]="Sazkerê Shizuku/Sui"
    ["kmr:Save"]="Tomar bike"
    ["kmr:Cancel"]="Têk bibe"
    ["kmr:OK"]="Baş e"
    # kn
    ["kn:Settings"]="ಅಳವಡಿಕೆಗಳು"
    ["kn:Auto-update apps"]="ಅಪ್ಲಿಕೇಶನ್‌ಗಳನ್ನು ಸ್ವಯಂಚಾಲಿತವಾಗಿ ನವೀಕರಿಸಿ"
    ["kn:Sync repositories automatically"]="ರೆಪೊಸಿಟರಿಗಳನ್ನು ಸ್ವಯಂಚಾಲಿತವಾಗಿ ಸಿಂಕ್ ಮಾಡಿ"
    ["kn:Always"]="ಯಾವಾಗಲೂ"
    ["kn:Installer"]="ಅನುಸ್ಥಾಪಕ"
    ["kn:Shizuku/Sui installer"]="ಶಿಜುಕು ಸ್ಥಾಪಕ"
    ["kn:Save"]="ಉಳಿಸಿ"
    ["kn:Cancel"]="ರದ್ದುಮಾಡು"
    ["kn:OK"]="ಸರಿ"
    # ko
    ["ko:Settings"]="설정"
    ["ko:Startup"]="시작"
    ["ko:Wireless debugging"]="무선 디버깅"
    ["ko:Start on boot"]="부팅 시 시작"
    ["ko:Watchdog"]="워치독|지키는 개"
    ["ko:TCP mode"]="TCP 모드"
    ["ko:Skip"]="건너뛰기"
    ["ko:Auto-update apps"]="앱 자동 업데이트"
    ["ko:Sync repositories automatically"]="저장소 자동 동기화"
    ["ko:Always"]="항상"
    ["ko:Installer"]="설치 관리자"
    ["ko:Shizuku/Sui installer"]="Shizuku 설치 관리자"
    ["ko:Installation method"]="설치 방식"
    ["ko:Import a profile"]="프로필 가져오기"
    ["ko:Accept subnet routes"]="서브넷 경로 수락"
    ["ko:Run as exit node"]="출구 노드로 실행"
    ["ko:Enable Web UI"]="웹 UI 켜기"
    ["ko:Auto-start on Boot"]="부팅 시 자동 시작"
    ["ko:Save"]="저장"
    ["ko:Cancel"]="취소"
    ["ko:OK"]="확인"
    ["ko:Allow"]="허용"
    ["ko:Allow all the time"]="항상 허용"
    ["ko:Yes"]="예"
    ["ko:Continue"]="계속"
    ["ko:Turn on"]="켜기"
    # lt
    ["lt:Settings"]="Nustatymai"
    ["lt:Auto-update apps"]="Automatinis programų atnaujinimas"
    ["lt:Sync repositories automatically"]="Automatiškai sinchronizuoti repozitorijas"
    ["lt:Always"]="Visada"
    ["lt:Installer"]="Diegimo priemonė"
    ["lt:Shizuku/Sui installer"]="Shizuku diegimo programa"
    ["lt:Save"]="Išsaugoti"
    ["lt:Cancel"]="Atšaukti"
    ["lt:OK"]="Gerai"
    # lv
    ["lv:Settings"]="Iestatījumi"
    ["lv:Auto-update apps"]="Automātiski atjaunināt lietotnes"
    ["lv:Sync repositories automatically"]="Automātiski sinhronizēt repozitorijus"
    ["lv:Always"]="Vienmēr"
    ["lv:Installer"]="Izmantot"
    ["lv:Shizuku/Sui installer"]="Shizuku/Sui uzstādīšanu"
    ["lv:Save"]="Saglabāt"
    ["lv:Cancel"]="Atcelt"
    ["lv:OK"]="Labi"
    # ml
    ["ml:Settings"]="ക്രമീകരണങ്ങൾ"
    ["ml:Auto-update apps"]="ആപ്പുകൾ സ്വയമേവ അപ്ഡേറ്റ് ചെയ്യുക"
    ["ml:Sync repositories automatically"]="റിപ്പോസിറ്ററികൾ സ്വയമേവ സമന്വയിപ്പിക്കുക"
    ["ml:Always"]="എപ്പോഴും"
    ["ml:Installer"]="ഇൻസ്റ്റാളർ"
    ["ml:Shizuku/Sui installer"]="Shizuku ഇൻസ്റ്റാളർ"
    ["ml:Save"]="രക്ഷിക്കും"
    ["ml:Cancel"]="റദ്ദാക്കുക"
    ["ml:OK"]="ശരി"
    ["ml:Yes"]="അതെ"
    ["ml:Continue"]="തുടരുക"
    # ms
    ["ms:Settings"]="Aturan|tetapan"
    ["ms:Start on boot"]="Mulakan semasa but"
    ["ms:Watchdog"]="Pengawas"
    ["ms:TCP mode"]="mod TCP"
    ["ms:Auto-update apps"]="Kemaskini apl automatik"
    ["ms:Sync repositories automatically"]="Segerakkan repositori secara automatik"
    ["ms:Always"]="Selalu"
    ["ms:Installer"]="Pemasang"
    ["ms:Shizuku/Sui installer"]="Pemasang Shizuku"
    ["ms:Save"]="Simpan"
    ["ms:Cancel"]="Batal"
    ["ms:Allow all the time"]="Benarkan sepanjang masa"
    # nb
    ["nb:Settings"]="Innstillinger"
    ["nb:Wireless debugging"]="Trådløs feilsøking"
    ["nb:Start on boot"]="Start på oppstart"
    ["nb:Watchdog"]="Vakthund"
    ["nb:TCP mode"]="TCP-modus"
    ["nb:Auto-update apps"]="Installer nye versjoner av programmer automatisk"
    ["nb:Sync repositories automatically"]="Synkroniser pakkebrønner automatisk"
    ["nb:Always"]="Alltid"
    ["nb:Installer"]="Installasjonsprogram"
    ["nb:Shizuku/Sui installer"]="Shizuku"
    ["nb:Save"]="Lagre"
    ["nb:Cancel"]="Avbryt"
    ["nb:Allow"]="Tillat"
    ["nb:Allow all the time"]="Gi all tid"
    ["nb:Yes"]="Ja"
    # nl
    ["nl:Settings"]="Instellingen"
    ["nl:Start on boot"]="Starten bij het opstarten"
    ["nl:Watchdog"]="Bewaker"
    ["nl:TCP mode"]="TCP-modus"
    ["nl:Auto-update apps"]="Apps autom. bijwerken"
    ["nl:Sync repositories automatically"]="Bronnen automatisch synchroniseren"
    ["nl:Always"]="Altijd"
    ["nl:Installer"]="Installatieprogramma"
    ["nl:Shizuku/Sui installer"]="Shizuku/Sui-installatie"
    ["nl:Installation method"]="Installatiemethode"
    ["nl:Privileged installer backend"]="Backend voor geprivilegieerde installatie"
    ["nl:Dhizuku only"]="Alleen Dhizuku"
    ["nl:Save"]="Opslaan"
    ["nl:Cancel"]="Annuleren"
    ["nl:OK"]="Oké"
    ["nl:Allow all the time"]="Altijd toestaan"
    ["nl:Yes"]="Ja"
    ["nl:Continue"]="Doorgaan"
    # nn
    ["nn:Settings"]="Innstillingar"
    ["nn:Auto-update apps"]="Oppdater appane sjølvverkande"
    ["nn:Sync repositories automatically"]="Lat samlingar synkronisera av seg sjølv"
    ["nn:Always"]="Stadig"
    ["nn:Installer"]="Innleggingsvis"
    ["nn:Shizuku/Sui installer"]="Shizuku"
    ["nn:Save"]="Hugs"
    ["nn:Cancel"]="Avbryt"
    ["nn:OK"]="Greitt"
    # or
    ["or:Settings"]="ସେଟିଂ ଗୁଡ଼ିକ"
    ["or:Auto-update apps"]="ଅଟୋ ଅପଡେଟ୍ ଆପ୍ସ"
    ["or:Sync repositories automatically"]="ସଂଗ୍ରହାଳୟଗୁଡ଼ିକ ସ୍ୱୟଂଚାଳିତ ଭାବରେ ସିଙ୍କ କରନ୍ତୁ"
    ["or:Always"]="ସର୍ବଦା"
    ["or:Installer"]="ସଂସ୍ଥାପକ"
    ["or:Shizuku/Sui installer"]="Shizuku ସଂସ୍ଥାପକ"
    ["or:Save"]="ସଞ୍ଚୟ କରନ୍ତୁ"
    ["or:Cancel"]="ବାତିଲ କରନ୍ତୁ"
    ["or:OK"]="ଠିକ ଅଛି"
    # pa
    ["pa:Settings"]="ਸੈਟਿੰਗਾਂ"
    ["pa:Auto-update apps"]="ਐਪਸ ਨੂੰ ਆਟੋ ਅੱਪਡੇਟ ਕਰੋ"
    ["pa:Sync repositories automatically"]="ਰਿਪੋਜ਼ਟਰੀਆਂ ਨੂੰ ਆਟੋਮੈਟਿਕਲੀ ਸਿੰਕ ਕਰੋ"
    ["pa:Always"]="ਹਮੇਸ਼ਾਂ"
    ["pa:Installer"]="ਇੰਸਟਾਲਰ"
    ["pa:Shizuku/Sui installer"]="ਸ਼ਿਜ਼ੂਕੂ ਇੰਸਟਾਲਰ"
    ["pa:Save"]="ਸੁਰੱਖਿਅਤ ਕਰੋ"
    ["pa:Cancel"]="ਰੱਦ ਕਰੋ"
    ["pa:OK"]="ਠੀਕ ਹੈ"
    # pl
    ["pl:Settings"]="Ustawienia"
    ["pl:Wireless debugging"]="Debugowanie bezprzewodowe"
    ["pl:Start on boot"]="Uruchamiaj przy starcie"
    ["pl:Watchdog"]="Nadzorowanie"
    ["pl:TCP mode"]="Tryb TCP"
    ["pl:Auto-update apps"]="Aktualizuj aplikacje automatycznie"
    ["pl:Sync repositories automatically"]="Automatyczna synchronizacja repozytoriów"
    ["pl:Always"]="Zawsze"
    ["pl:Installer"]="Instalator"
    ["pl:Shizuku/Sui installer"]="Shizuku/Sui"
    ["pl:Installation method"]="Metoda instalacji"
    ["pl:Save"]="Zapisz"
    ["pl:Cancel"]="Anuluj"
    ["pl:Allow"]="Zezwól"
    ["pl:Allow all the time"]="Zawsze zezwalaj"
    ["pl:Yes"]="Tak"
    ["pl:Continue"]="Kontynuuj"
    # pt
    ["pt:Settings"]="Configurações|Definições"
    ["pt:Startup"]="Inicialização"
    ["pt:Wireless debugging"]="Depuração por Wi‑Fi"
    ["pt:Start on boot"]="Iniciar ao ligar|Iniciar na inicialização|Iniciar no arranque"
    ["pt:Watchdog"]="Cão de guarda"
    ["pt:TCP mode"]="Modo TCP"
    ["pt:Skip"]="Pular"
    ["pt:Auto-update apps"]="Atualizar aplicações automaticamente|Atualizar apps automaticamente"
    ["pt:Sync repositories automatically"]="Sincronizar repositórios automaticamente"
    ["pt:Always"]="Sempre"
    ["pt:Installer"]="Instalador"
    ["pt:Shizuku/Sui installer"]="Instalador Shizuku/Sui"
    ["pt:Installation method"]="Método de instalação"
    ["pt:Privileged installer backend"]="Backend do instalador privilegiado"
    ["pt:Dhizuku only"]="Apenas Dhizuku"
    ["pt:Save"]="Guardar|Salvar"
    ["pt:Cancel"]="Cancelar"
    ["pt:Allow"]="Autorizar"
    ["pt:Allow all the time"]="Permitir o tempo todo"
    ["pt:Yes"]="Sim|sim"
    ["pt:Continue"]="Continuar"
    # ro
    ["ro:Settings"]="Setări"
    ["ro:Startup"]="Lansare"
    ["ro:Wireless debugging"]="Depanare fără fir"
    ["ro:Start on boot"]="Pornire automată|Pornire la pornire"
    ["ro:Watchdog"]="Câine de pază"
    ["ro:TCP mode"]="Mod TCP"
    ["ro:Skip"]="Omite"
    ["ro:Auto-update apps"]="Actualizare automată a aplicațiilor"
    ["ro:Sync repositories automatically"]="Sincronizează depozitele automat"
    ["ro:Always"]="Întotdeauna"
    ["ro:Installer"]="Instalator"
    ["ro:Shizuku/Sui installer"]="Instalator Shizuku/Sui"
    ["ro:Save"]="Salvează"
    ["ro:Cancel"]="Anulează"
    ["ro:Allow"]="Permite"
    ["ro:Allow all the time"]="Permite tot timpul"
    ["ro:Yes"]="Da"
    ["ro:Continue"]="Continuă"
    # ru
    ["ru:Settings"]="Настройки"
    ["ru:Startup"]="Запуск"
    ["ru:Wireless debugging"]="Беспроводная отладка|Отладка по Wi-Fi"
    ["ru:Start on boot"]="Запуск при загрузке|Запускать при загрузке"
    ["ru:Watchdog"]="Системный таймер|Сторожевой пес|Сторожевой таймер"
    ["ru:TCP mode"]="TCP-режим|Режим TCP"
    ["ru:Skip"]="Пропустить"
    ["ru:Auto-update apps"]="Автообновление приложений"
    ["ru:Sync repositories automatically"]="Автоcинхронизация репозиториев"
    ["ru:Always"]="Всегда"
    ["ru:Installer"]="Установщик"
    ["ru:Shizuku/Sui installer"]="Установщик через Shizuku/Sui"
    ["ru:Installation method"]="Метод установки"
    ["ru:Privileged installer backend"]="Привилегированный установщик"
    ["ru:Dhizuku only"]="Только Dhizuku"
    ["ru:Import a profile"]="Импортировать профиль"
    ["ru:Accept subnet routes"]="Принимать маршруты подсетей"
    ["ru:Run as exit node"]="Быть выходным узлом"
    ["ru:Enable Web UI"]="Включить Веб-интерфейс"
    ["ru:Auto-start on Boot"]="Автозапуск при загрузке"
    ["ru:Save"]="Сохранить"
    ["ru:Cancel"]="Отмена"
    ["ru:OK"]="ОК"
    ["ru:Allow"]="Разрешить"
    ["ru:Allow all the time"]="Всегда разрешать|Разрешать всегда|Разрешить всегда"
    ["ru:Yes"]="Да"
    ["ru:Continue"]="Продолжить"
    ["ru:Turn on"]="Включить"
    # ryu
    ["ryu:Settings"]="しってい"
    ["ryu:Auto-update apps"]="アプリじちゃーっしアップデートすん"
    ["ryu:Sync repositories automatically"]="じちゃーてぃきんかいリポジトリちゃーき"
    ["ryu:Always"]="ちゃー"
    ["ryu:Installer"]="インストーラー"
    ["ryu:Shizuku/Sui installer"]="Shizukuインストーラー"
    ["ryu:Save"]="ふずん"
    ["ryu:Cancel"]="キャンセル"
    # sl
    ["sl:Settings"]="Nastavitve"
    ["sl:Start on boot"]="Zaženi ob zagonu"
    ["sl:Watchdog"]="Nadzorni pes"
    ["sl:TCP mode"]="Način TCP"
    ["sl:Auto-update apps"]="Samodejno posodobite aplikacije"
    ["sl:Sync repositories automatically"]="Avtomatično sinhroniziraj skladišča"
    ["sl:Always"]="Vedno"
    ["sl:Installer"]="Namestitveni program"
    ["sl:Shizuku/Sui installer"]="Shizuku namestitveni program"
    ["sl:Save"]="Shrani"
    ["sl:Cancel"]="Prekliči"
    ["sl:OK"]="Vredu"
    ["sl:Allow all the time"]="Dovoli ves čas"
    # sr
    ["sr:Settings"]="Подешавања"
    ["sr:Start on boot"]="Покрени при покретању"
    ["sr:Watchdog"]="Чувар"
    ["sr:TCP mode"]="TCP режим"
    ["sr:Auto-update apps"]="Аутоматско ажурирање апликација"
    ["sr:Sync repositories automatically"]="Аутоматска синхронизација репозиторијума"
    ["sr:Always"]="Увек"
    ["sr:Installer"]="Програм за инсталацију"
    ["sr:Shizuku/Sui installer"]="Програм за инсталацију „Shizuku/Sui“"
    ["sr:Save"]="Сачувај"
    ["sr:Cancel"]="Откажи"
    ["sr:OK"]="У реду"
    ["sr:Allow all the time"]="Дозволи све време"
    # su
    ["su:Settings"]="Pangaturan"
    ["su:Auto-update apps"]="Otomatis nganyarkeun aplikasi"
    ["su:Sync repositories automatically"]="Sinkron repositori otomatis"
    ["su:Always"]="Salawasna"
    ["su:Installer"]="Pamasang"
    ["su:Shizuku/Sui installer"]="Pamasang Shizuku/Sui"
    ["su:Save"]="Simpen"
    ["su:Cancel"]="Bolay"
    ["su:OK"]="Heug"
    # sv
    ["sv:Settings"]="Inställningar"
    ["sv:Start on boot"]="Starta vid uppstart"
    ["sv:Watchdog"]="Vakthund"
    ["sv:TCP mode"]="TCP-läge"
    ["sv:Auto-update apps"]="Uppdatera appar automatiskt"
    ["sv:Sync repositories automatically"]="Synkronisera arkiv automatiskt"
    ["sv:Always"]="Alltid"
    ["sv:Installer"]="Installerare"
    ["sv:Shizuku/Sui installer"]="Shizuku/Sui installerare"
    ["sv:Save"]="Spara"
    ["sv:Cancel"]="Avbryt"
    ["sv:OK"]="Okej"
    ["sv:Allow all the time"]="Tillåt hela tiden"
    ["sv:Yes"]="Ja"
    ["sv:Continue"]="Fortsätt"
    # ta
    ["ta:Settings"]="அமைப்புகள்"
    ["ta:Start on boot"]="துவக்கத்தில் தொடங்கு"
    ["ta:Watchdog"]="கண்காணிப்பு நாய்"
    ["ta:TCP mode"]="TCP பயன்முறை"
    ["ta:Auto-update apps"]="ஆட்டோ புதுப்பிப்பு பயன்பாடுகள்"
    ["ta:Sync repositories automatically"]="களஞ்சியங்களை தானாக ஒத்திசைக்கவும்"
    ["ta:Always"]="எப்போதும்"
    ["ta:Installer"]="நிறுவி"
    ["ta:Shizuku/Sui installer"]="சிசுகு உறுப்பினர்கள் கோ"
    ["ta:Save"]="சேமி"
    ["ta:Cancel"]="ரத்துசெய்"
    ["ta:OK"]="சரி"
    ["ta:Allow all the time"]="எல்லா நேரங்களிலும் அனுமதி"
    # th
    ["th:Settings"]="การตั้งค่า"
    ["th:Startup"]="การเริ่มต้น"
    ["th:Wireless debugging"]="การดีบักแบบไร้สาย"
    ["th:Start on boot"]="เริ่มต้นเมื่อบูตเครื่อง"
    ["th:Watchdog"]="สุนัขเฝ้าบ้าน"
    ["th:TCP mode"]="โหมด TCP"
    ["th:Skip"]="ข้าม"
    ["th:Auto-update apps"]="อัปเดตแอปอัตโนมัติ"
    ["th:Cancel"]="ยกเลิก"
    ["th:Allow"]="อนุญาต"
    ["th:Allow all the time"]="อนุญาตเสมอ"
    ["th:Yes"]="ใช่"
    ["th:Continue"]="ดำเนินการต่อ"
    # tl
    ["tl:Settings"]="Mga setting"
    ["tl:Auto-update apps"]="Awtomatikong i-update ang mga app"
    ["tl:Sync repositories automatically"]="Awtomatikong i-sync ang mga repositoryo"
    ["tl:Always"]="Palagi"
    ["tl:Shizuku/Sui installer"]="Shizuku Installer"
    ["tl:Save"]="I-save"
    ["tl:Cancel"]="Kanselahin"
    ["tl:OK"]="mabuti"
    # tr
    ["tr:Settings"]="Ayarlar"
    ["tr:Startup"]="Başlatma"
    ["tr:Wireless debugging"]="Kablosuz hata ayıklama"
    ["tr:Start on boot"]="Açılışta başlat|Önyüklemede başla"
    ["tr:Watchdog"]="Bekçi köpeği"
    ["tr:TCP mode"]="TCP modu"
    ["tr:Skip"]="Atla"
    ["tr:Auto-update apps"]="Uygulamaları otomatik güncelle"
    ["tr:Sync repositories automatically"]="Depoları otomatik senkronize et"
    ["tr:Always"]="Her zaman"
    ["tr:Installer"]="Kurucu"
    ["tr:Shizuku/Sui installer"]="Shizuku/Sui kurucusu"
    ["tr:Installation method"]="Yükleme yöntemi"
    ["tr:Save"]="Kaydet"
    ["tr:Cancel"]="İptal|İptal et"
    ["tr:OK"]="Tamam"
    ["tr:Allow"]="İzin Ver"
    ["tr:Allow all the time"]="Her zaman izin ver"
    ["tr:Yes"]="Evet"
    ["tr:Continue"]="Devam|Devam et"
    # uk
    ["uk:Settings"]="Налаштування"
    ["uk:Startup"]="Запуск"
    ["uk:Wireless debugging"]="Бездротове налагодження"
    ["uk:Start on boot"]="Запуск при завантаженні|Запускати при завантаженні"
    ["uk:Watchdog"]="Сторожовий пес|Сторожовий таймер"
    ["uk:TCP mode"]="Режим TCP"
    ["uk:Skip"]="Пропустити"
    ["uk:Auto-update apps"]="Автоматичне оновлення програм"
    ["uk:Sync repositories automatically"]="Автосинхронізація репозиторіїв"
    ["uk:Always"]="Завжди"
    ["uk:Installer"]="Інсталятор"
    ["uk:Shizuku/Sui installer"]="Shizuku/Sui інсталятор"
    ["uk:Installation method"]="Спосіб встановлення"
    ["uk:Save"]="Зберегти"
    ["uk:Cancel"]="Скасувати"
    ["uk:OK"]="Добре"
    ["uk:Allow"]="Дозволити"
    ["uk:Allow all the time"]="Завжди дозволяти"
    ["uk:Yes"]="Так"
    ["uk:Continue"]="Продовжити"
    # ur
    ["ur:Auto-update apps"]="خودکار اپ ڈیٹ ایپس"
    ["ur:Always"]="ہمیشہ"
    ["ur:Cancel"]="منسوخ کریں"
    # vi
    ["vi:Settings"]="Cài đặt|Thiết đặt"
    ["vi:Startup"]="Khởi động"
    ["vi:Wireless debugging"]="Gỡ lỗi không dây"
    ["vi:Start on boot"]="Bắt đầu khi khởi động"
    ["vi:Watchdog"]="Chó canh gác|Trình giám sát|Trình giám sát hệ thống"
    ["vi:TCP mode"]="Chế độ TCP"
    ["vi:Skip"]="Bỏ qua"
    ["vi:Auto-update apps"]="Tự động cập nhật ứng dụng"
    ["vi:Sync repositories automatically"]="Đồng bộ kho tự động"
    ["vi:Always"]="Luôn luôn"
    ["vi:Installer"]="Trình cài đặt"
    ["vi:Shizuku/Sui installer"]="Trình cài đặt Shizuku/Sui"
    ["vi:Save"]="Lưu"
    ["vi:Cancel"]="Hủy"
    ["vi:Allow"]="Cho phép"
    ["vi:Allow all the time"]="Cho phép mọi lúc"
    ["vi:Yes"]="Có|Đúng"
    ["vi:Continue"]="Tiếp tục"
    # yue
    ["yue:Settings"]="設定"
    ["yue:Auto-update apps"]="自動更新啲 app"
    ["yue:Sync repositories automatically"]="自動同步啲存庫"
    ["yue:Always"]="一律"
    ["yue:Installer"]="安裝工具"
    ["yue:Shizuku/Sui installer"]="Shizuku/Sui 安裝工具"
    ["yue:Save"]="儲存"
    ["yue:Cancel"]="取消"
    ["yue:OK"]="確定"
    # zh
    ["zh:Settings"]="設定|设置"
    ["zh:Startup"]="启动|啟動"
    ["zh:Wireless debugging"]="无线调试|無線偵錯"
    ["zh:Start on boot"]="开机自启|自启动|開機時啟動"
    ["zh:Watchdog"]="看門狗|看门狗"
    ["zh:TCP mode"]="TCP 模式"
    ["zh:Skip"]="略過|跳过"
    ["zh:Auto-update apps"]="自动更新应用|自動更新程式"
    ["zh:Sync repositories automatically"]="自动同步存储库|自動同步儲存庫"
    ["zh:Always"]="总是|總是"
    ["zh:Installer"]="安装器|安裝程式"
    ["zh:Shizuku/Sui installer"]="Shizuku/Sui 安装器|Shizuku/Sui 安裝程式"
    ["zh:Installation method"]="安装方式|安裝方式"
    ["zh:Privileged installer backend"]="提权安装器后端|特權安裝程式後端"
    ["zh:Dhizuku only"]="仅 Dhizuku|僅限 Dhizuku"
    ["zh:Import a profile"]="匯入配置|导入配置"
    ["zh:Accept subnet routes"]="接受子網路由|接受子网路由"
    ["zh:Run as exit node"]="作为出口节点运行|作為出口節點執行"
    ["zh:Enable Web UI"]="启用 Web UI|啟用網頁介面"
    ["zh:Auto-start on Boot"]="开机自启动|開機自啟"
    ["zh:Save"]="保存|儲存"
    ["zh:Cancel"]="取消"
    ["zh:OK"]="好的"
    ["zh:Allow"]="允許|允许"
    ["zh:Allow all the time"]="一律允許|始终允许"
    ["zh:Yes"]="是"
    ["zh:Continue"]="繼續|继续"
    ["zh:Turn on"]="开启|開啟"
)
UI_LANGS=" af ar az be bg bn bs ca cs da de el eo es et eu fa fi fil fr gl got he hi hr hu hy ia id it ja ka kk kmr kn ko lt lv ml ms nb nl nn or pa pl pt ro ru ryu sl sr su sv ta th tl tr uk ur vi yue zh "

# ----- reading and tapping the screen ----------------------------------------
# uiautomator describes what is on the screen as a tree of controls: text,
# description, resource id, class, state and bounds. Everything here finds a
# control in that tree by what it says or what it is, and taps the middle of the
# one found, so it does not depend on screen size, density or layout. A screen is
# kept as a tab separated table, one control per line:
#   1 text  2 description  3 resource-id  4 class  5 package  6 checkable
#   7 checked  8 clickable  9 enabled  10 scrollable  11-14 bounds (x1 y1 x2 y2)
# A selector is  field=regex  (several joined by &, a leading ! negates one);
# fields: text desc rid class pkg checkable checked clickable enabled scrollable,
# and "any" for text or description. Matching ignores case.
UI_TSV=""
UI_W=0
UI_H=0
UI_CONFIRM=""                # set per phone by ui_prepare
UI_LANG=en
UI_OVERFLOW='desc=^(More options|More|Overflow|Menu)$'

# The accessibility dump (XML) on stdin, as the table on stdout.
ui_parse() {
    tr -d '\r' | tr '>' '\n' | awk '
        function attr(s, n,   p, r) {
            p = index(s, " " n "=\"")
            if (!p) return ""
            r = substr(s, p + length(n) + 3)
            return substr(r, 1, index(r, "\"") - 1)
        }
        function dec(v) {
            gsub(/&#10;|&#13;|&#9;/, " ", v)
            gsub(/&#[0-9]+;|&#x[0-9a-fA-F]+;/, "?", v)
            gsub(/&lt;/, "<", v); gsub(/&gt;/, ">", v); gsub(/&quot;/, "\"", v); gsub(/&apos;/, "\047", v)
            gsub(/&amp;/, "\\&", v)
            gsub(/\t/, " ", v)
            return v
        }
        /^<node / {
            b = attr($0, "bounds")
            gsub(/\]\[/, ",", b); gsub(/\[/, "", b); gsub(/\]/, "", b)
            if (split(b, a, ",") != 4 || a[3] <= a[1] || a[4] <= a[2]) next
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%d\t%d\t%d\n",
                dec(attr($0, "text")), dec(attr($0, "content-desc")), attr($0, "resource-id"),
                attr($0, "class"), attr($0, "package"), attr($0, "checkable"), attr($0, "checked"),
                attr($0, "clickable"), attr($0, "enabled"), attr($0, "scrollable"),
                a[1], a[2], a[3], a[4]
        }'
}

# Read the screen into $UI_TSV (and its size into UI_W/UI_H). The dump fails now and
# then while something is animating, so it is tried three times.
ui_dump() {
    local serial="$1" i out
    for i in 1 2 3; do
        out="$(limit 40 adb -s "$serial" shell uiautomator dump /data/local/tmp/ri-ui.xml 2>&1 </dev/null | tr -d '\r')"
        if [[ "$out" == *dumped* ]] &&
            limit 40 adb -s "$serial" shell cat /data/local/tmp/ri-ui.xml 2>/dev/null </dev/null | ui_parse >"$UI_TSV.new" &&
            [[ -s "$UI_TSV.new" ]]; then
            mv "$UI_TSV.new" "$UI_TSV"
            read -r UI_W UI_H < <(awk -F'\t' '{ if ($13 + 0 > w) w = $13; if ($14 + 0 > h) h = $14 } END { print w + 0, h + 0 }' "$UI_TSV")
            return 0
        fi
        sleep 1
    done
    return 1
}

# ui_find SELECTOR [text]: the best control on screen that matches (enabled and
# clickable ones first), as "x y" of its middle, or its text. Fails when none match.
# Controls whose middle is off the screen are not counted.
ui_find() {
    awk -F'\t' -v sel="$1" -v mode="${2:-xy}" -v w="$UI_W" -v h="$UI_H" '
        BEGIN {
            n = split(sel, c, "&")
            for (i = 1; i <= n; i++) {
                neg[i] = (substr(c[i], 1, 1) == "!")
                if (neg[i]) c[i] = substr(c[i], 2)
                e = index(c[i], "=")
                fld[i] = substr(c[i], 1, e - 1)
                re[i] = tolower(substr(c[i], e + 1))
            }
            idx["text"] = 1; idx["desc"] = 2; idx["rid"] = 3; idx["class"] = 4; idx["pkg"] = 5
            idx["checkable"] = 6; idx["checked"] = 7; idx["clickable"] = 8; idx["enabled"] = 9; idx["scrollable"] = 10
            best = -1
        }
        {
            cx = ($11 + $13) / 2; cy = ($12 + $14) / 2
            if (cx < 0 || cy < 0 || (w > 0 && cx >= w) || (h > 0 && cy >= h)) next
            for (i = 1; i <= n; i++) {
                if (fld[i] == "any") m = (tolower($1) ~ re[i]) || (tolower($2) ~ re[i])
                else if (fld[i] in idx) m = (tolower($(idx[fld[i]])) ~ re[i])
                else m = 0
                if ((m ? 1 : 0) == neg[i]) next
            }
            score = ($9 == "true") * 4 + ($8 == "true") * 2 + ($6 == "true")
            if (score >= best) { best = score; bx = int(cx); by = int(cy); bt = $1 }
        }
        END {
            if (best < 0) exit 1
            if (mode == "text") print bt; else print bx, by
        }' "$UI_TSV"
}

ui_has() { ui_find "$1" >/dev/null; }

# The label and what it reads as in the phone's language, as regex alternatives.
# Characters that mean something in a regex or a selector are made literal.
ui_alts() {
    local all="$1" key="$UI_LANG:$1"
    [[ -z "${UI_TR[$key]:-}" ]] || all+="|${UI_TR[$key]}"
    printf '%s' "$all" | sed 's/[][\\^&=]/\x01/g; s/[*.$+?(){}]/[&]/g; s/\x01/./g'
}

# A label as a regex: at the start of a control's text or the whole of it
# ("Installer" also matches a row that reads "Installer Legacy") ...
ui_label() { printf '^(%s)( |$)' "$(ui_alts "$1")"; }

# ... anywhere among the words of the text ...
ui_word() { printf '(^| )(%s)( |$)' "$(ui_alts "$1")"; }

# ... or exactly the whole text.
ui_exact() { printf '^(%s)$' "$(ui_alts "$1")"; }

ui_tap_xy() {   # ui_tap_xy SERIAL "x y"
    # shellcheck disable=SC2086
    phone "$1" shell input tap $2 >/dev/null 2>&1
    sleep "$UI_SETTLE"
}

# Wait until a control matching the selector is on screen.
ui_wait() {
    local serial="$1" sel="$2" end
    end=$((SECONDS + ${3:-$UI_WAIT}))
    while :; do
        ui_dump "$serial" && ui_has "$sel" && return 0
        ((SECONDS >= end)) && return 1
        sleep 1
    done
}

# Wait for a control, then tap its middle.
ui_tap() {
    local serial="$1" sel="$2" xy
    ui_wait "$serial" "$sel" "${3:-}" || return 1
    xy="$(ui_find "$sel")" || return 1
    ui_tap_xy "$serial" "$xy"
}

# Scroll a list one screen: down shows what is below.
ui_swipe() {
    local x=$((UI_W / 2)) a=$((UI_H * 7 / 10)) b=$((UI_H * 3 / 10)) t
    if [[ "$2" != down ]]; then t=$a; a=$b; b=$t; fi
    phone "$1" shell input swipe "$x" "$a" "$x" "$b" 400 >/dev/null 2>&1
    sleep "$UI_SETTLE"
}

# Bring a control into view: look, then scroll down until the list stops moving,
# then up. 0 when it is on screen (and in the fresh dump).
ui_scroll_find() {
    local serial="$1" sel="$2" dir i
    ui_wait "$serial" "$sel" 4 && return 0
    [[ -s "$UI_TSV" ]] || return 1
    for dir in down up; do
        for ((i = 0; i < 12; i++)); do
            cp "$UI_TSV" "$UI_TSV.prev"
            ui_swipe "$serial" "$dir"
            ui_dump "$serial" || return 1
            ui_has "$sel" && return 0
            cmp -s "$UI_TSV" "$UI_TSV.prev" && break
        done
    done
    return 1
}

# If a confirmation dialog (OK, Allow, ...) is on screen, answer it. Uses the last dump.
ui_confirm_dialog() {
    local serial="$1" xy
    # Android's own dialogs are found by their button ids, which have no language.
    xy="$(ui_find "$UI_CONFIRM")" ||
        xy="$(ui_find "rid=^android:id/button1\$")" ||
        xy="$(ui_find "rid=:id/permission_allow_button\$")" || return 1
    ui_tap_xy "$serial" "$xy"
    ui_dump "$serial"
    return 0
}

# Wait a few seconds for a permission dialog (Shizuku asking whether an app may use
# it) and allow it. Fine when none comes.
ui_allow_wait() {
    local serial="$1" end
    end=$((SECONDS + ${2:-6}))
    while ((SECONDS < end)); do
        ui_dump "$serial" && ui_confirm_dialog "$serial" && return 0
        sleep 1
    done
    return 1
}

# on, off or unknown for the switch that belongs to the control labelled by the
# regex. A switch is a "checkable" control. It may be the labelled control itself
# (one row that is a switch), contain the label, or sit in the same row beside it.
ui_switch_state() {
    awk -F'\t' -v re="$1" -v h="$UI_H" '
        BEGIN { re = tolower(re) }
        { n++; t[n] = tolower($1); d[n] = tolower($2); ck[n] = $6; ch[n] = $7
          x1[n] = $11; y1[n] = $12; x2[n] = $13; y2[n] = $14 }
        END {
            L = 0
            for (i = 1; i <= n; i++)
                if ((t[i] ~ re || d[i] ~ re) && (!L || (x2[i]-x1[i])*(y2[i]-y1[i]) < (x2[L]-x1[L])*(y2[L]-y1[L]))) L = i
            if (!L) { print "unknown"; exit }
            cx = (x1[L] + x2[L]) / 2; cy = (y1[L] + y2[L]) / 2
            S = 0
            if (ck[L] == "true") S = L
            else {
                for (i = 1; i <= n; i++)
                    if (ck[i] == "true" && x1[i] <= cx && cx <= x2[i] && y1[i] <= cy && cy <= y2[i] &&
                        (!S || (x2[i]-x1[i])*(y2[i]-y1[i]) < (x2[S]-x1[S])*(y2[S]-y1[S]))) S = i
                if (!S) {
                    best = h / 12 + 1
                    for (i = 1; i <= n; i++) {
                        if (ck[i] != "true") continue
                        dy = (y1[i] + y2[i]) / 2 - cy; if (dy < 0) dy = -dy
                        if (dy < best) { best = dy; S = i }
                    }
                }
            }
            if (!S) print "unknown"; else print (ch[S] == "true" ? "on" : "off")
        }' "$UI_TSV"
}

# ui_switch SERIAL LABEL_REGEX on|off: set the switch with that label, checking
# the result on screen. 0 done, 1 not found or it would not change, 2 the screen
# does not say which state it is in (then it is left alone).
ui_switch() {
    local serial="$1" re="$2" want="$3" state taps xy
    ui_scroll_find "$serial" "any=$re" || return 1
    for ((taps = 0; taps < 2; taps++)); do
        state="$(ui_switch_state "$re")"
        [[ "$state" == "$want" ]] && return 0
        [[ "$state" == unknown ]] && return 2
        xy="$(ui_find "any=$re")" || return 1
        ui_tap_xy "$serial" "$xy"
        ui_dump "$serial" || return 1
        ui_confirm_dialog "$serial" || true
        [[ "$(ui_switch_state "$re")" == "$want" ]] && return 0
        sleep 2
        ui_dump "$serial" || return 1
    done
    [[ "$(ui_switch_state "$re")" == "$want" ]]
}

# ui_choose SERIAL ROW OPTION [grant]: open a row (by its text) that lists choices
# and pick one (by its text). With "grant", a Shizuku permission dialog that follows
# is allowed. Succeeds when the list is closed again and the row shows the choice.
ui_choose() {
    local serial="$1" row opt xy grant="${4:-}"
    row="$(ui_label "$2")"
    opt="$(ui_label "$3")"
    ui_scroll_find "$serial" "any=$row" || return 1
    xy="$(ui_find "any=$row")" || return 1
    ui_tap_xy "$serial" "$xy"
    ui_tap "$serial" "any=$opt" 10 || return 1
    if [[ "$grant" == grant ]]; then ui_allow_wait "$serial" 6 || true; fi
    sleep 1
    ui_dump "$serial" || return 1
    ui_has "any=$(ui_exact Cancel)" && return 1
    ui_has "any=$(ui_word "$3")"
}

# Open an entry of the top bar's menu, whether it shows on the bar or sits behind the
# "more" button. The app may need a while on its first start.
ui_open_menu_item() {
    local serial="$1" label="$2" rid="${3:-}" re end xy
    re="$(ui_label "$label")"
    end=$((SECONDS + UI_WAIT + 35))
    while ((SECONDS < end)); do
        if ui_dump "$serial"; then
            if [[ -n "$rid" ]] && xy="$(ui_find "rid=$rid")"; then ui_tap_xy "$serial" "$xy"; return 0; fi
            if xy="$(ui_find "any=$re&!class=EditText")"; then ui_tap_xy "$serial" "$xy"; return 0; fi
            if xy="$(ui_find "$UI_OVERFLOW")" || xy="$(ui_find "class=OverflowMenuButton")"; then
                ui_tap_xy "$serial" "$xy"
                ui_tap "$serial" "any=$re" 8 && return 0
            fi
        fi
        sleep 1
    done
    return 1
}

ui_prepare() {   # ui_prepare SERIAL: can this phone's screens be driven? sets UI_ON
    local serial="$1" loc lang
    UI_ON=yes
    if [[ "$NO_UI" == yes ]]; then
        UI_ON=no
        info "Settings inside the apps are left to you (--no-ui)."
        return 0
    fi
    loc="$(phone_sh "$serial" getprop persist.sys.locale)"
    [[ -n "$loc" ]] || loc="$(phone_sh "$serial" getprop ro.product.locale)"
    [[ -n "$loc" ]] || loc="$(phone_sh "$serial" getprop persist.sys.language)"
    lang="${loc%%[-_]*}"
    lang="${lang,,}"
    case "$lang" in iw) lang=he ;; in) lang=id ;; no) lang=nb ;; esac
    UI_LANG="${lang:-en}"
    if [[ "$UI_LANG" != en ]]; then
        if [[ "$UI_LANGS" != *" $UI_LANG "* ]]; then
            warn "The phone's language is $loc, which none of the apps' translation files cover here."
            warn "Their settings are left to you."
            UI_ON=no
            return 0
        fi
        info "Phone language $loc: screens are read in it (and in English)."
    fi
    UI_CONFIRM="any=^($(ui_alts OK)|$(ui_alts Allow)|$(ui_alts "Allow all the time")|$(ui_alts Yes)|$(ui_alts "Turn on")|$(ui_alts Continue)|$(ui_alts "Got it"))\$&clickable=true"
    if [[ -z "$UI_TMP" || ! -d "$UI_TMP" ]]; then
        UI_TMP="$(mktemp -d)" || { UI_ON=no; return 0; }
    fi
    UI_TSV="$UI_TMP/screen.tsv"
    : >"$UI_TSV"
    if ! ui_dump "$serial"; then
        warn "This phone does not give out its screen contents (uiautomator). Settings inside the apps are left to you."
        UI_ON=no
    fi
}

# try_step SERIAL "what to do by hand" COMMAND...: run a screen step; if the screens
# cannot be driven or the step fails, keep the hand instructions for the summary.
try_step() {
    local serial="$1" text="$2"
    shift 2
    if [[ "$UI_ON" == yes ]] && "$@"; then return 0; fi
    MANUAL+=("$serial  $text")
    return 1
}

# ----- settings inside the apps ----------------------------------------------
# Each of these opens the app, goes to the setting by its label and checks the
# result on screen. What they cannot do is added to MANUAL, with the steps to do
# by hand, and shown in the summary.

# Bring an app to the front, with the screen on.
front_app() {
    local serial="$1" pkg="$2"
    wake_phone "$serial"
    launch_app "$serial" "$pkg" || return 1
    wait_for_focus "$serial" "$pkg" || true
}

# Lets an app run and post notifications in the background, so what it does by
# itself (updating) is not held back by battery saving.
allow_background() {
    local serial="$1" pkg="$2" sdk
    sdk="$(phone_sh "$serial" getprop ro.build.version.sdk)"
    if [[ "$sdk" =~ ^[0-9]+$ ]] && ((sdk >= 33)); then
        phone "$serial" shell pm grant "$pkg" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1
    fi
    phone "$serial" shell dumpsys deviceidle whitelist "+$pkg" >/dev/null 2>&1
    phone "$serial" shell cmd appops set "$pkg" RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
}

# Gets to Shizuku-Next's settings. Current builds (rushiranpise) show a first-run
# setup (skipped) and a Settings tab with sections; older ones (thedjchi) have a
# Settings entry on the top bar or in its menu.
shizuku_open_settings() {
    local serial="$1" pkg="$2" end xy
    end=$((SECONDS + UI_WAIT + 35))
    while ((SECONDS < end)); do
        if ui_dump "$serial"; then
            ui_has "any=$(ui_label "Start on boot")" && return 0
            ui_has "any=$(ui_label Startup)" && return 0
            if xy="$(ui_find "any=$(ui_exact Skip)")"; then
                ui_tap_xy "$serial" "$xy"
                continue
            fi
            if xy="$(ui_find "rid=$pkg:id/action_settings")" ||
                xy="$(ui_find "any=$(ui_label Settings)&!class=EditText")"; then
                ui_tap_xy "$serial" "$xy"
                continue
            fi
            if xy="$(ui_find "$UI_OVERFLOW")" || xy="$(ui_find "class=OverflowMenuButton")"; then
                ui_tap_xy "$serial" "$xy"
                ui_tap "$serial" "any=$(ui_label Settings)" 8 && continue
            fi
        fi
        sleep 1
    done
    return 1
}

# Start on boot, watchdog, TCP mode. "Auto-disable USB debugging" is left off: it
# would undo the rest. The battery prompt these switches can raise does not come up,
# because the app is taken off battery saving first.
shizuku_settings_screen() {
    local serial="$1" pkg="$2" label rc=0 sections=no
    front_app "$serial" "$pkg" || return 1
    shizuku_open_settings "$serial" "$pkg" || return 1
    if ! ui_has "any=$(ui_label "Start on boot")"; then
        sections=yes
        ui_tap "$serial" "any=$(ui_label Startup)" || return 1
        ui_wait "$serial" "any=$(ui_label "Start on boot")" || return 1
    fi
    for label in "Start on boot" Watchdog; do
        if ui_switch "$serial" "$(ui_label "$label")" on; then
            info "Shizuku-Next: $label is on"
        else
            warn "Shizuku-Next: could not switch on '$label'."
            rc=1
        fi
    done
    if [[ "$sections" == yes ]]; then
        press "$serial" KEYCODE_BACK
        ui_scroll_find "$serial" "any=$(ui_label "Wireless debugging")" || return 1
        ui_tap "$serial" "any=$(ui_label "Wireless debugging")" || return 1
    fi
    # Only offered where the phone supports it.
    if ui_scroll_find "$serial" "any=$(ui_label "TCP mode")"; then
        if ui_switch "$serial" "$(ui_label "TCP mode")" on; then
            info "Shizuku-Next: TCP mode is on"
        else
            warn "Shizuku-Next: could not switch on 'TCP mode'."
            rc=1
        fi
    fi
    press "$serial" KEYCODE_BACK
    [[ "$sections" == no ]] || press "$serial" KEYCODE_BACK
    return "$rc"
}

shizuku_settings() {
    try_step "$1" "Shizuku-Next > Settings: under Startup switch on Start on boot and Watchdog, under Wireless debugging switch on TCP mode (at boot, Android 10 or older needs a TV, root or an open ADB port)" \
        shizuku_settings_screen "$1" "$2"
}

# Droid-ify > Settings: updates by itself, syncing on every network, installing
# through Shizuku.
droidify_settings_screen() {
    local serial="$1" pkg="$2" rc=0
    front_app "$serial" "$pkg" || return 1
    ui_open_menu_item "$serial" Settings || return 1
    ui_scroll_find "$serial" "any=$(ui_label "Auto-update apps")" || return 1
    if ui_switch "$serial" "$(ui_label "Auto-update apps")" on; then
        info "Droid-ify: Auto-update apps is on"
    else
        MANUAL+=("$serial  Droid-ify > Settings: switch on Auto-update apps")
        rc=1
    fi
    if ui_choose "$serial" "Sync repositories automatically" "Always"; then
        info "Droid-ify: syncing repositories on every network"
    else
        MANUAL+=("$serial  Droid-ify > Settings > Sync repositories automatically: Always")
        rc=1
    fi
    if ui_choose "$serial" "Installer" "Shizuku/Sui installer" grant; then
        info "Droid-ify: installing through Shizuku"
    else
        MANUAL+=("$serial  Droid-ify > Settings > Installer: Shizuku/Sui installer (tap Allow all the time in the Shizuku box)")
        rc=1
    fi
    press "$serial" KEYCODE_BACK
    return "$rc"
}

droidify_settings() {
    local serial="$1" pkg="$2" before rc=0 all
    all="$serial  Droid-ify > Settings: switch on Auto-update apps; Sync repositories automatically: Always; Installer: Shizuku/Sui installer"
    if [[ "$UI_ON" != yes ]]; then
        MANUAL+=("$all")
        return 1
    fi
    before=${#MANUAL[@]}
    droidify_settings_screen "$serial" "$pkg" || rc=1
    # Nothing recorded means the settings screen was never reached.
    ((rc == 0 || ${#MANUAL[@]} > before)) || MANUAL+=("$all")
    return "$rc"
}

# Obtainium > Settings > Installation method: Shizuku. Older versions have a switch
# ("Use Shizuku or Sui to install ...") instead of that list.
obtainium_method() {   # choose Shizuku as the installation method and allow what asks
    local serial="$1" xy
    xy="$(ui_find "any=$(ui_label "Installation method")")" || return 1
    ui_tap_xy "$serial" "$xy"
    ui_tap "$serial" "any=$(ui_exact Shizuku)&!class=EditText" 10 || return 1
    ui_allow_wait "$serial" "${2:-6}" || true
    sleep 1
    ui_dump "$serial" || return 1
    ui_has "class=EditText&any=$(ui_exact Shizuku)"
}

obtainium_settings_screen() {
    local serial="$1" pkg="$2" xy
    front_app "$serial" "$pkg" || return 1
    ui_tap "$serial" "any=$(ui_label Settings)" 40 || return 1
    if ui_scroll_find "$serial" "any=$(ui_label "Installation method")"; then
        if ui_has "class=EditText&any=$(ui_exact Shizuku)"; then
            info "Obtainium: already installing through Shizuku"
        else
            obtainium_method "$serial" || return 1
        fi
        if [[ "$PRIV_MODE" != shizuku ]]; then
            ui_scroll_find "$serial" "any=$(ui_label "Privileged installer backend")" || return 1
            if ! ui_has "class=EditText&any=$(ui_exact "Dhizuku only")"; then
                xy="$(ui_find "any=$(ui_label "Privileged installer backend")")" || return 1
                ui_tap_xy "$serial" "$xy"
                ui_tap "$serial" "any=$(ui_exact "Dhizuku only")&!class=EditText" 10 || return 1
            fi
            # Choosing the method again makes Obtainium ask Dhizuku for permission now.
            ui_scroll_find "$serial" "any=$(ui_label "Installation method")" || return 1
            obtainium_method "$serial" 8 || return 1
            info "Obtainium: installing through Dhizuku"
        else
            info "Obtainium: installing through Shizuku"
        fi
    elif [[ "$PRIV_MODE" == shizuku ]] && ui_scroll_find "$serial" "any=^Use .*(Shizuku|Dhizuku).* to install"; then
        ui_switch "$serial" '^Use .*(Shizuku|Dhizuku).* to install' on || return 1
        ui_allow_wait "$serial" 6 || true
        info "Obtainium: installing through Shizuku"
    else
        return 1
    fi
    press "$serial" KEYCODE_BACK
}

obtainium_settings() {
    local text="Obtainium > Settings > Installation method: Shizuku (tap Allow all the time in the Shizuku box)"
    [[ "$PRIV_MODE" == shizuku ]] ||
        text="Obtainium > Settings: Installation method: Shizuku; Privileged installer backend: Dhizuku only; then pick the method again and tap Allow"
    try_step "$1" "$text" obtainium_settings_screen "$1" "$2"
}

# ----- TailSocks -------------------------------------------------------------
# tailsocks:// links open one of its settings pages with the row in view. They only
# open screens; the switches are then set the same way as everywhere else.
tailsocks_page() {   # tailsocks_page SERIAL PKG section/row LABEL
    local serial="$1" pkg="$2" out
    wake_phone "$serial"
    out="$(phone_sh "$serial" am start -a android.intent.action.VIEW -d "tailsocks://settings/$3" -p "$pkg")"
    [[ "$out" == *Error* || "$out" == *Exception* ]] && return 1
    ui_wait "$serial" "any=$(ui_label "$4")" 20
}

# Relay UDP port (the row that appears once "Act as a peer relay" is on): type the
# port. A port someone has set already is left alone.
tailsocks_relay_port() {
    local serial="$1" port="$PEER_RELAY_PORT" label="Relay UDP port" cur xy i
    ui_scroll_find "$serial" "any=$(ui_label "$label")" || return 1
    xy="$(ui_find "any=$(ui_label "$label")")" || return 1
    ui_tap_xy "$serial" "$xy"
    ui_wait "$serial" "class=EditText" 10 || return 1
    cur="$(ui_find "class=EditText" text)" || cur=""
    [[ "$cur" == "Any free port"* ]] && cur=""      # an empty field shows its hint
    if [[ "$cur" == "$port" ]]; then
        info "TailSocks: the relay port is already $port"
        press "$serial" KEYCODE_BACK
        return 0
    fi
    if [[ -n "$cur" && "$cur" != 0 ]]; then
        warn "TailSocks: the relay port is already set to $cur; left alone."
        press "$serial" KEYCODE_BACK
        return 1
    fi
    xy="$(ui_find "class=EditText")" || return 1
    ui_tap_xy "$serial" "$xy"
    type_text "$serial" "$port" || return 1
    sleep 1
    ui_dump "$serial" || return 1
    if [[ "$(ui_find "class=EditText" text)" != "$port" ]]; then
        press "$serial" KEYCODE_BACK
        return 1
    fi
    ui_tap "$serial" "any=$(ui_exact Save)" 8 || return 1
    for ((i = 0; i < 3; i++)); do
        ui_dump "$serial" || return 1
        ui_has "any=$(ui_exact Save)" || return 0       # the box closed
        sleep 1
    done
    return 1
}

# ----- TailSocks settings as a profile file ------------------------------------
# TailSocks can import a profile (Settings > Backup > Import a profile): a small JSON
# file whose "settings" are written into the open profile and "global" into the
# app-wide settings. Keys the file leaves out keep their value. Only the settings
# listed here are in the file: Run as exit node, the peer relay (switch and port),
# Enable Web UI (it keeps its default address) and Accept subnet routes. Nothing about
# the device name, and none of the exit node kill switch / lockdown settings.
TAILSOCKS_PROFILE_NAME="tailsocks-node-settings.json"
TAILSOCKS_PROFILE_DIR="/sdcard/Download"

tailsocks_profile_json() {
    cat <<EOF
{
  "settings": {
    "advertise_exit_node": true,
    "relay_server_enabled": true,
    "relay_server_port": "$PEER_RELAY_PORT",
    "enable_webui": true
  },
  "global": {
    "accept_routes": true,
    "auto_start": true
  }
}
EOF
}

# Put the file in the phone's Download folder, where the file chooser shows it.
tailsocks_profile_push() {
    local serial="$1" tmp out rc
    if [[ ! "$PEER_RELAY_PORT" =~ ^[0-9]{1,5}$ ]]; then
        warn "TailSocks: PEER_RELAY_PORT is not a port number ($PEER_RELAY_PORT)."
        return 1
    fi
    tmp="$(mktemp)" || return 1
    tailsocks_profile_json >"$tmp"
    out="$(limit 60 adb -s "$serial" push "$tmp" "$TAILSOCKS_PROFILE_DIR/$TAILSOCKS_PROFILE_NAME" 2>&1 </dev/null)"
    rc=$?
    rm -f "$tmp"
    if ((rc != 0)); then
        warn "TailSocks: could not copy the profile to the phone: ${out##*$'\n'}"
        return 1
    fi
    # Older Androids list a file in the chooser only once the media scanner has seen it.
    phone "$serial" shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE \
        -d "file://$TAILSOCKS_PROFILE_DIR/$TAILSOCKS_PROFILE_NAME" >/dev/null 2>&1 || true
    return 0
}

tailsocks_profile_remove() {
    phone "$1" shell rm -f "$TAILSOCKS_PROFILE_DIR/$TAILSOCKS_PROFILE_NAME" >/dev/null 2>&1 || true
}

# In the file chooser that "Import a profile" opens (the system's, another maker's, or
# TailSocks' own browser where the phone has none), pick the profile file. The chooser
# is steered by its labels: the file's name if it is on screen, else the Downloads
# place (through the menu button that lists the places), else the search.
tailsocks_pick_file() {
    local serial="$1" name="$2" re xy tries downloads=0 roots=0 search=0
    local chooser='pkg=(documentsui|files|filemanager|fileexplorer|myfiles|filebrowser)'
    re="$(ui_label "$name")"
    for ((tries = 0; tries < 10; tries++)); do
        ui_dump "$serial" || { sleep 1; continue; }
        if xy="$(ui_find "any=$re&!class=EditText")"; then
            ui_tap_xy "$serial" "$xy"
            return 0
        fi
        if ui_has "$chooser"; then
            if ((!downloads)) && xy="$(ui_find "any=^Downloads?$")"; then
                downloads=1
                ui_tap_xy "$serial" "$xy"
                continue
            fi
            if ((!roots)) && xy="$(ui_find "any=^(show roots|open navigation drawer|open drawer|show drawer)$&!class=EditText")"; then
                roots=1
                ui_tap_xy "$serial" "$xy"
                continue
            fi
            if ((downloads || roots)) && ui_scroll_find "$serial" "any=$re&!class=EditText"; then
                continue
            fi
            if ((!search)) && { xy="$(ui_find "any=^search( |$)&!class=EditText")" ||
                xy="$(ui_find "rid=:id/(option_menu_search|action_menu_search|search_button)\$")"; }; then
                search=1
                ui_tap_xy "$serial" "$xy"
                ui_wait "$serial" "class=EditText" 6 || continue
                xy="$(ui_find "class=EditText")" && ui_tap_xy "$serial" "$xy"
                type_text "$serial" "$name" || true
                press "$serial" KEYCODE_ENTER
                sleep 2
                continue
            fi
        else
            # TailSocks' own browser opens in Downloads; the page may be long.
            ui_scroll_find "$serial" "any=$re&!class=EditText" && continue
        fi
        sleep 1
    done
    return 1
}

# Import the profile through TailSocks' own screens, then restart TailSocks once so the
# running service reads it. The import only writes the saved settings.
tailsocks_profile_import() {
    local serial="$1" pkg="$2" label
    label="$(ui_label "Import a profile")"
    tailsocks_page "$serial" "$pkg" backup/profile_import "Import a profile" || return 1
    ui_tap "$serial" "any=$label" 8 || return 1
    if ! tailsocks_pick_file "$serial" "$TAILSOCKS_PROFILE_NAME"; then
        press "$serial" KEYCODE_BACK
        return 1
    fi
    ui_wait "$serial" "any=$label" 15 || return 1
    sleep 3        # the app writes the settings in the background
    phone "$serial" shell am force-stop "$pkg" >/dev/null 2>&1
    sleep 2
    front_app "$serial" "$pkg" || return 1
    return 0
}

tailsocks_settings_screen() {
    local serial="$1" pkg="$2" rc=0
    if tailsocks_page "$serial" "$pkg" account/accept_routes "Accept subnet routes" &&
        ui_switch "$serial" "$(ui_label "Accept subnet routes")" on; then
        info "TailSocks: Accept subnet routes is on"
    else
        MANUAL+=("$serial  TailSocks > Settings > Account: switch on Accept subnet routes")
        rc=1
    fi
    if ui_switch "$serial" "$(ui_label "Run as exit node")" on; then
        info "TailSocks: Run as exit node is on"
    else
        MANUAL+=("$serial  TailSocks > Settings > Account: switch on Run as exit node")
        rc=1
    fi
    if ui_switch "$serial" "$(ui_label "Act as a peer relay")" on; then
        info "TailSocks: Act as a peer relay is on"
        if tailsocks_relay_port "$serial"; then
            info "TailSocks: relay UDP port is $PEER_RELAY_PORT"
        else
            MANUAL+=("$serial  TailSocks > Settings > Account > Relay UDP port: $PEER_RELAY_PORT")
            rc=1
        fi
    else
        MANUAL+=("$serial  TailSocks > Settings > Account: switch on Act as a peer relay, then set Relay UDP port to $PEER_RELAY_PORT")
        rc=1
    fi
    press "$serial" KEYCODE_BACK
    if tailsocks_page "$serial" "$pkg" sharing/web_ui "Enable Web UI" &&
        ui_switch "$serial" "$(ui_label "Enable Web UI")" on; then
        info "TailSocks: Enable Web UI is on"
    else
        MANUAL+=("$serial  TailSocks > Settings > Sharing: switch on Enable Web UI")
        rc=1
    fi
    press "$serial" KEYCODE_BACK
    if tailsocks_page "$serial" "$pkg" background/autostart "Auto-start on Boot" &&
        ui_switch "$serial" "$(ui_label "Auto-start on Boot")" on; then
        info "TailSocks: Auto-start on Boot is on"
    else
        MANUAL+=("$serial  TailSocks > Settings > Background: switch on Auto-start on Boot")
        rc=1
    fi
    press "$serial" KEYCODE_BACK
    press "$serial" KEYCODE_BACK
    return "$rc"
}

# You sign in and finish TailSocks' first-start setup on the phone, then say so.
# y = configure it, n = leave its settings to you and carry on, a = abort.
tailsocks_wait_for_user() {
    local serial="$1" pkg="$2" answer
    step "Set up TailSocks on $serial"
    front_app "$serial" "$pkg" || warn "Could not open TailSocks; open it yourself."
    info "On that phone: sign in to your Tailscale account in TailSocks and go through its"
    info "first-start setup, until you are at its main screen."
    while true; do
        ask answer "Done? y = continue (the script sets the rest), n = skip the automatic settings and carry on, a = abort"
        case "${answer,,}" in
            y | yes) return 0 ;;
            n | no) return 1 ;;
            a | abort)
                warn "Aborted."
                exit 1
                ;;
            *) warn "Answer y, n or a." ;;
        esac
    done
}

# Sets TAILSOCKS_NOTE for the summary. The settings go in as a profile file (see
# tailsocks_profile_json); the switches are then read back from TailSocks' own
# screens, and any that is not on is switched on by hand-steps as before.
tailsocks_settings() {
    local serial="$1" pkg="$2" by_hand imported=no pushed=no
    by_hand="$serial  TailSocks > Settings: switch on Accept subnet routes, Run as exit node, Act as a peer relay (Relay UDP port $PEER_RELAY_PORT), Enable Web UI (Sharing) and Auto-start on Boot"
    TAILSOCKS_NOTE="settings left to you"
    tailsocks_wait_for_user "$serial" "$pkg" || { MANUAL+=("$by_hand"); return 1; }
    if tailsocks_profile_push "$serial"; then
        pushed=yes
    elif [[ "$UI_ON" != yes ]]; then
        MANUAL+=("$by_hand")
        return 1
    fi
    if [[ "$pushed" == yes && "$UI_ON" != yes ]]; then
        MANUAL+=("$serial  TailSocks > Settings > Backup > Import a profile: choose $TAILSOCKS_PROFILE_NAME in Downloads on the phone (it holds Accept subnet routes, Run as exit node, the peer relay on port $PEER_RELAY_PORT, Enable Web UI and Auto-start on Boot), then restart TailSocks")
        TAILSOCKS_NOTE="profile file copied to the phone, import left to you"
        return 1
    fi
    if [[ "$pushed" == yes ]] && tailsocks_profile_import "$serial" "$pkg"; then
        imported=yes
        info "TailSocks: profile imported ($TAILSOCKS_PROFILE_NAME); TailSocks restarted"
    else
        warn "TailSocks: could not import the profile through the screens; setting the switches directly."
    fi
    if tailsocks_settings_screen "$serial" "$pkg"; then
        tailsocks_profile_remove "$serial"
        if [[ "$imported" == yes ]]; then
            TAILSOCKS_NOTE="configured (profile imported)"
        else
            TAILSOCKS_NOTE="configured"
        fi
    else
        if [[ "$pushed" == yes ]]; then
            MANUAL+=("$serial  The profile file $TAILSOCKS_PROFILE_NAME is still in Downloads on the phone: TailSocks > Settings > Backup > Import a profile")
        fi
        TAILSOCKS_NOTE="partly configured"
        return 1
    fi
}

# ----- Shizuku-Next ----------------------------------------------------------
# The package of an app: its usual id if that is installed, else whatever installed
# package matches the app's name (another build of it).
app_package() {
    local serial="$1" role="$2" packages
    packages="$(phone_sh "$serial" pm list packages)"
    if grep -qx "package:${ROLE_PKG[$role]}" <<<"$packages"; then
        echo "${ROLE_PKG[$role]}"
    else
        sed -n 's/^package://p' <<<"$packages" | grep -Ei "${ROLE_PKG_RE[$role]}" | head -n1
    fi
}

shizuku_running() {
    phone_sh "$1" "ps -A 2>/dev/null || ps" | grep -q shizuku_server
}

# Run Shizuku's own start script over ADB. It exists once the app has been opened.
start_shizuku() {
    local serial="$1" pkg="$2" script apk dir abi i
    shizuku_running "$serial" && return 0
    script="/sdcard/Android/data/$pkg/start.sh"
    if phone "$serial" shell "test -f $script"; then
        phone_sh "$serial" "sh $script" >/dev/null
    else
        # Newer builds ship the starter as a library inside the app.
        apk="$(phone_sh "$serial" pm path "$pkg" | sed -n 's/^package://p' | head -n1)"
        dir="${apk%/*}/lib"
        for abi in arm64 arm x86_64 x86; do
            if phone "$serial" shell "test -f $dir/$abi/libshizuku.so"; then
                phone_sh "$serial" "$dir/$abi/libshizuku.so" >/dev/null
                break
            fi
        done
    fi
    for ((i = 0; i < 10; i++)); do
        shizuku_running "$serial" && return 0
        sleep 1
    done
    return 1
}

# Permissions it needs for starting itself, then start it now. Sets SHIZUKU_RESULT.
setup_shizuku() {
    local serial="$1" pkg sdk out
    SHIZUKU_RESULT=""
    SHIZUKU_PKG_NOW=""
    pkg="$(app_package "$serial" shizuku)"
    SHIZUKU_PKG_NOW="$pkg"
    if [[ -z "$pkg" ]]; then
        SHIZUKU_RESULT="not installed"
        return 1
    fi
    info "Giving $pkg its permissions"
    sdk="$(phone_sh "$serial" getprop ro.build.version.sdk)"
    # Lets it switch Wireless debugging on at boot.
    out="$(phone_sh "$serial" pm grant "$pkg" android.permission.WRITE_SECURE_SETTINGS)"
    if [[ -n "$out" ]]; then
        warn "WRITE_SECURE_SETTINGS: ${out##*$'\n'}"
        warn "Some makers need 'USB debugging (Security settings)' switched on first."
        SHIZUKU_RESULT="permission refused"
    fi
    if [[ "$sdk" =~ ^[0-9]+$ ]] && ((sdk >= 33)); then
        phone "$serial" shell pm grant "$pkg" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1
    fi
    # The receiver its "Start on boot" setting switches on (off until then).
    if [[ "$pkg" == "$SHIZUKU_PKG" ]]; then
        out="$(phone_sh "$serial" pm enable "$pkg/$SHIZUKU_BOOT_RECEIVER")"
        [[ "$out" == *enabled* ]] && info "Enabled its boot receiver."
    fi
    # Not restricted by battery saving.
    allow_background "$serial" "$pkg"

    info "Opening Shizuku-Next once, then starting it"
    launch_app "$serial" "$pkg"
    sleep 4
    press "$serial" KEYCODE_BACK
    if start_shizuku "$serial" "$pkg"; then
        info "Shizuku is running."
        SHIZUKU_RESULT="${SHIZUKU_RESULT:-running}"
    else
        warn "Shizuku did not start. Open it and use its 'Start via Wireless debugging' option."
        SHIZUKU_RESULT="${SHIZUKU_RESULT:-not started}"
        return 1
    fi
}

# ----- Device Owner (Dhizuku API) --------------------------------------------
# Android 9 only (or --privilege): who lets Obtainium install silently. Droid-ify has no
# Dhizuku support, so Shizuku-Next is set up either way. Sets PRIV_MODE.
privilege_choice() {
    local serial="$1" sdk choice
    PRIV_MODE=shizuku
    [[ "$PRIVILEGE_MODE" == shizuku ]] && return 0
    if [[ " ${ROUTE_ROLES[$ROUTE]} " != *" obtainium "* ]]; then
        [[ "$PRIVILEGE_MODE" == ask ]] ||
            info "--privilege $PRIVILEGE_MODE ignored: this route has no Obtainium, the only app here that can use it."
        return 0
    fi
    has_role_failed obtainium && return 0
    if [[ "$PRIVILEGE_MODE" != ask ]]; then
        choice="$PRIVILEGE_MODE"
    else
        sdk="$(phone_sh "$serial" getprop ro.build.version.sdk)"
        [[ "$sdk" == 28 ]] || return 0
        step "Silent installs on $serial (Android 9)"
        info "How should Obtainium install updates without asking?"
        info "  1) Shizuku-Next, as on other phones (has to be running, so it must start after a restart)"
        info "  2) Dhizuku app as Device Owner (keeps working after a restart)"
        info "  3) Shizuku-Next itself as Device Owner, through its Dhizuku mode (keeps working after a restart)"
        info "Droid-ify cannot use Dhizuku and stays on Shizuku."
        while true; do
            ask choice "1, 2 or 3" 1
            case "$choice" in
                1 | shizuku) choice=shizuku ;;
                2 | dhizuku) choice=dhizuku ;;
                3 | owner) choice=owner ;;
                *) warn "Pick 1, 2 or 3."; continue ;;
            esac
            break
        done
    fi
    [[ "$choice" == shizuku ]] && return 0
    if set_device_owner "$serial" "$choice"; then
        PRIV_MODE="$choice"
    else
        warn "Obtainium will use Shizuku on this phone."
    fi
}

# Makes the chosen app the Device Owner over adb. Android refuses while the phone has
# accounts or other users; the person can remove them and try again.
set_device_owner() {
    local serial="$1" mode="$2" pkg component out apk abis name
    if [[ "$mode" == dhizuku ]]; then
        name="Dhizuku"
        pkg="$(app_package "$serial" dhizuku)"
        if [[ -z "$pkg" ]]; then
            abis="$(phone_sh "$serial" getprop ro.product.cpu.abilist)"
            if ! apk="$(pick_apk dhizuku "$abis")"; then
                warn "No Dhizuku APK in $APK_DIR (github.com/iamr0s/Dhizuku). Add it and run again."
                return 1
            fi
            info "Installing Dhizuku ($(basename "$apk"))"
            out="$(phone "$serial" install -r "$apk" 2>&1)"
            [[ "$out" == *Success* ]] || { warn "Dhizuku: ${out##*$'\n'}"; return 1; }
            pkg="$DHIZUKU_PKG"
        fi
        component="$pkg/$DHIZUKU_ADMIN_RECEIVER"
    else
        name="Shizuku-Next"
        pkg="$(app_package "$serial" shizuku)"
        [[ -n "$pkg" ]] || { warn "Shizuku-Next is not installed."; return 1; }
        component="$pkg/$SHIZUKU_ADMIN_RECEIVER"
    fi

    if phone_sh "$serial" dumpsys device_policy | grep -A3 -i 'device owner' | grep -q "$pkg"; then
        info "$name is already the Device Owner."
    else
        warn "$name becomes the Device Owner of this phone: it, and every app you allow, can manage"
        warn "the phone. Work profiles and second users are not possible meanwhile, backup may be"
        warn "switched off, and the app cannot be uninstalled until you remove the owner inside it."
        confirm "Make $name the Device Owner?" n || return 1
        while true; do
            out="$(phone_sh "$serial" dpm set-device-owner "$component")"
            [[ "$out" == *Success* ]] && break
            warn "Android said: ${out##*$'\n'}"
            warn "If it mentions accounts or users: remove them on the phone (Settings > Accounts / Users),"
            warn "and add them back afterwards."
            [[ "$mode" == owner ]] &&
                warn "Or use Shizuku-Next > Dhizuku > 'Activate now' later, after Shizuku has started."
            confirm "Try again?" n || return 1
        done
        info "$name is now the Device Owner."
    fi
    if [[ "$mode" == dhizuku ]]; then
        launch_app "$serial" "$pkg"     # its first run finishes the activation
        sleep 2
        allow_background "$serial" "$pkg"
        press "$serial" KEYCODE_BACK
    fi
}

# Shizuku-Next starts itself at boot only on Android 11+, Android TV, root or an
# open ADB port (its own source says so). On the others: Android 10 or older, no TV, no su.
shizuku_boot_needed() {
    local serial="$1" sdk
    sdk="$(phone_sh "$serial" getprop ro.build.version.sdk)"
    [[ "$sdk" =~ ^[0-9]+$ ]] && ((sdk < 30)) || return 1
    if phone_sh "$serial" pm list features | grep -q 'android.software.leanback'; then return 1; fi
    [[ -z "$(phone_sh "$serial" "command -v su")" ]]
}

# Decide whether this phone gets the Termux boot script that starts Shizuku-Next
# through adb. Sets SHIZUKU_BOOT_NOW and the port Termux should connect to.
shizuku_boot_choice() {
    local serial="$1" persist live
    SHIZUKU_BOOT_NOW=no
    [[ "$SHIZUKU_BOOT_MODE" == no ]] && return 0
    has_role_failed shizuku && return 0
    shizuku_boot_needed "$serial" || return 0
    persist="$(phone_sh "$serial" getprop persist.adb.tcp.port)"
    live="$(phone_sh "$serial" getprop service.adb.tcp.port)"
    SHIZUKU_BOOT_PORT=5555
    [[ "$persist" =~ ^[1-9][0-9]*$ ]] && SHIZUKU_BOOT_PORT="$persist"
    [[ -z "$persist" && "$live" =~ ^[1-9][0-9]*$ ]] && SHIZUKU_BOOT_PORT="$live"
    step "Shizuku-Next at boot on $serial"
    info "This phone is Android 10 or older, not a TV and not rooted. Older Shizuku-Next builds cannot start"
    info "at boot here (current ones can, if the ADB port is still open). Termux can do it instead, with adb."
    if [[ "$persist" =~ ^[1-9][0-9]*$ ]]; then
        info "ADB over network is kept on port $persist across restarts on this phone, so that should work."
    else
        warn "This phone does not keep ADB over network across restarts (persist.adb.tcp.port is empty)."
        warn "It only works if the phone turns the port on at boot by itself; otherwise run reg again after a restart."
    fi
    if [[ "$SHIZUKU_BOOT_MODE" == yes ]]; then
        SHIZUKU_BOOT_NOW=yes
    elif confirm "Set up the Termux boot script for Shizuku-Next?" "$([[ "$persist" =~ ^[1-9] ]] && echo y || echo n)"; then
        SHIZUKU_BOOT_NOW=yes
    fi
    return 0
}

start_termux_setup() {
    local serial="$1"
    info "Opening Termux"
    wake_phone "$serial"
    launch_app "$serial" "$TERMUX_PKG" || return 1
    wait_for_focus "$serial" "$TERMUX_PKG" || warn "Termux does not seem to be in front."
    info "Waiting $SETTLE_WAIT seconds for Termux to unpack itself"
    sleep "$SETTLE_WAIT"

    local command_1="curl -fsSLO $INSTALL_URL" command_2="bash install.sh"
    if [[ "$SHIZUKU_BOOT_NOW" == yes ]]; then
        command_2="SHIZUKU_BOOT=yes SHIZUKU_ADB_PORT=$SHIZUKU_BOOT_PORT bash install.sh"
    fi
    if [[ "$NO_TYPE" == yes ]]; then
        info "Run in Termux:  $command_1"
        info "                $command_2"
        return 0
    fi
    wake_phone "$serial"
    info "Typing the install command"
    type_text "$serial" "$command_1" && press "$serial" KEYCODE_ENTER || return 1
    sleep "$CURL_WAIT"
    type_text "$serial" "$command_2" && press "$serial" KEYCODE_ENTER || return 1
}

# What the app screens were able to do, for the result line.
app_note() {   # app_note NAME STATUS
    NOTES+=("$1 $2")
}

notes_text() {
    local n out=""
    for n in "${NOTES[@]+"${NOTES[@]}"}"; do out+="${out:+; }$n"; done
    printf '%s' "$out"
}

# The result line of a phone that is done.
result_ok() {
    local text
    text="$(notes_text)"
    RESULTS+=("$1  ok${text:+; $text}${INSTALL_FAILED[*]+; not installed: ${INSTALL_FAILED[*]}}")
}

install_one() {
    local target="$1" model role pkg before
    NOTES=()
    TAILSOCKS_NOTE=""
    model="$(phone_sh "$target" getprop ro.product.model)"
    step "Installing on $target ${model:+($model)}"
    info "Keep the device unlocked and leave it alone until this finishes."
    wake_phone "$target"
    keep_authorization "$target"

    install_apks "$target"
    for role in ${ROUTE_REQUIRED[$ROUTE]}; do
        if has_role_failed "$role"; then
            RESULTS+=("$target  ${ROLE_NAME[$role]} not installed; nothing else done")
            return 1
        fi
    done

    # Apps that update or run by themselves must not be held back by battery saving.
    for role in droidify obtainium tailsocks; do
        [[ " ${ROUTE_ROLES[$ROUTE]} " == *" $role "* ]] || continue
        has_role_failed "$role" && continue
        pkg="$(app_package "$target" "$role")"
        [[ -n "$pkg" ]] && allow_background "$target" "$pkg"
    done
    ui_prepare "$target"
    privilege_choice "$target"

    if [[ "$ROUTE" == termux ]]; then
        has_role_failed boot || open_boot_once "$target"
    fi

    # Shizuku first: Droid-ify and Obtainium need it running to install through it.
    if ! has_role_failed shizuku; then
        setup_shizuku "$target" || true
        app_note Shizuku "${SHIZUKU_RESULT:-unknown}"
        if [[ -n "$SHIZUKU_PKG_NOW" ]]; then
            if shizuku_settings "$target" "$SHIZUKU_PKG_NOW"; then
                app_note Shizuku-Next "settings on"
            else
                app_note Shizuku-Next "settings by hand"
            fi
        fi
    fi
    if ! has_role_failed droidify; then
        pkg="$(app_package "$target" droidify)"
        if droidify_settings "$target" "${pkg:-${ROLE_PKG[droidify]}}"; then
            app_note Droid-ify "set up"
        else
            app_note Droid-ify "settings by hand"
        fi
    fi

    if [[ "$ROUTE" == tailsocks ]]; then
        if [[ " ${ROUTE_ROLES[tailsocks]} " == *" obtainium "* ]] && ! has_role_failed obtainium; then
            pkg="$(app_package "$target" obtainium)"
            if obtainium_settings "$target" "${pkg:-${ROLE_PKG[obtainium]}}"; then
                app_note Obtainium "set up ($([[ "$PRIV_MODE" == shizuku ]] && echo Shizuku || echo Dhizuku))"
            else
                app_note Obtainium "settings by hand"
                [[ "$PRIV_MODE" == shizuku ]] || app_note "Device Owner" "set"
            fi
        fi
        pkg="$(app_package "$target" tailsocks)"
        tailsocks_settings "$target" "${pkg:-${ROLE_PKG[tailsocks]}}" || true
        app_note TailSocks "$TAILSOCKS_NOTE"
        result_ok "$target"
        return 0
    fi

    shizuku_boot_choice "$target"
    [[ "$SHIZUKU_BOOT_NOW" == yes ]] && app_note "Termux" "starts Shizuku-Next at boot (allow the adb box on the phone)"
    if start_termux_setup "$target"; then
        result_ok "$target"
    else
        RESULTS+=("$target  apps installed, but typing the command failed")
        return 1
    fi
}

install_all() {
    local t
    for t in "${READY[@]+"${READY[@]}"}"; do
        install_one "$t" || true
    done
}

summary() {
    step "Summary"
    local result problems=0 line
    for result in "${RESULTS[@]+"${RESULTS[@]}"}"; do
        info "$result"
        [[ "$result" == *"  ok"* ]] || problems=1
    done
    if ((${#MANUAL[@]})); then
        echo
        warn "Left for you, by hand on the phone:"
        for line in "${MANUAL[@]}"; do info "  $line"; done
    fi
    echo
    if [[ "$ROUTE" == termux ]]; then
        info "On each phone, Termux is now running install.sh. It still needs you for:"
        info "  - the storage permission prompt"
        info "  - signing in to Tailscale (a link and a QR code are shown)"
        info "The SSH password is set to \"localhost\". Change it afterwards: fleet-password-change.py."
    else
        info "TailSocks is signed in and set up on each phone you answered y for."
        info "Finish in the Tailscale admin console (https://login.tailscale.com/admin):"
        info "  - Machines > the phone > Edit route settings > allow 'Use as exit node'"
        info "  - Access controls: a grant for the peer relay (tailscale.com/cap/relay), see the README"
    fi
    info "Add more phones later with: reg"
    return "$problems"
}

# ----- main ------------------------------------------------------------------
# ----- removing -----------------------------------------------------------------
join_list() {
    local out="" x
    for x in "$@"; do out+="${out:+, }$x"; done
    printf '%s' "${out:-nothing}"
}

uninstall_one() {
    local target="$1" role pkg out i msg roles=() removed=() absent=() failed=() model
    model="$(phone_sh "$target" getprop ro.product.model)"
    step "Removing apps from $target ${model:+($model)}"
    wake_phone "$target"
    read -ra roles <<<"${ROUTE_ROLES[$ROUTE]}"
    # Dhizuku is only there where it was chosen.
    [[ "$ROUTE" == termux || -z "$(app_package "$target" dhizuku)" ]] || roles+=(dhizuku)
    for ((i = ${#roles[@]} - 1; i >= 0; i--)); do
        role="${roles[i]}"
        pkg="$(app_package "$target" "$role")"
        if [[ -z "$pkg" ]]; then
            absent+=("${ROLE_NAME[$role]}")
            continue
        fi
        out="$(limit 60 adb -s "$target" uninstall "$pkg" 2>&1 </dev/null | tr -d '\r')"
        if [[ "$out" == *Success* ]]; then
            info "Removed ${ROLE_NAME[$role]} ($pkg)"
            removed+=("${ROLE_NAME[$role]}")
        else
            msg="${out##*$'\n'}"
            warn "${ROLE_NAME[$role]} ($pkg) was not removed: ${msg:-no answer}"
            if [[ "$out" == *DEVICE_POLICY* ]]; then
                warn "It is the Device Owner. Open ${ROLE_NAME[$role]} on the phone, remove the owner there"
                warn "(Shizuku-Next: Dhizuku > Uninstall), then run the uninstall again."
            fi
            failed+=("${ROLE_NAME[$role]} (${msg:-no answer})")
        fi
    done
    RESULTS+=("$target  removed: $(join_list "${removed[@]+"${removed[@]}"}")${absent[*]:+; not installed: $(join_list "${absent[@]}")}${failed[*]:+; FAILED: $(join_list "${failed[@]}")}")
    ((${#failed[@]} == 0))
}

# One typed "yes" for all phones; anything else cancels.
confirm_uninstall() {
    local role names="" answer
    for role in ${ROUTE_ROLES[$ROUTE]}; do names+="${names:+, }${ROLE_NAME[$role]}"; done
    step "About to remove: $names"
    info "From ${#READY[@]} phone(s): ${READY[*]}"
    if [[ " ${ROUTE_ROLES[$ROUTE]} " == *" termux "* ]]; then
        warn "Removing Termux deletes everything in it: its files, SSH keys and the Tailscale sign-in."
        warn "The phone stays listed in the Tailscale admin console until you remove it there."
    fi
    ask answer "Type yes to remove them, anything else cancels"
    [[ "${answer,,}" == yes ]]
}

uninstall_all() {
    local t
    if ((${#READY[@]} == 0)); then
        warn "No phone is ready."
        return 0
    fi
    if ! confirm_uninstall; then
        info "Cancelled; nothing was removed."
        return 0
    fi
    for t in "${READY[@]}"; do
        uninstall_one "$t" || true
    done
}

summary_uninstall() {
    step "Summary"
    local result
    for result in "${RESULTS[@]+"${RESULTS[@]}"}"; do info "$result"; done
    echo
    info "Phones that had Tailscale in Termux or TailSocks are still listed in the admin console:"
    info "  https://login.tailscale.com/admin/machines  (remove them there)"
    info "Developer options on the phones (Wireless debugging, ADB over network) were left as they are."
    local result_failed=0
    for result in "${RESULTS[@]+"${RESULTS[@]}"}"; do [[ "$result" == *FAILED* ]] && result_failed=1; done
    return "$result_failed"
}

usage() {
    cat <<'EOF'
usage: bash remote-install.sh [options]
       reg [options]                 (after the first run)

  --scan            scan the network for ADB ports even if phones were found
  --target IP[:PORT]  use this device instead of searching (repeatable; port 5555 if left out)
  --no-type         do not type the install command, print it instead (Termux route)
  --no-ui           do not change settings inside the apps; list them for you instead
  --shizuku-boot    on phones that cannot start Shizuku-Next at boot by itself, set up the
                    Termux boot script for it without asking (Termux route)
  --no-shizuku-boot never offer that boot script
  --privilege MODE  how apps install silently: shizuku (Shizuku-Next, the default), dhizuku
                    (the separate Dhizuku app as Device Owner) or owner (Shizuku-Next as Device
                    Owner, through its Dhizuku mode). Default: ask on Android 9.
                    Only Obtainium can use dhizuku/owner (TailSocks route).
  --uninstall       remove the route's apps from the phones you pick (asks for "yes");
                    with reg:  reg --uninstall
  --uninstall-reg   remove the reg command from your shells
  -h, --help        this text
EOF
}

main() {
    while (($#)); do
        case "$1" in
            --reg) REG_MODE=yes ;;
            --scan) FORCE_SCAN=yes ;;
            --no-type) NO_TYPE=yes ;;
            --no-ui) NO_UI=yes ;;
            --shizuku-boot) SHIZUKU_BOOT_MODE=yes ;;
            --no-shizuku-boot) SHIZUKU_BOOT_MODE=no ;;
            --privilege)
                shift
                case "${1:-}" in
                    ask | shizuku | dhizuku | owner) PRIVILEGE_MODE="$1" ;;
                    *) die "--privilege needs one of: ask, shizuku, dhizuku, owner" ;;
                esac
                ;;
            --uninstall | uninstall) UNINSTALL=yes ;;
            --target)
                shift
                [[ "${1:-}" =~ ^[0-9.]+(:[0-9]+)?$ ]] || die "--target needs IP or IP:PORT"
                MANUAL_TARGETS+=("$1$([[ "$1" == *:* ]] || echo :5555)")
                ;;
            --uninstall-reg) uninstall_reg; exit 0 ;;
            -h | --help) usage; exit 0 ;;
            *) usage >&2; exit 2 ;;
        esac
        shift
    done
    trap 'echo; warn "Interrupted."; exit 130' INT
    trap '[[ -z "$UI_TMP" ]] || rm -rf "$UI_TMP"' EXIT

    load_config || true
    if [[ "$UNINSTALL" == yes ]]; then
        if [[ "$REG_MODE" == yes ]]; then
            load_config || die "Nothing saved yet. Run: bash remote-install.sh --uninstall"
            have adb || die "adb is not installed. Run: bash remote-install.sh"
        else
            choose_distro
            install_deps
        fi
        choose_route
        choose_targets
        pair_all
        uninstall_all
        summary_uninstall
        exit
    fi
    if [[ "$REG_MODE" == yes ]]; then
        load_config || die "Nothing saved yet. Run: bash remote-install.sh"
        have adb || die "adb is not installed. Run: bash remote-install.sh"
        [[ -d "$APK_DIR" ]] || die "APK folder $APK_DIR is gone. Run: bash remote-install.sh"
        choose_route
        scan_apks "$APK_DIR"
        local role
        for role in ${ROUTE_REQUIRED[$ROUTE]}; do
            [[ -n "${APK_FILES[$role]:-}" ]] || die "No ${ROLE_NAME[$role]} APK in $APK_DIR. Run: bash remote-install.sh"
        done
        save_config
    else
        choose_distro
        install_deps
        choose_route
        choose_apk_dir
        save_config
        save_script
        install_reg
    fi

    choose_targets
    pair_all
    install_all
    summary
}

# ##### TailSocks only (replaces some of the functions above) ##############
ROUTE=tailsocks
PKG=""
SERIAL_NOW=""                # phone whose temporary changes still need undoing
OLD_TIMEOUT=""
LOCALE_FORCED=no
LOGIN_LINKS=()

# ----- dependencies ----------------------------------------------------------
check_deps() {
    step "Checking dependencies"
    local c missing=()
    for c in adb curl awk sed grep find sort mktemp; do
        have "$c" || missing+=("$c")
    done
    have ip || have ifconfig || missing+=("ip")
    have nmap || missing+=("nmap")
    if ((${#missing[@]})); then
        info "Missing: ${missing[*]}"
        case "$DISTRO" in
            termux) pkg install -y android-tools curl gawk sed grep findutils coreutils iproute2 nmap ;;
            debian | ubuntu)
                as_root apt-get update || warn "apt-get update failed; trying anyway."
                as_root apt-get install -y adb curl gawk sed grep findutils coreutils iproute2 nmap ;;
            "") die "Unknown system. Install these yourself: ${missing[*]}" ;;
            *) install_packages ;;
        esac
    fi
    for c in adb awk sed grep find mktemp; do
        have "$c" || die "$c is still missing."
    done
    # Debian's older adb has no "pair", which Android 11+ Wireless debugging needs.
    if ! adb help 2>&1 | grep -qE '^[[:space:]]*pair[[:space:]]'; then
        warn "This adb cannot pair (too old). Only already-authorized devices and port 5555 will work."
        warn "Use a newer platform-tools (Debian: trixie or backports) for Wireless debugging."
    fi
    [[ "$DISTRO" != termux ]] || { have termux-wake-lock && termux-wake-lock; }
}

# ----- APK folder ------------------------------------------------------------
find_apk_dir() {
    local input="$1" dir
    step "Where is the TailSocks APK?"
    info "Any .apk with tailsocks or tailscaled in its name (any case), in this folder or below."
    [[ "$DISTRO" != termux ]] || enable_termux_storage
    while true; do
        [[ -n "$input" ]] || ask input "Folder" "$PWD"
        dir="$(resolve_path "$input")"
        input=""
        [[ -d "$dir" ]] || { warn "No such folder: $dir"; continue; }
        scan_apks "$dir"
        [[ -n "${APK_FILES[tailsocks]:-}" ]] && break
        warn "No TailSocks APK in $dir"
    done
    APK_DIR="$dir"
    info "Using $APK_DIR"
}

# ----- the profile -----------------------------------------------------------
# "Start from the saved network map" (netmap_cache) is not importable; it is
# checked on screen below.
tailsocks_profile_json() {
    cat <<EOF
{
  "settings": {
    "exit_node_allow_lan": true,
    "advertise_exit_node": true,
    "honest_hostinfo": true,
    "relay_server_enabled": true,
    "relay_server_port": "$PEER_RELAY_PORT",
    "enable_webui": true
  },
  "global": {
    "tun_mode_enabled": true,
    "exit_node_auto_direct": true,
    "accept_routes": true,
    "dns_rescue": true,
    "hide_from_recents": true,
    "auto_start": true,
    "auto_reconnect": true,
    "service_watchdog": true,
    "force_bg": true,
    "cp_byedpi_enabled": true,
    "cp_byedpi_ipv6_disabled": true,
    "sleep_wakeups": false
  }
}
EOF
}

# page/row|label  (checked after the import; switched on if off)
CHECKS=(
    "account/honest_hostinfo|Report the real OS"
    "account/exit_node_lan|Allow LAN access"
    "account/exit_guard_auto|Go direct by itself when the exit node is offline"
    "account/accept_routes|Accept subnet routes"
    "account/advertise_exit_node|Run as exit node"
    "account/relay|Act as a peer relay"
    "bypass/netmap_cache|Start from the saved network map"
    "bypass/byedpi_ipv6|IPv4 only"
    "dns/dns_rescue|Use fallback DNS when the tailnet"
    "sharing/web_ui|Enable Web UI"
    "background/hide_recents|Hide from recents"
    "background/autostart|Auto-start on Boot"
    "background/auto_reconnect|Auto-reconnect"
    "background/watchdog|Revive service in background"
)

verify_settings() {
    local serial="$1" item page label re missed=0 unseen=0
    step "Checking the settings on screen"
    for item in "${CHECKS[@]}"; do
        page="${item%%|*}"
        label="${item#*|}"
        re="$(ui_label "$label")"
        # A label cut off before an apostrophe must match as a prefix.
        [[ "$label" == *tailnet ]] && re="^$label"
        wake_phone "$serial"
        phone "$serial" shell am start -a android.intent.action.VIEW \
            -d "tailsocks://settings/$page" -p "$PKG" >/dev/null 2>&1
        if ! ui_wait "$serial" "any=$re" 8 && ! ui_scroll_find "$serial" "any=$re"; then
            MANUAL+=("$serial  could not confirm: $label")
            unseen=$((unseen + 1))
        else
            [[ "$(ui_switch_state "$re")" != off || "$page" == bypass/netmap_cache ]] || missed=$((missed + 1))
            if ui_switch "$serial" "$re" on; then
                info "on: $label"
            else
                MANUAL+=("$serial  could not confirm: $label")
                unseen=$((unseen + 1))
            fi
        fi
        press "$serial" KEYCODE_BACK
    done
    if ((missed)); then
        MANUAL+=("$serial  the profile import seems incomplete: check Tunnel mode = VPN, Keep the connection awake = Always and Relay UDP port = $PEER_RELAY_PORT")
        return 1
    elif ((!unseen)); then
        tailsocks_profile_remove "$serial"
    fi
    return 0
}

# ----- phone state: temporary changes are undone even on Ctrl-C ---------------
restore_phone() {
    [[ -n "$SERIAL_NOW" ]] || return 0
    if [[ "$OLD_TIMEOUT" =~ ^[0-9]+$ ]]; then
        phone "$SERIAL_NOW" shell settings put system screen_off_timeout "$OLD_TIMEOUT" >/dev/null 2>&1
    fi
    if [[ "$LOCALE_FORCED" == yes ]]; then
        phone "$SERIAL_NOW" shell "cmd locale set-app-locales $PKG --locales ''" >/dev/null 2>&1
    fi
    SERIAL_NOW=""
    OLD_TIMEOUT=""
    LOCALE_FORCED=no
}

unlock_wait() {
    local serial="$1" x
    wake_phone "$serial"
    while phone_sh "$serial" dumpsys window | grep -qE 'mDreamingLockscreen=true|isKeyguardShowing=true|mShowingLockscreen=true'; do
        ask x "Unlock the phone, then press Enter (s = try anyway)"
        [[ "$x" != s ]] || break
        wake_phone "$serial"
    done
}

# ----- VPN -------------------------------------------------------------------
current_user() {
    local u
    u="$(phone_sh "$1" am get-current-user)"
    [[ "$u" =~ ^[0-9]+$ ]] && echo "$u" || echo 0
}

# Same effect as tapping OK on the "Connection request" dialog.
authorize_vpn() {
    local serial="$1"
    phone "$serial" shell appops set "$PKG" ACTIVATE_VPN allow >/dev/null 2>&1
    if [[ "$(phone_sh "$serial" appops get "$PKG" ACTIVATE_VPN)" == *allow* ]]; then
        info "VPN authorized."
    else
        warn "Could not pre-authorize the VPN; the dialog will be answered instead."
    fi
}

set_always_on() {
    local serial="$1" user old
    user="$(current_user "$serial")"
    old="$(phone_sh "$serial" settings get --user "$user" secure always_on_vpn_app)"
    if [[ -n "$old" && "$old" != null && "$old" != "$PKG" ]]; then
        confirm "$old is the always-on VPN now. Replace it with TailSocks?" n || {
            MANUAL+=("$serial  always-on VPN left as $old")
            return 0
        }
    fi
    # Lockdown stays off: with it on, a signed-out TailSocks would cut all traffic.
    phone "$serial" shell settings put --user "$user" secure always_on_vpn_lockdown 0 >/dev/null 2>&1
    phone "$serial" shell settings put --user "$user" secure always_on_vpn_app "$PKG" >/dev/null 2>&1
    if [[ "$(phone_sh "$serial" settings get --user "$user" secure always_on_vpn_app)" == "$PKG" ]]; then
        info "Always-on VPN set (Android applies it at the next restart)."
    else
        warn "Android refused. Some makers need 'USB debugging (Security settings)'."
        MANUAL+=("$serial  Android Settings > VPN > TailSocks > Always-on VPN")
    fi
}

# ----- start and sign-in link --------------------------------------------------
screen_link() {
    grep -oE 'https://[A-Za-z0-9.-]+(:[0-9]+)?/a/[A-Za-z0-9_-]+' "$UI_TSV" | head -n1
}

start_and_get_link() {
    local serial="$1" end link xy tapped=0
    step "Starting TailSocks"
    front_app "$serial" "$PKG" || return 1
    end=$((SECONDS + 90))
    while ((SECONDS < end)); do
        ui_dump "$serial" || { sleep 1; continue; }
        link="$(screen_link)"
        if [[ -n "$link" ]]; then
            LOGIN_LINKS+=("$serial  $link")
            press "$serial" KEYCODE_BACK
            return 0
        fi
        # Android's VPN dialog, if appops did not cover it.
        if xy="$(ui_find 'rid=^android:id/button1$&pkg=vpndialogs')"; then
            ui_tap_xy "$serial" "$xy"
        elif xy="$(ui_find 'any=^Sign in on another device$')"; then
            ui_tap_xy "$serial" "$xy"
        elif ((tapped < 2)) && ! ui_has 'any=^(Log In|Starting.*|Connecting)$' &&
            xy="$(ui_find 'any=^(Start|Start Service)$|Tap to start')"; then
            ui_tap_xy "$serial" "$xy"
            tapped=$((tapped + 1))
            sleep 3
        elif ui_has 'any=^Active$' && ! ui_has 'any=^Log In$'; then
            info "Already signed in; no link needed."
            return 0
        elif ui_has 'any=^Log In$'; then
            ui_swipe "$serial" down       # the link button sits under Log In
        fi
        sleep 2
    done
    return 1
}

copy_clipboard() {
    local tool
    for tool in termux-clipboard-set wl-copy "xclip -selection clipboard" "xsel -ib"; do
        have "${tool%% *}" || continue
        # shellcheck disable=SC2086
        printf '%s' "$1" | limit 5 $tool >/dev/null 2>&1 && return 0
    done
    return 1
}

# ----- one phone ---------------------------------------------------------------
install_tailsocks_on() {
    local serial="$1" abis apk out sdk
    step "Setting up $serial"
    keep_authorization "$serial"          # first, before anything else

    abis="$(phone_sh "$serial" getprop ro.product.cpu.abilist)"
    apk="$(pick_apk tailsocks "$abis")" || return 1
    info "Installing $(basename "$apk")"
    out="$(phone "$serial" install -r "$apk" 2>&1)"
    if [[ "$out" != *Success* ]]; then
        # A newer or differently signed copy is fine to keep and configure.
        warn "Install: ${out##*$'\n'}"
        [[ -n "$(app_package "$serial" tailsocks)" ]] || return 1
        confirm "Configure the TailSocks already on the phone instead?" n || return 1
    fi
    PKG="$(app_package "$serial" tailsocks)"
    [[ -n "$PKG" ]] || return 1

    allow_background "$serial" "$PKG"
    authorize_vpn "$serial"

    SERIAL_NOW="$serial"
    OLD_TIMEOUT="$(phone_sh "$serial" settings get system screen_off_timeout)"
    phone "$serial" shell settings put system screen_off_timeout 600000 >/dev/null 2>&1
    unlock_wait "$serial"
    # Android 13+: show TailSocks in English while the script reads its screens,
    # unless an app language was already chosen.
    sdk="$(phone_sh "$serial" getprop ro.build.version.sdk)"
    if [[ "$sdk" =~ ^[0-9]+$ ]] && ((sdk >= 33)) &&
        [[ "$(phone_sh "$serial" cmd locale get-app-locales "$PKG")" == *"[]"* ]]; then
        phone "$serial" shell cmd locale set-app-locales "$PKG" --locales en-US >/dev/null 2>&1 && LOCALE_FORCED=yes
    fi
    ui_prepare "$serial"
    [[ "$LOCALE_FORCED" == no ]] || UI_LANG=en
    [[ "$UI_ON" == yes ]] || {
        tailsocks_profile_push "$serial"
        MANUAL+=("$serial  screens unreadable: import $TAILSOCKS_PROFILE_NAME (Downloads) in TailSocks > Settings > Backup, then start it")
        set_always_on "$serial"
        return 1
    }

    # First-start setup: close it; the profile sets what it would ask.
    front_app "$serial" "$PKG" || return 1
    ui_tap "$serial" 'any=^Close$' 8 && info "Closed the first-start screens."
    if ui_wait "$serial" 'any=^Active$' 3; then
        warn "TailSocks is already signed in. 'Report the real OS' only applies to a newly registered profile."
    fi

    tailsocks_profile_push "$serial" || return 1
    if ! tailsocks_profile_import "$serial" "$PKG"; then
        warn "The import could not be driven."
        info "On the phone: TailSocks > Settings > Backup > Import a profile > Downloads/$TAILSOCKS_PROFILE_NAME"
        local x
        ask x "Press Enter when imported"
        phone "$serial" shell am force-stop "$PKG" >/dev/null 2>&1
    fi
    local complete=0
    verify_settings "$serial" || complete=1

    set_always_on "$serial"
    if ! start_and_get_link "$serial"; then
        MANUAL+=("$serial  open TailSocks, start it, tap 'Sign in on another device' for the link")
        return 1
    fi
    return "$complete"
}

finish() {
    local line x serial
    step "Summary"
    for line in "${RESULTS[@]+"${RESULTS[@]}"}"; do info "$line"; done
    if ((${#MANUAL[@]})); then
        warn "Check by hand:"
        for line in "${MANUAL[@]}"; do info "  $line"; done
    fi
    if ((${#LOGIN_LINKS[@]})); then
        step "Sign-in link(s)"
        for line in "${LOGIN_LINKS[@]}"; do printf '%s\n' "$line"; done
        if ((${#LOGIN_LINKS[@]} == 1)) && copy_clipboard "${LOGIN_LINKS[0]##* }"; then
            info "Copied to the clipboard."
        fi
    fi
    echo
    info "After signing in, approve the exit node in the admin console; the peer relay also needs a grant."
    ((${#READY[@]})) || return 1
    if confirm "Signed in? Restart the phone(s) now so always-on VPN takes effect?" n; then
        for serial in "${READY[@]}"; do adb -s "$serial" reboot </dev/null; done
    fi
    for x in "${RESULTS[@]+"${RESULTS[@]}"}"; do [[ "$x" == *"  ok" ]] || return 1; done
}

immutable_usage() {
    echo "usage: bash immutable-install.sh [APK_FOLDER] [--scan] [--target IP[:PORT]]"
}

immutable_main() {
    local folder="" t
    while (($#)); do
        case "$1" in
            --scan) FORCE_SCAN=yes ;;
            --target)
                shift
                [[ "${1:-}" =~ ^[0-9.]+(:[0-9]+)?$ ]] || die "--target needs IP or IP:PORT"
                MANUAL_TARGETS+=("$1$([[ "$1" == *:* ]] || echo :5555)")
                ;;
            -h | --help) immutable_usage; return 0 ;;
            -*) immutable_usage >&2; return 2 ;;
            *) folder="$1" ;;
        esac
        shift
    done
    trap 'echo; warn "Interrupted."; exit 130' INT TERM
    trap 'restore_phone; [[ -z "$UI_TMP" ]] || rm -rf "$UI_TMP"' EXIT

    DISTRO="$(detect_distro)"
    [[ -n "$DISTRO" ]] || choose_distro
    check_deps
    find_apk_dir "$folder"
    choose_targets
    pair_all
    for t in "${READY[@]+"${READY[@]}"}"; do
        if install_tailsocks_on "$t"; then RESULTS+=("$t  ok"); else RESULTS+=("$t  incomplete"); fi
        restore_phone
    done
    finish
}

# One line, stdin closed: when piped into bash, nothing run from here can eat
# the rest of the script. Questions are read from the terminal (TTY above).
immutable_main "$@" </dev/null; exit
