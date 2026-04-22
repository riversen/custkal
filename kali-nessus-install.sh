#!/usr/bin/env bash
#
# kali-nessus-install.sh — install Tenable Nessus and optionally register it
#
# Flow:
#   1. Fetch the latest Nessus .deb from Tenable (or use --deb PATH)
#   2. Install it via dpkg (+ apt -f to resolve deps)
#   3. Ask (or accept via --code) for an activation code; register if given
#   4. Ask about starting nessusd now and enabling it on boot
#
# The very first web-UI visit at https://localhost:8834 still requires
# creating the Nessus admin user. This script intentionally does NOT
# automate that — the admin credential should never be scripted.
#
# Usage:
#   ./kali-nessus-install.sh                     # fully interactive
#   ./kali-nessus-install.sh --deb ./Nessus-*.deb
#   ./kali-nessus-install.sh --code XXXX-XXXX-XXXX-XXXX
#   ./kali-nessus-install.sh --no-start          # install but do not start
#   ./kali-nessus-install.sh -y                  # assume "yes" on prompts
#   NESSUS_DEB=/path NESSUS_CODE=XXXX ./kali-nessus-install.sh
#
# After the script finishes:
#   - Browse to https://localhost:8834/
#   - Complete the web setup (create admin user)
#   - If you provided a code, plugins will already be downloading

set -Eo pipefail

SCRIPT_NAME="$(basename "$0")"
SCRIPT_START_TS="$(date -u +%Y%m%dT%H%M%SZ)"
SELF_LOG="/tmp/${SCRIPT_NAME%.sh}.${SCRIPT_START_TS}.log"

if [[ $EUID -eq 0 ]]; then SUDO=""; else SUDO="sudo"; fi

NESSUS_DEB="${NESSUS_DEB:-}"
NESSUS_CODE="${NESSUS_CODE:-}"
START_SERVICE=""     # unset → ask;  1 → yes;  0 → no
ENABLE_BOOT=""       # same
AUTO_YES=0

if [[ -t 1 ]]; then
    C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'
    C_RED=$'\e[31m';  C_GRN=$'\e[32m'
    C_YLW=$'\e[33m';  C_CYN=$'\e[36m'
else
    C_RESET=""; C_BOLD=""; C_RED=""; C_GRN=""; C_YLW=""; C_CYN=""
fi

log()  { printf '%s %s\n' "[$(date -u +%H:%M:%SZ)]" "$*" | tee -a "$SELF_LOG"; }
ok()   { log "${C_GRN}✓${C_RESET} $*"; }
warn() { log "${C_YLW}⚠${C_RESET} $*"; }
err()  { log "${C_RED}✗${C_RESET} $*" >&2; }
hdr()  { printf '\n%s── %s%s\n' "$C_BOLD$C_CYN" "$*" "$C_RESET" | tee -a "$SELF_LOG"; }

trap 'err "failed at line $LINENO: $BASH_COMMAND"; err "self-log: $SELF_LOG"' ERR

usage() {
    sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --deb)         NESSUS_DEB="$2"; shift 2 ;;
            --code)        NESSUS_CODE="$2"; shift 2 ;;
            --start)       START_SERVICE=1; shift ;;
            --no-start)    START_SERVICE=0; shift ;;
            --enable)      ENABLE_BOOT=1; shift ;;
            --no-enable)   ENABLE_BOOT=0; shift ;;
            -y|--yes)      AUTO_YES=1; shift ;;
            -h|--help)     usage ;;
            *) err "unknown arg: $1"; exit 2 ;;
        esac
    done
}

ask_yes_no() {
    # $1 = prompt, $2 = default (Y or N)
    local prompt="$1" default="${2:-N}" reply
    (( AUTO_YES )) && { [[ "$default" == "Y" ]] && return 0 || return 1; }
    if [[ "$default" == "Y" ]]; then
        read -r -p "$prompt [Y/n] " reply
        [[ -z "$reply" || "$reply" =~ ^[Yy] ]]
    else
        read -r -p "$prompt [y/N] " reply
        [[ "$reply" =~ ^[Yy] ]]
    fi
}

#=======================================================================
# Download
#=======================================================================

