#!/usr/bin/env bash
#
# kali-burp-install.sh — install Burp Suite (Professional) on Kali
#
# Since Burp 2026.4 PortSwigger ships ONE installer for all editions; the
# edition is determined by the licence you activate on first launch, not
# by which file you download. So this script installs the suite and then
# reminds you to activate Pro with your licence key.
#
# Activation is deliberately interactive (it contacts PortSwigger and is
# tied to your account), so it is NOT scripted here. What IS scripted is
# restoring a previously-activated licence from a backed-up prefs file,
# which is the usual way to stand up a fresh engagement VM.
#
# Licence/activation lives in:
#     ~/.java/.userPrefs/burp/prefs.xml
#
# Usage:
#   ./kali-burp-install.sh                        # fetch latest + install
#   ./kali-burp-install.sh --installer ./burp.sh  # use a local installer
#   ./kali-burp-install.sh --version 2026.7.1     # pin a version
#   ./kali-burp-install.sh --dir /opt/BurpSuite   # install location
#   ./kali-burp-install.sh --restore-prefs ~/burp-prefs.xml
#   ./kali-burp-install.sh --backup-prefs ~/burp-prefs.xml   # backup, no install
#   ./kali-burp-install.sh --no-verify            # skip checksum check
#   ./kali-burp-install.sh -y                     # assume yes on prompts
#
# After install: launch Burp, choose Professional, paste your licence key.

set -Eo pipefail

SCRIPT_NAME="$(basename "$0")"
START_TS="$(date -u +%Y%m%dT%H%M%SZ)"
SELF_LOG="/tmp/${SCRIPT_NAME%.sh}.${START_TS}.log"

if [[ $EUID -eq 0 ]]; then
    SUDO=""
    TARGET_USER="${PENTEST_USER:-root}"
else
    SUDO="sudo"
    TARGET_USER="${PENTEST_USER:-$USER}"
fi
if [[ "$TARGET_USER" == "root" ]]; then
    TARGET_HOME="/root"
else
    TARGET_HOME="$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6)"
    TARGET_HOME="${TARGET_HOME:-/home/$TARGET_USER}"
fi

INSTALL_DIR="/opt/BurpSuitePro"
INSTALLER=""
VERSION=""
RESTORE_PREFS=""
BACKUP_PREFS=""
VERIFY=1
AUTO_YES=0

PREFS_REL=".java/.userPrefs/burp/prefs.xml"
PREFS_PATH="$TARGET_HOME/$PREFS_REL"

DL_PAGE="https://portswigger.net/burp/releases/data"
DL_BASE="https://portswigger.net/burp/releases/download"

if [[ -t 1 ]]; then
    C_RST=$'\e[0m'; C_BOLD=$'\e[1m'
    C_RED=$'\e[31m'; C_GRN=$'\e[32m'
    C_YLW=$'\e[33m'; C_CYN=$'\e[36m'
else
    C_RST=""; C_BOLD=""; C_RED=""; C_GRN=""; C_YLW=""; C_CYN=""
fi

log()  { printf '%s %s\n' "[$(date -u +%H:%M:%SZ)]" "$*" | tee -a "$SELF_LOG"; }
ok()   { log "${C_GRN}✓${C_RST} $*"; }
warn() { log "${C_YLW}⚠${C_RST} $*"; }
err()  { log "${C_RED}✗${C_RST} $*" >&2; }
hdr()  { printf '\n%s── %s%s\n' "$C_BOLD$C_CYN" "$*" "$C_RST" | tee -a "$SELF_LOG"; }

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

ask_yes_no() {
    local prompt="$1" default="${2:-N}" reply
    (( AUTO_YES )) && { [[ "$default" == "Y" ]]; return; }
    if [[ "$default" == "Y" ]]; then
        read -r -p "$prompt [Y/n] " reply
        [[ -z "$reply" || "$reply" =~ ^[Yy] ]]
    else
        read -r -p "$prompt [y/N] " reply
        [[ "$reply" =~ ^[Yy] ]]
    fi
}

while (( $# )); do
    case "$1" in
        --installer)      INSTALLER="$2"; shift 2 ;;
        --version)        VERSION="$2"; shift 2 ;;
        --dir)            INSTALL_DIR="$2"; shift 2 ;;
        --restore-prefs)  RESTORE_PREFS="$2"; shift 2 ;;
        --backup-prefs)   BACKUP_PREFS="$2"; shift 2 ;;
        --no-verify)      VERIFY=0; shift ;;
        -y|--yes)         AUTO_YES=1; shift ;;
        -h|--help)        usage ;;
        *) err "unknown arg: $1"; exit 2 ;;
    esac
