#!/usr/bin/env bash
# =============================================================================
#  remote-install.sh: set up Termux on Android phones from a computer
#
#  Runs on the "host" (Termux, Debian, Arch, Ubuntu, Fedora, Alpine or Void).
#  For each phone you pick, over ADB wireless debugging, it
#    1. pairs with the phone (you type the pairing code shown on it)
#    2. installs Termux, Termux:Boot, F-Droid, Droid-ify and Shizuku-Next from
#       your APKs, and keeps the pairing from expiring
#    3. opens Termux:Boot once, then gives Shizuku-Next its permissions and
#       starts it, then opens Termux
#    4. types the install.sh command into Termux
#
#  Android 11+ phones use Wireless debugging (pairing code). Old-style "ADB over
#  network" on port 5555 (Android 9 TVs and the like) works too: you approve this
#  computer once on the screen of the device.
#
#  bash remote-install.sh      first run: asks for your system and APK folder
#  reg                         later runs: the same, without those questions
#
#  Only use it on phones you own. Pairing needs the code shown on the phone.
#  See README.md ("Installing from a computer").
# =============================================================================
# Alpine has no bash by default: hand over to it, or say how to get it.
[ -n "${BASH_VERSION:-}" ] || {
    command -v bash >/dev/null 2>&1 && exec bash "$0" "$@"
    echo "This script needs bash (Alpine: apk add bash)." >&2
    exit 1
}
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
SCAN_PORTS="5555,32768-60999"                # ports tried by the network scan
# -----------------------------------------------------------------------------

STATE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/termux-remote-install"
CONFIG="$STATE_DIR/config"
SAVED_SCRIPT="$STATE_DIR/remote-install.sh"
BLOCK_BEGIN="# >>> termux-remote-install (reg) >>>"
BLOCK_END="# <<< termux-remote-install (reg) <<<"

TERMUX_PKG="com.termux"
BOOT_PKG="com.termux.boot"
# applicationId of Shizuku-Next (thedjchi/Shizuku) and the receiver its
# "Start on boot" setting switches on. Other builds are found by name instead.
SHIZUKU_PKG="moe.shizuku.privileged.api"
SHIZUKU_BOOT_RECEIVER="moe.shizuku.manager.receiver.BootCompleteReceiver"

DISTROS=(termux debian arch ubuntu fedora alpine void)
ROLES=(termux boot fdroid droidify shizuku)       # install order
REQUIRED_ROLES=(termux boot)                      # the others are skipped when missing
declare -A ROLE_NAME=([termux]="Termux" [boot]="Termux:Boot" [fdroid]="F-Droid" [droidify]="Droid-ify" [shizuku]="Shizuku-Next")

# State of the current run.
DISTRO=""
APK_DIR=""
declare -A APK_FILES=()      # role -> newline-separated list of APK paths
declare -A CONNECT_PORT=()   # ip -> wireless debugging port
declare -A PAIR_PORT=()      # ip -> pairing port (only while the pairing dialog is open)
declare -A LABEL=()          # ip:port -> "Pixel 7" / "needs pairing"
TARGETS=()                   # ip:port chosen by the user
READY=()                     # ip:port paired and reachable
RESULTS=()                   # summary lines
FORCE_SCAN=no
NO_TYPE=no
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

# classify FILE -> termux | boot | fdroid | droidify | shizuku | (nothing)
classify() {
    local name
    name="$(basename "$1")"
    name="${name,,}"
    case "$name" in
        *boot*) echo boot ;;
        *droid*ify*) echo droidify ;;
        *f-droid* | *fdroid*) [[ "$name" == *privileged* ]] || echo fdroid ;;
        *shizuku*) echo shizuku ;;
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
    done < <(find "$dir" -maxdepth 2 -type f -iname '*.apk' 2>/dev/null | sort)
}

