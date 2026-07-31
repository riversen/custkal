#!/usr/bin/env bash
#
# kali-dc-discover.sh — find DNS servers + AD Domain Controllers on the
# current network and (optionally) point Kali's resolver at them.
#
# A Domain Controller is any host with both TCP/88 (Kerberos KDC) and
# TCP/389 (LDAP) open — no other role runs both. For each DC we also
# grab dnsHostName and defaultNamingContext from the LDAP rootDSE so
# you know the hostname and domain FQDN without extra tools.
#
# Uses the custkal scope + blocklist by default. The blocklist is
# passed to nmap via --excludefile so the scan itself respects the
# same must-never-touch list the kernel firewall is enforcing.
#
# Usage:
#   kali-dc-discover.sh                     # scan + report
#   kali-dc-discover.sh --set-dns           # also set systemd-resolved
#                                           # to use the discovered DCs
#   kali-dc-discover.sh --iface eth1        # set DNS on a specific iface
#   kali-dc-discover.sh --scope PATH        # custom scope file
#   kali-dc-discover.sh --blocklist PATH    # custom blocklist
#   kali-dc-discover.sh --rate 3000         # nmap --min-rate override
#   kali-dc-discover.sh --no-ldap           # skip LDAP rootDSE probe
#   kali-dc-discover.sh --only-dcs          # skip DNS-only hosts in report
#   kali-dc-discover.sh -h | --help

set -Eo pipefail

SCOPE_FILE="${CUSTKAL_CONFIG_DIR:-/etc/custkal}/scope.conf"
BLOCK_FILE="${CUSTKAL_CONFIG_DIR:-/etc/custkal}/blocklist.conf"
RATE=1500
SET_DNS=0
IFACE=""
DO_LDAP=1
ONLY_DCS=0

if [[ -t 1 ]]; then
    C_RST=$'\e[0m'; C_BOLD=$'\e[1m'
    C_GRN=$'\e[32m'; C_YLW=$'\e[33m'; C_CYN=$'\e[36m'; C_MAG=$'\e[35m'
else
    C_RST=""; C_BOLD=""; C_GRN=""; C_YLW=""; C_CYN=""; C_MAG=""
fi

log()  { printf '%s\n' "$*" >&2; }
hdr()  { printf '\n%s── %s%s\n' "$C_BOLD$C_CYN" "$*" "$C_RST" >&2; }
warn() { printf '%s⚠%s %s\n' "$C_YLW" "$C_RST" "$*" >&2; }
err()  { printf '%s✗%s %s\n' "$C_YLW" "$C_RST" "$*" >&2; }

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while (( $# )); do
    case "$1" in
        --scope)      SCOPE_FILE="$2"; shift 2 ;;
        --blocklist)  BLOCK_FILE="$2"; shift 2 ;;
        --rate)       RATE="$2"; shift 2 ;;
        --set-dns)    SET_DNS=1; shift ;;
        --iface)      IFACE="$2"; shift 2 ;;
        --no-ldap)    DO_LDAP=0; shift ;;
        --only-dcs)   ONLY_DCS=1; shift ;;
        -h|--help)    usage ;;
        *) err "unknown arg: $1"; exit 2 ;;
    esac
done

[[ -f "$SCOPE_FILE" ]] || { err "scope file not found: $SCOPE_FILE"; exit 1; }
for bin in nmap awk; do
    command -v "$bin" &>/dev/null || { err "missing: $bin"; exit 1; }
done
(( DO_LDAP )) && ! command -v ldapsearch &>/dev/null && {
    warn "ldapsearch not found (apt install ldap-utils) — disabling LDAP probe"
    DO_LDAP=0
}

SUDO=""
[[ $EUID -ne 0 ]] && SUDO=sudo
[[ -n "$SUDO" ]] && $SUDO -v

#-----------------------------------------------------------------------
# 1) What does DHCP already say?
#-----------------------------------------------------------------------
hdr "existing resolver state"
if command -v resolvectl &>/dev/null; then
    resolvectl dns 2>/dev/null | sed 's/^/  /'
    resolvectl domain 2>/dev/null | sed 's/^/  /'
elif [[ -r /etc/resolv.conf ]]; then
    grep -E '^(nameserver|search|domain)' /etc/resolv.conf | sed 's/^/  /'
fi

#-----------------------------------------------------------------------
# 2) Scan scope for AD-service ports
#-----------------------------------------------------------------------
hdr "scanning scope for DC/DNS ports (53,88,389,445,636,3268,3269)"

TARGETS="$(mktemp)"
grep -vE '^\s*(#|$)' "$SCOPE_FILE" > "$TARGETS"
target_n=$(wc -l <"$TARGETS")
log "scope entries: $target_n   (blocklist: ${BLOCK_FILE})"

excludefile_arg=()
if [[ -f "$BLOCK_FILE" ]]; then
    BLKTMP="$(mktemp)"
    grep -vE '^\s*(#|$)' "$BLOCK_FILE" > "$BLKTMP"
    if [[ -s "$BLKTMP" ]]; then
        excludefile_arg=(--excludefile "$BLKTMP")
    fi
fi

GREPFILE="$(mktemp)"
# shellcheck disable=SC2086
$SUDO nmap -sS -Pn -n --open \
    -p 53,88,389,445,636,3268,3269 \
    --min-rate "$RATE" \
    "${excludefile_arg[@]}" \
    -iL "$TARGETS" \
    -oG "$GREPFILE" >/dev/null 2>&1