done

#=======================================================================
# Backup-only mode
#=======================================================================

if [[ -n "$BACKUP_PREFS" ]]; then
    hdr "backing up Burp preferences (includes licence activation)"
    if [[ ! -f "$PREFS_PATH" ]]; then
        err "no prefs found at $PREFS_PATH"
        err "  Burp stores licence state there only after you activate it once."
        exit 1
    fi
    install -m 0600 "$PREFS_PATH" "$BACKUP_PREFS"
    ok "saved to $BACKUP_PREFS"
    warn "this file contains your licence activation — treat it as a secret"
    warn "  do NOT commit it to git or leave it in an engagement directory"
    exit 0
fi

#=======================================================================
# Preconditions
#=======================================================================

hdr "checking prerequisites"

[[ $EUID -ne 0 ]] && { log "caching sudo credentials..."; $SUDO -v || exit 1; }

for bin in curl; do
    command -v "$bin" &>/dev/null || { err "missing: $bin"; exit 1; }
done

# Burp bundles its own JRE in the native installer, but a system Java is
# still useful for the .jar fallback and for some extensions (Jython etc).
if ! command -v java &>/dev/null; then
    warn "no system java found (Burp's installer bundles its own JRE, so this"
    warn "  is usually fine — install default-jdk if extensions need it)"
fi

if [[ "$(uname -m)" != "x86_64" ]]; then
    warn "architecture is $(uname -m); this script assumes Linux x64."
    ask_yes_no "Continue anyway?" N || exit 1
fi

#=======================================================================
# Resolve installer
#=======================================================================