# Newest APK of a role for a phone with the given ABI list (comma separated).
pick_apk() {
    local role="$1" abis="$2" abi name i
    local -a files
    mapfile -t files < <(printf '%s' "${APK_FILES[$role]:-}" | sed '/^$/d' | sort -V)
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
    for role in "${ROLES[@]}"; do
        count="$(printf '%s' "${APK_FILES[$role]:-}" | sed '/^$/d' | wc -l | tr -d ' ')"
        name="$(printf '%-13s' "${ROLE_NAME[$role]}")"
        if ((count == 0)); then
            if [[ " ${REQUIRED_ROLES[*]} " == *" $role "* ]]; then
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

choose_apk_dir() {
    step "Where are your APK files?"
    info "A folder with Termux, Termux:Boot, Droid-ify and Shizuku-Next (.apk)."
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
        ask answer "Install on"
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
    for role in "${ROLES[@]}"; do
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

# ----- Shizuku-Next ----------------------------------------------------------
# The known package name if it is installed, else whatever installed package
# has "shizuku" in its name.
shizuku_package() {
    local packages
    packages="$(phone_sh "$1" pm list packages)"
    if grep -qx "package:$SHIZUKU_PKG" <<<"$packages"; then
        echo "$SHIZUKU_PKG"
    else
        sed -n 's/^package://p' <<<"$packages" | grep -i shizuku | head -n1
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
    pkg="$(shizuku_package "$serial")"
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
    phone "$serial" shell dumpsys deviceidle whitelist "+$pkg" >/dev/null 2>&1
    phone "$serial" shell cmd appops set "$pkg" RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1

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

start_termux_setup() {
    local serial="$1"
    info "Opening Termux"
    wake_phone "$serial"
    launch_app "$serial" "$TERMUX_PKG" || return 1
    wait_for_focus "$serial" "$TERMUX_PKG" || warn "Termux does not seem to be in front."
    info "Waiting $SETTLE_WAIT seconds for Termux to unpack itself"
    sleep "$SETTLE_WAIT"

    local command_1="curl -fsSLO $INSTALL_URL" command_2="bash install.sh"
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

install_one() {
    local target="$1" model note=""
    model="$(phone_sh "$target" getprop ro.product.model)"
    step "Installing on $target ${model:+($model)}"
    info "Keep the device unlocked and leave it alone until this finishes."
    wake_phone "$target"
    keep_authorization "$target"

    install_apks "$target"
    if has_role_failed termux; then
        RESULTS+=("$target  Termux not installed; nothing else done")
        return 1
    fi
    has_role_failed boot || open_boot_once "$target"
    if ! has_role_failed shizuku; then
        setup_shizuku "$target" || true
        note="; Shizuku: ${SHIZUKU_RESULT:-unknown}"
    fi
    if start_termux_setup "$target"; then
        RESULTS+=("$target  ok$note${INSTALL_FAILED[*]+; not installed: ${INSTALL_FAILED[*]}}")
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
    local result problems=0
    for result in "${RESULTS[@]+"${RESULTS[@]}"}"; do
        info "$result"
        [[ "$result" == *"  ok"* ]] || problems=1
    done
    echo
    info "On each phone, Termux is now running install.sh. It still needs you for:"
    info "  - the storage permission prompt"
    info "  - signing in to Tailscale"
    info "  - choosing the SSH password"
    info "Shizuku-Next: switch on its 'Start on boot' setting once, inside the app."
    info "That switch is private to the app; nothing can set it over ADB on every phone."
    info "Add more phones later with: reg"
    return "$problems"
}

# ----- main ------------------------------------------------------------------
usage() {
    cat <<'EOF'
usage: bash remote-install.sh [options]
       reg [options]                 (after the first run)

  --scan            scan the network for ADB ports even if phones were found
  --target IP[:PORT]  use this device instead of searching (repeatable; port 5555 if left out)
  --no-type         do not type the install command, print it instead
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

    load_config || true
    if [[ "$REG_MODE" == yes ]]; then
        load_config || die "Nothing saved yet. Run: bash remote-install.sh"
        have adb || die "adb is not installed. Run: bash remote-install.sh"
        [[ -d "$APK_DIR" ]] || die "APK folder $APK_DIR is gone. Run: bash remote-install.sh"
        scan_apks "$APK_DIR"
        [[ -n "${APK_FILES[termux]:-}" ]] || die "No Termux APK in $APK_DIR. Run: bash remote-install.sh"
    else
        choose_distro
        install_deps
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

main "$@"