fetch_latest_nessus_deb() {
    # Queries Tenable's public downloads API for the latest Nessus .deb
    # for Debian/amd64, downloads it, and echoes the local path.
    local meta
    meta="$(curl -fsSL --max-time 30 \
        'https://www.tenable.com/downloads/api/v2/pages/nessus' 2>/dev/null)" \
        || return 1

    local filename
    filename="$(printf '%s' "$meta" | jq -r '
        [ .. | objects
          | select((.file // "") | test("^Nessus-.*debian1[0-9]_amd64\\.deb$"))
          | .file ]
        | unique | .[0] // empty
    ' 2>/dev/null)"

    if [[ -z "$filename" || "$filename" == "null" ]]; then
        return 1
    fi

    local out="/tmp/${filename}"
    if [[ -f "$out" ]] && [[ -s "$out" ]]; then
        log "already downloaded: $out"
        printf '%s' "$out"
        return 0
    fi

    local url="https://www.tenable.com/downloads/api/v2/pages/nessus/files/${filename}?i_agree_to_tenable_license_agreement=true"
    log "downloading ${filename}"
    if curl -fL --progress-bar -o "$out.partial" "$url"; then
        mv "$out.partial" "$out"
        printf '%s' "$out"
        return 0
    else
        rm -f "$out.partial"
        return 1
    fi
}

resolve_nessus_deb() {
    if [[ -n "$NESSUS_DEB" ]]; then
        [[ -f "$NESSUS_DEB" ]] || { err "file not found: $NESSUS_DEB"; exit 1; }
        printf '%s' "$NESSUS_DEB"
        return 0
    fi

    hdr "fetching latest Nessus .deb from Tenable"
    # jq is required; make sure it's present
    if ! command -v jq &>/dev/null; then
        log "installing jq (required for Tenable API parsing)"
        $SUDO apt-get update -qq || true
        $SUDO apt-get install -y --no-install-recommends jq >/dev/null || {
            err "failed to install jq"; exit 1; }
    fi

    local path
    if path="$(fetch_latest_nessus_deb)"; then
        ok "downloaded: $path"
        printf '%s' "$path"
        return 0
    fi

    err "auto-download failed. Manually download Nessus from:"
    err "    https://www.tenable.com/downloads/nessus"
    err "then re-run with:  --deb /path/to/Nessus-*.deb"
    exit 1
}

#=======================================================================
# Install
#=======================================================================

is_nessus_installed() {
    [[ -x /opt/nessus/sbin/nessusd ]]
}

installed_version() {
    [[ -x /opt/nessus/sbin/nessusd ]] || { echo "not-installed"; return; }
    /opt/nessus/sbin/nessusd -v 2>/dev/null \
        | awk -F'[()]' '/Nessus/{print $1; exit}' \
        | awk '{print $NF}'
}

install_nessus() {
    local deb="$1"
    hdr "installing $(basename "$deb")"
    $SUDO dpkg -i "$deb" 2>&1 | tee -a "$SELF_LOG" | tail -20 || {
        warn "dpkg reported issues — running apt-get install -f to resolve"
        $SUDO apt-get install -f -y 2>&1 | tee -a "$SELF_LOG" | tail -10
        $SUDO dpkg -i "$deb" 2>&1 | tee -a "$SELF_LOG" | tail -10
    }
    is_nessus_installed || { err "installation failed"; exit 1; }
    ok "installed Nessus $(installed_version)"
}

#=======================================================================
# Register + service
#=======================================================================

prompt_for_code() {
    [[ -n "$NESSUS_CODE" ]] && { printf '%s' "$NESSUS_CODE"; return 0; }
    (( AUTO_YES )) && return 1
    hdr "Nessus activation"
    cat <<'EOF'
Do you have a Nessus activation code? Common options:
  • Nessus Essentials  (free, request from tenable.com — emailed to you)
  • Nessus Professional / Expert  (commercial license)
  • Leave blank to skip registration and do it later via the web UI

EOF
    local reply
    read -r -p "Activation code (or blank to skip): " reply
    [[ -n "$reply" ]] && printf '%s' "$reply" || return 1
}

register_nessus() {
    local code="$1"
    hdr "registering Nessus (this may take a few minutes while plugins download)"
    if $SUDO /opt/nessus/sbin/nessuscli fetch --register "$code" \
       2>&1 | tee -a "$SELF_LOG" | tail -20; then
        ok "registered"
    else
        err "registration failed — check the activation code and network"
        err "you can retry later with:  sudo /opt/nessus/sbin/nessuscli fetch --register <CODE>"
        return 1
    fi
}

service_start() {
    hdr "starting nessusd"
    $SUDO systemctl start nessusd
    sleep 2
    if $SUDO systemctl is-active --quiet nessusd; then
        ok "nessusd is running"
    else
        err "nessusd failed to start — check: sudo systemctl status nessusd"
        return 1
    fi
}

service_enable() {
    $SUDO systemctl enable nessusd >/dev/null 2>&1 \
        && ok "nessusd enabled at boot" \
        || warn "failed to enable nessusd at boot"
}

#=======================================================================
# Main
#=======================================================================

main() {
    parse_args "$@"

    log "${C_BOLD}kali-nessus-install.sh${C_RESET}  start=$SCRIPT_START_TS"

    if [[ $EUID -ne 0 ]]; then
        log "caching sudo credentials..."
        $SUDO -v || { err "sudo required"; exit 1; }
    fi

    if is_nessus_installed; then
        ok "Nessus already installed (version $(installed_version))"
        if ask_yes_no "Reinstall / upgrade?" N; then
            : # fall through
        else
            # Skip to registration/service prompts
            NESSUS_DEB="__skip__"
        fi
    fi

    if [[ "$NESSUS_DEB" != "__skip__" ]]; then
        local deb_path
        deb_path="$(resolve_nessus_deb)"
        install_nessus "$deb_path"
    fi

    local code
    if code="$(prompt_for_code)"; then
        register_nessus "$code" || true
    else
        log "skipping registration — you can register later from the web UI"
    fi

    # Start service
    if [[ -z "$START_SERVICE" ]]; then
        if ask_yes_no "Start nessusd now?" Y; then START_SERVICE=1; else START_SERVICE=0; fi
    fi
    (( START_SERVICE )) && service_start || log "not starting service (use: sudo systemctl start nessusd)"

    # Boot enable
    if [[ -z "$ENABLE_BOOT" ]]; then
        if ask_yes_no "Enable nessusd on boot?" N; then ENABLE_BOOT=1; else ENABLE_BOOT=0; fi
    fi
    (( ENABLE_BOOT )) && service_enable

    cat <<EOF

${C_BOLD}=== kali-nessus-install.sh: done ===${C_RESET}

Nessus web UI:  ${C_CYN}https://localhost:8834/${C_RESET}
  • First visit: accept the self-signed cert, create the admin user.
  • Plugin compilation after first launch takes 10–30 min; the UI will tell you.

Useful commands:
  sudo systemctl {start,stop,status,restart} nessusd
  sudo /opt/nessus/sbin/nessuscli fetch --register <CODE>
  sudo /opt/nessus/sbin/nessuscli update --all
  sudo /opt/nessus/sbin/nessuscli adduser <name>           # CLI admin user

Self-log: $SELF_LOG
EOF
}

main "$@"