resolve_installer() {
    if [[ -n "$INSTALLER" ]]; then
        [[ -f "$INSTALLER" ]] || { err "not found: $INSTALLER"; exit 1; }
        printf '%s' "$INSTALLER"
        return 0
    fi

    hdr "resolving latest Burp Suite release"

    command -v jq &>/dev/null || {
        log "installing jq"
        $SUDO apt-get install -y --no-install-recommends jq >/dev/null 2>&1 || {
            err "could not install jq"; exit 1; }
    }

    local meta
    meta="$(curl -fsSL --max-time 30 "$DL_PAGE" 2>/dev/null)" || {
        err "could not reach $DL_PAGE"
        err "  download the Linux x64 installer manually from"
        err "    https://portswigger.net/burp/releases"
        err "  then re-run with:  --installer /path/to/burpsuite_*.sh"
        exit 1
    }

    local ver
    if [[ -n "$VERSION" ]]; then
        ver="$VERSION"
    else
        ver="$(printf '%s' "$meta" | jq -r '
            [ .ResultSet.Results[]?
              | select((.categories // []) | index("Professional") )
              | .version ] | .[0] // empty' 2>/dev/null)"
        [[ -z "$ver" ]] && ver="$(printf '%s' "$meta" \
            | jq -r '[.ResultSet.Results[]?.version] | .[0] // empty' 2>/dev/null)"
    fi

    if [[ -z "$ver" ]]; then
        err "could not determine latest version from the releases API"
        err "  re-run with --version X.Y.Z or --installer /path/to/installer.sh"
        exit 1
    fi
    log "version: $ver"

    # Since 2026.4 there is a single installer for all editions. The
    # product=pro parameter is still accepted and resolves to it.
    local out="/tmp/burpsuite_linux_v${ver//./_}.sh"
    if [[ -s "$out" ]]; then
        log "already downloaded: $out"
        printf '%s' "$out"
        return 0
    fi

    local url="${DL_BASE}?product=pro&version=${ver}&type=Linux"
    log "downloading installer"
    if ! curl -fL --progress-bar -o "${out}.partial" "$url"; then
        rm -f "${out}.partial"
        err "download failed."
        err "  grab the Linux x64 installer from https://portswigger.net/burp/releases"
        err "  then re-run with:  --installer /path/to/burpsuite_*.sh"
        exit 1
    fi
    mv "${out}.partial" "$out"

    # Sanity: install4j installers are large self-extracting shell scripts.
    local size
    size=$(stat -c %s "$out")
    if (( size < 50000000 )); then
        warn "installer is only $((size/1024/1024)) MB — that looks too small."
        warn "  the endpoint may have returned an error page instead of the binary."
        head -c 200 "$out" | grep -qi '<html' && {
            err "downloaded file is HTML, not an installer. Download manually."
            exit 1
        }
    fi

    printf '%s' "$out"
}

INSTALLER_PATH="$(resolve_installer)"
ok "installer: $INSTALLER_PATH"

#=======================================================================
# Optional checksum verification
#=======================================================================

if (( VERIFY )); then
    hdr "checksum"
    actual="$(sha256sum "$INSTALLER_PATH" | awk '{print $1}')"
    log "SHA-256: $actual"
    log "compare against the value published at https://portswigger.net/burp/releases"
    if ! (( AUTO_YES )); then
        ask_yes_no "Does this match the published checksum?" Y \
            || { err "aborting on checksum mismatch"; exit 1; }
    fi
fi

#=======================================================================
# Install
#=======================================================================

hdr "installing to $INSTALL_DIR"

if [[ -d "$INSTALL_DIR" ]]; then
    warn "$INSTALL_DIR already exists"
    ask_yes_no "Overwrite / upgrade in place?" Y || { log "aborted"; exit 0; }
fi

chmod +x "$INSTALLER_PATH"

# install4j unattended flags: -q quiet, -dir target, -overwrite replace
$SUDO "$INSTALLER_PATH" -q -overwrite -dir "$INSTALL_DIR" \
    2>&1 | tee -a "$SELF_LOG" | tail -10

BURP_BIN="$INSTALL_DIR/BurpSuitePro"
[[ -x "$BURP_BIN" ]] || BURP_BIN="$(find "$INSTALL_DIR" -maxdepth 1 -type f -executable \
    \( -name 'BurpSuite*' -o -name 'burpsuite*' \) -print -quit 2>/dev/null)"

if [[ -z "$BURP_BIN" || ! -x "$BURP_BIN" ]]; then
    err "install finished but no launcher found under $INSTALL_DIR"
    err "  contents:"
    ls -la "$INSTALL_DIR" 2>/dev/null | sed 's/^/    /' >&2
    exit 1
fi
ok "installed: $BURP_BIN"

# Convenience symlink on PATH
$SUDO ln -snf "$BURP_BIN" /usr/local/bin/burppro
ok "symlinked /usr/local/bin/burppro"

#=======================================================================
# Restore licence prefs if asked
#=======================================================================

if [[ -n "$RESTORE_PREFS" ]]; then
    hdr "restoring Burp preferences"
    if [[ ! -f "$RESTORE_PREFS" ]]; then
        err "not found: $RESTORE_PREFS"
    else
        run_as_user() {
            if [[ "$TARGET_USER" == "$USER" ]]; then "$@"
            else $SUDO -u "$TARGET_USER" -H "$@"; fi
        }
        run_as_user mkdir -p "$(dirname "$PREFS_PATH")"
        $SUDO install -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" -m 0600 \
            "$RESTORE_PREFS" "$PREFS_PATH"
        ok "restored $PREFS_PATH"
        log "Burp should start already activated — verify on first launch."
    fi
fi

#=======================================================================
# Summary + licence reminder
#=======================================================================

cat <<EOF

${C_BOLD}=== ${SCRIPT_NAME}: done ===${C_RST}

Installed:   $BURP_BIN
On PATH as:  burppro
Self-log:    $SELF_LOG

${C_BOLD}${C_YLW}LICENCE — action required${C_RST}
Since Burp 2026.4 one installer covers every edition; the edition is set by
what you activate, not what you downloaded. Burp will start as Community
until you activate Professional.

  1. Launch it:            burppro
  2. Choose ${C_BOLD}Professional${C_RST} when prompted for an edition
  3. Paste your licence key, then complete online activation

Your licence key is in your PortSwigger account:
  https://portswigger.net/users/youraccount

${C_BOLD}Reusing this activation on the next engagement VM${C_RST}
Activation state lives in:
  $PREFS_PATH

Back it up once activated:
  $SCRIPT_NAME --backup-prefs ~/burp-prefs.xml

Restore it on a fresh VM (skips re-activation):
  $SCRIPT_NAME --restore-prefs ~/burp-prefs.xml

${C_RED}That file is a credential.${C_RST} Keep it out of git and out of engagement
directories you hand to a client. PortSwigger licences are per-user and
tied to your account — do not share it.

${C_BOLD}Useful${C_RST}
  burppro --disable-extensions          # start with extensions off
  java -jar $INSTALL_DIR/burpsuite_pro.jar   # JAR entry point, if present
  CA cert for your browser: Proxy > Proxy settings > Import / export CA certificate
EOF