#-----------------------------------------------------------------------
# 3) Classify hosts
#-----------------------------------------------------------------------
declare -A IS_DC IS_DNS PORTS DC_HOST DC_DOMAIN
while IFS= read -r line; do
    [[ "$line" == Host:* ]] || continue
    ip=$(awk '{print $2}' <<<"$line")
    portlist=""
    kdc=0; ldap=0; dns=0
    for tok in $(grep -oE '[0-9]+/open' <<<"$line"); do
        p="${tok%%/*}"
        portlist="${portlist:+${portlist},}${p}"
        case "$p" in
            88)  kdc=1 ;;
            389) ldap=1 ;;
            53)  dns=1 ;;
        esac
    done
    PORTS["$ip"]="$portlist"
    (( kdc && ldap )) && IS_DC["$ip"]=1
    (( dns ))         && IS_DNS["$ip"]=1
done <"$GREPFILE"

#-----------------------------------------------------------------------
# 4) For each DC, pull LDAP rootDSE for hostname + domain FQDN
#-----------------------------------------------------------------------
if (( DO_LDAP )) && (( ${#IS_DC[@]} > 0 )); then
    hdr "extracting rootDSE from ${#IS_DC[@]} DC(s) via anonymous LDAP"
    for ip in "${!IS_DC[@]}"; do
        out=$(ldapsearch -LLL -o ldif-wrap=no \
                -H "ldap://$ip" -x -s base -b '' \
                dnsHostName defaultNamingContext 2>/dev/null || true)
        hn=$(awk -F': ' '/^dnsHostName:/{print $2; exit}' <<<"$out")
        dn=$(awk -F': ' '/^defaultNamingContext:/{
                gsub("DC=","",$2); gsub(",",".",$2); print $2; exit
             }' <<<"$out")
        DC_HOST["$ip"]="${hn:-?}"
        DC_DOMAIN["$ip"]="${dn:-?}"
    done
fi

#-----------------------------------------------------------------------
# 5) Report
#-----------------------------------------------------------------------
printf '\n%sDomain Controllers%s\n' "$C_BOLD$C_GRN" "$C_RST"
if (( ${#IS_DC[@]} == 0 )); then
    printf '  %s(none found)%s\n' "$C_YLW" "$C_RST"
else
    printf '  %-16s  %-38s  %-28s  %s\n' IP FQDN DOMAIN PORTS
    for ip in $(printf '%s\n' "${!IS_DC[@]}" | sort -V); do
        printf '  %-16s  %-38s  %-28s  %s\n' \
            "$ip" "${DC_HOST[$ip]:-?}" "${DC_DOMAIN[$ip]:-?}" "${PORTS[$ip]}"
    done
fi

if ! (( ONLY_DCS )); then
    printf '\n%sDNS servers (not DCs)%s\n' "$C_BOLD$C_MAG" "$C_RST"
    dns_only=()
    for ip in "${!IS_DNS[@]}"; do
        [[ -z "${IS_DC[$ip]:-}" ]] && dns_only+=("$ip")
    done
    if (( ${#dns_only[@]} == 0 )); then
        printf '  %s(none)%s\n' "$C_YLW" "$C_RST"
    else
        printf '  %s\n' "${dns_only[@]}" | sort -V
    fi
fi

#-----------------------------------------------------------------------
# 6) Optionally set DNS
#-----------------------------------------------------------------------
if (( SET_DNS )); then
    if (( ${#IS_DC[@]} == 0 )); then
        err "no DCs found — refusing to change resolver"
        rm -f "$TARGETS" "$GREPFILE" "${BLKTMP:-}"
        exit 1
    fi
    command -v resolvectl &>/dev/null || {
        err "resolvectl not available; set DNS manually"; exit 1; }

    if [[ -z "$IFACE" ]]; then
        IFACE=$(ip -o link show up | awk -F': ' '$2!="lo"{print $2; exit}' | awk '{print $1}')
    fi
    [[ -z "$IFACE" ]] && { err "could not determine interface; use --iface"; exit 1; }

    # Primary = first DC, rest are fallbacks
    dc_ips=$(printf '%s\n' "${!IS_DC[@]}" | sort -V | tr '\n' ' ')

    hdr "setting DNS on $IFACE to: ${dc_ips%  }"
    # shellcheck disable=SC2086
    $SUDO resolvectl dns "$IFACE" $dc_ips

    # Set search domain from any DC that reported one
    for ip in "${!DC_DOMAIN[@]}"; do
        dom="${DC_DOMAIN[$ip]}"
        if [[ -n "$dom" && "$dom" != "?" ]]; then
            $SUDO resolvectl domain "$IFACE" "$dom"
            log "search domain: $dom"
            break
        fi
    done

    log
    resolvectl status "$IFACE" 2>/dev/null \
        | awk '/DNS Servers|Current DNS|DNS Domain|Current Scope/' \
        | sed 's/^/  /'

    # Quick verification — forward + reverse
    log
    hdr "verification"
    primary=$(printf '%s\n' "${!IS_DC[@]}" | sort -V | head -1)
    if [[ -n "${DC_HOST[$primary]:-}" && "${DC_HOST[$primary]}" != "?" ]]; then
        log "forward:  $(dig +short +timeout=2 "${DC_HOST[$primary]}" || echo fail)"
    fi
    log "reverse:  $(dig -x "$primary" +short +timeout=2 || echo fail)"
fi

rm -f "$TARGETS" "$GREPFILE" "${BLKTMP:-}"
