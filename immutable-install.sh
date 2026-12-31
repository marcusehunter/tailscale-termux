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
#
#  Phone discovery, pairing and screen driving come from remote-install.sh
#  (taken from the same folder, else downloaded).
# =============================================================================
[ -n "${BASH_VERSION:-}" ] || { echo "Run with: bash $0" >&2; exit 1; }

LIB_URL="https://raw.githubusercontent.com/marcusehunter/tailscale-termux/main/remote-install.sh"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" 2>/dev/null && pwd)"
LIB="$SELF_DIR/remote-install.sh"
LIB_TMP=""
if [[ ! -f "$LIB" ]]; then
    command -v curl >/dev/null 2>&1 || { echo "Put remote-install.sh next to this script, or install curl." >&2; exit 1; }
    LIB_TMP="$(mktemp)" || exit 1
    curl -fsSL --connect-timeout 20 --max-time 120 "$LIB_URL" -o "$LIB_TMP" ||
        { echo "Could not download $LIB_URL" >&2; rm -f "$LIB_TMP"; exit 1; }
    LIB="$LIB_TMP"
fi
grep -qxF 'main "$@"' "$LIB" || { echo "Unexpected remote-install.sh: $LIB" >&2; exit 1; }
# Everything but its last line, so only the functions and settings are loaded.
# (Top level on purpose: "declare -A" inside a function would be local.)
# shellcheck disable=SC1090
source <(grep -vxF 'main "$@"' "$LIB")
[[ -z "$LIB_TMP" ]] || rm -f "$LIB_TMP"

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
    step "Where is TailSocks.apk?"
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

immutable_main "$@"
