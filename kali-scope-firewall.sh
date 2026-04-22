#!/usr/bin/env bash
#
# kali-scope-firewall.sh — manage engagement scope and IP blocklist
#
# The blocklist is enforced at the kernel firewall level (iptables / ip6tables).
# Every CIDR on the blocklist gets a REJECT rule in a dedicated CUSTKAL_BLOCK
# chain inserted at the top of OUTPUT, so scanning traffic physically cannot
# leave the machine toward those destinations.
#
# The scope file is informational: it records what you ARE authorized to test,
# so `check` can classify targets and so the status view reminds you of the
# current engagement.
#
# All state lives under /etc/custkal/:
#   scope.conf        — authorized CIDRs (one per line, # for comments)
#   blocklist.conf    — must-never-touch CIDRs (enforced in iptables)
#   engagement        — free-form engagement label (single line)
#
# Subcommands:
#   init                         interactive setup (scope + blocklist + apply)
#   scope   [list|add|rm|clear]  manage scope entries
#   block   [list|add|rm|clear]  manage blocklist entries (re-applies firewall)
#   apply                        (re)apply blocklist to iptables/ip6tables
#   flush                        remove all firewall enforcement (keep config)
#   status                       show current state
#   check   <IP|CIDR|-|file>     classify target(s) against scope + blocklist
#   engagement [NAME]            get/set engagement label
#   persist-enable               iptables-persistent: save rules for boot
#   persist-disable              remove iptables-persistent
#   version
#   help
#
# Examples:
#   sudo kali-scope-firewall init
#   sudo kali-scope-firewall block add 10.0.0.1 192.168.10.0/24
#   sudo kali-scope-firewall status
#   sudo kali-scope-firewall check 10.0.0.5
#   nmap -iL targets.txt ... | grep -v ^# | kali-scope-firewall check -

set -Eo pipefail

VERSION="0.2.0"

CONFIG_DIR="${CUSTKAL_CONFIG_DIR:-/etc/custkal}"
SCOPE_FILE="$CONFIG_DIR/scope.conf"
BLOCK_FILE="$CONFIG_DIR/blocklist.conf"
ENGAGEMENT_FILE="$CONFIG_DIR/engagement"

CHAIN4="CUSTKAL_BLOCK"
CHAIN6="CUSTKAL_BLOCK"

if [[ $EUID -eq 0 ]]; then SUDO=""; else SUDO="sudo"; fi

if [[ -t 1 ]]; then
    C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'
    C_RED=$'\e[31m';  C_GRN=$'\e[32m'
    C_YLW=$'\e[33m';  C_CYN=$'\e[36m'; C_MAG=$'\e[35m'
else
    C_RESET=""; C_BOLD=""; C_RED=""; C_GRN=""; C_YLW=""; C_CYN=""; C_MAG=""
fi

msg()  { printf '%s\n' "$*" >&2; }
ok()   { msg "${C_GRN}✓${C_RESET} $*"; }
warn() { msg "${C_YLW}⚠${C_RESET} $*"; }
err()  { msg "${C_RED}✗${C_RESET} $*"; }
hdr()  { printf '\n%s── %s%s\n' "$C_BOLD$C_CYN" "$*" "$C_RESET" >&2; }

# No global ERR trap — this tool intentionally runs lots of commands that
# return non-zero as a normal outcome (test expressions, grep on empty sets,
# iptables rule-existence probes, dpkg -s on not-installed packages). The
# ERR trap fired on those and produced misleading "failed at line N" output
# that masked the real errors. Each risky operation is checked explicitly.

need_sudo() {
    if [[ -n "$SUDO" ]]; then
        $SUDO -v || { err "sudo required"; exit 1; }
    fi
}

ensure_config_dir() {
    $SUDO mkdir -p "$CONFIG_DIR"
    $SUDO chmod 0755 "$CONFIG_DIR"
    [[ -f "$SCOPE_FILE" ]] || $SUDO install -m 0644 /dev/null "$SCOPE_FILE"
    [[ -f "$BLOCK_FILE" ]] || $SUDO install -m 0644 /dev/null "$BLOCK_FILE"
}

#=======================================================================
# CIDR validation & classification (Python ipaddress for correctness)
#=======================================================================

# Echoes "4" or "6" for a valid CIDR, non-zero exit for invalid.
cidr_family() {
    local cidr="$1"
    CIDR_IN="$cidr" python3 - <<'PY' 2>/dev/null
import ipaddress, os, sys
try:
    n = ipaddress.ip_network(os.environ["CIDR_IN"], strict=False)
    print(6 if n.version == 6 else 4)
except Exception:
    sys.exit(1)
PY
}

# Echoes "4" or "6" for a valid IP or CIDR, exit 1 if invalid.
ip_or_cidr_family() {
    local val="$1"
    IP_IN="$val" python3 - <<'PY' 2>/dev/null
import ipaddress, os, sys
v = os.environ["IP_IN"]
try:
    n = ipaddress.ip_network(v, strict=False)
    print(6 if n.version == 6 else 4)
except Exception:
    try:
        a = ipaddress.ip_address(v)
        print(6 if a.version == 6 else 4)
    except Exception:
        sys.exit(1)
PY
}

is_entire_internet() {
    [[ "$1" == "0.0.0.0/0" || "$1" == "::/0" ]]
}

# Link-local IPv6 (fe80::/10) can't be used in ip6tables -d without an
# interface scope, and we don't support scoped rules yet. Refuse with a
# clear error rather than installing a broken rule.
is_ipv6_link_local() {
    local v="$1"
    # Strip any %zone before checking
    v="${v%%%*}"
    # Normalize to lowercase
    v="${v:l}"
    # fe80::/10 means first 10 bits = 1111 1110 10 = 0xfe80..0xfebf
    # Match "fe80:" through "febf:" as prefix (case-insensitive above)
    [[ "$v" =~ ^fe[89ab][0-9a-f]?:|^fe[89ab][0-9a-f]?$ ]]
}

# Given an IP and a list of CIDRs (one per arg), return 0 if IP matches any.
ip_in_cidrs() {
    local ip="$1"; shift
    (( $# == 0 )) && return 1
    IP_IN="$ip" CIDRS_IN="$*" python3 - <<'PY' 2>/dev/null
import ipaddress, os, sys
ip = os.environ["IP_IN"]
cidrs = os.environ["CIDRS_IN"].split()
try:
    a = ipaddress.ip_address(ip)
except Exception:
    try:
        a = ipaddress.ip_network(ip, strict=False).network_address
    except Exception:
        sys.exit(2)
for c in cidrs:
    try:
        if a in ipaddress.ip_network(c, strict=False):
            sys.exit(0)
    except Exception:
        pass
sys.exit(1)
PY
}

#=======================================================================
# File helpers
#=======================================================================

read_entries() {
    # Strip comments and blank lines from $1
    local f="$1"
    [[ -f "$f" ]] || return 0
    grep -vE '^\s*(#|$)' "$f" | awk 'NF'
}

write_entries() {
    # stdin → $1 (via sudo tee)
    local f="$1"
    $SUDO tee "$f" >/dev/null
    $SUDO chmod 0644 "$f"
}

add_entries_to_file() {
    # $1 = file, remaining args = entries to add (each must already be valid).
    # Idempotent: deduplicates.
    local f="$1"; shift
    ensure_config_dir
    local existing tmp
    existing="$(read_entries "$f")"
    tmp="$(mktemp)"
    {
        [[ -n "$existing" ]] && printf '%s\n' "$existing"
        printf '%s\n' "$@"
    } | awk 'NF && !seen[$0]++' >"$tmp"
    $SUDO install -m 0644 "$tmp" "$f"
    rm -f "$tmp"
}

remove_entries_from_file() {
    local f="$1"; shift
    [[ -f "$f" ]] || return 0
    local tmp; tmp="$(mktemp)"
    read_entries "$f" >"$tmp"
    local victim
    for victim in "$@"; do
        sed -i -E "\\|^${victim//./\\.}$|d" "$tmp"
    done
    $SUDO install -m 0644 "$tmp" "$f"
    rm -f "$tmp"
}

#=======================================================================
# Validation with user feedback
#=======================================================================

validate_cidrs_or_die() {
    local cidr fam bad=()
    for cidr in "$@"; do
        if is_entire_internet "$cidr"; then
            err "refusing to accept '$cidr' — would match all outbound traffic"
            bad+=("$cidr")
            continue
        fi
        if ! fam="$(cidr_family "$cidr")"; then
            err "invalid CIDR: $cidr"
            bad+=("$cidr")
            continue
        fi
        # Catch bare IPv4s that end in .0 or .255 with no /mask — almost
        # always means the user forgot the prefix (meant /24, got /32).
        if [[ "$fam" == "4" && "$cidr" != */* ]] \
           && [[ "$cidr" =~ \.0$|\.255$ ]]; then
            err "ambiguous: '$cidr' has no /mask — did you mean '$cidr/24'?"
            err "  (use '$cidr/32' explicitly if you really want a single host)"
            bad+=("$cidr")
            continue
        fi
        # IPv6 link-local can't be installed in ip6tables -d without scope.
        if [[ "$fam" == "6" ]] && is_ipv6_link_local "$cidr"; then
            err "'$cidr' is IPv6 link-local (fe80::/10) — scope-bound, not routable."
            err "  Block the host's global/ULA address instead, or use fe80::/10 to"
            err "  blanket-block all link-local if that's what you need."
            bad+=("$cidr")
            continue
        fi
    done
    (( ${#bad[@]} == 0 )) || exit 1
}

#=======================================================================
# Firewall ops
#=======================================================================

IPTABLES_BIN=""
IP6TABLES_BIN=""
discover_firewall_bins() {
    IPTABLES_BIN="$(command -v iptables || true)"
    IP6TABLES_BIN="$(command -v ip6tables || true)"
    [[ -z "$IPTABLES_BIN" ]] && { err "iptables not found"; exit 1; }
}

# Create chain if missing, flush if present
reset_chain() {
    local bin="$1" chain="$2"
    $SUDO "$bin" -N "$chain" 2>/dev/null || $SUDO "$bin" -F "$chain"
}

ensure_jump_from_output() {
    local bin="$1" chain="$2"
    # remove any existing jumps (in case user ran apply multiple times)
    while $SUDO "$bin" -C OUTPUT -j "$chain" 2>/dev/null; do
        $SUDO "$bin" -D OUTPUT -j "$chain"
    done
    $SUDO "$bin" -I OUTPUT 1 -j "$chain"
}

apply_blocklist() {
    discover_firewall_bins
    local entries
    mapfile -t entries < <(read_entries "$BLOCK_FILE")

    reset_chain "$IPTABLES_BIN" "$CHAIN4"
    [[ -n "$IP6TABLES_BIN" ]] && reset_chain "$IP6TABLES_BIN" "$CHAIN6"

    local c4=0 c6=0 cidr fam
    for cidr in "${entries[@]}"; do
        fam="$(cidr_family "$cidr")" || { warn "skip invalid: $cidr"; continue; }
        if [[ "$fam" == "4" ]]; then
            $SUDO "$IPTABLES_BIN" -A "$CHAIN4" -d "$cidr" \
                -m limit --limit 6/minute --limit-burst 4 \
                -j LOG --log-prefix "CUSTKAL-BLOCK: " --log-level warning
            $SUDO "$IPTABLES_BIN" -A "$CHAIN4" -d "$cidr" \
                -j REJECT --reject-with icmp-admin-prohibited
            c4=$((c4 + 1))
        elif [[ "$fam" == "6" && -n "$IP6TABLES_BIN" ]]; then
            $SUDO "$IP6TABLES_BIN" -A "$CHAIN6" -d "$cidr" \
                -m limit --limit 6/minute --limit-burst 4 \
                -j LOG --log-prefix "CUSTKAL-BLOCK: " --log-level warning
            $SUDO "$IP6TABLES_BIN" -A "$CHAIN6" -d "$cidr" \
                -j REJECT --reject-with adm-prohibited
            c6=$((c6 + 1))
        fi
    done

    # Always hook the chains into OUTPUT, even if empty — so a subsequent
    # `block add` that just flushes+re-adds rules inside the chain takes
    # effect without re-hooking.
    ensure_jump_from_output "$IPTABLES_BIN" "$CHAIN4"
    [[ -n "$IP6TABLES_BIN" ]] && ensure_jump_from_output "$IP6TABLES_BIN" "$CHAIN6"

    ok "applied blocklist: $c4 IPv4 rule(s), $c6 IPv6 rule(s)"
}

flush_firewall() {
    discover_firewall_bins
    local bin chain
    for bin_chain in "$IPTABLES_BIN:$CHAIN4" "${IP6TABLES_BIN:+$IP6TABLES_BIN:$CHAIN6}"; do
        [[ -z "$bin_chain" ]] && continue
        bin="${bin_chain%%:*}"; chain="${bin_chain##*:}"
        # unhook from OUTPUT
        while $SUDO "$bin" -C OUTPUT -j "$chain" 2>/dev/null; do
            $SUDO "$bin" -D OUTPUT -j "$chain"
        done
        # flush + delete chain
        $SUDO "$bin" -F "$chain" 2>/dev/null || true
        $SUDO "$bin" -X "$chain" 2>/dev/null || true
    done
    ok "removed CUSTKAL_BLOCK enforcement from kernel firewall"
}

blocklist_rule_count() {
    discover_firewall_bins
    local v4=0 v6=0
    v4="$($SUDO "$IPTABLES_BIN" -S "$CHAIN4" 2>/dev/null | grep -c -- '-A ' || true)"
    if [[ -n "$IP6TABLES_BIN" ]]; then
        v6="$($SUDO "$IP6TABLES_BIN" -S "$CHAIN6" 2>/dev/null | grep -c -- '-A ' || true)"
    fi
    printf '%s %s' "$v4" "$v6"
}

#=======================================================================
# Persistence (iptables-persistent)
#=======================================================================

persist_enable() {
    need_sudo
    if ! dpkg -s iptables-persistent &>/dev/null; then
        hdr "installing iptables-persistent"
        echo 'iptables-persistent iptables-persistent/autosave_v4 boolean true' \
            | $SUDO debconf-set-selections
        echo 'iptables-persistent iptables-persistent/autosave_v6 boolean true' \
            | $SUDO debconf-set-selections
        # `sudo DEBIAN_FRONTEND=... cmd` passes the assignment as argv[1] to sudo
        # (which treats it as the command name). Use `env` to set it for apt-get.
        $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y iptables-persistent \
            || { err "iptables-persistent install failed; rules NOT persisted"; return 1; }
    fi
    $SUDO mkdir -p /etc/iptables
    $SUDO iptables-save  | $SUDO tee /etc/iptables/rules.v4 >/dev/null
    if command -v ip6tables-save &>/dev/null; then
        $SUDO ip6tables-save | $SUDO tee /etc/iptables/rules.v6 >/dev/null
    fi
    ok "current rules saved — will be restored at boot"
}

persist_disable() {
    need_sudo
    if dpkg -s iptables-persistent &>/dev/null; then
        $SUDO apt-get remove -y iptables-persistent
        ok "iptables-persistent removed"
    else
        warn "iptables-persistent is not installed"
    fi
}

#=======================================================================
# Display
#=======================================================================

print_list() {
    local f="$1" label="$2"
    local entries
    mapfile -t entries < <(read_entries "$f")
    if (( ${#entries[@]} == 0 )); then
        printf '  %s(none)%s\n' "$C_YLW" "$C_RESET"
    else
        printf '  %s\n' "${entries[@]}"
    fi
}

engagement_label() {
    [[ -f "$ENGAGEMENT_FILE" ]] && cat "$ENGAGEMENT_FILE" || echo "(unset)"
}

cmd_status() {
    # Best-effort: if iptables isn't installed, just report 0 rules.
    local v4=0 v6=0
    if command -v iptables &>/dev/null; then
        read -r v4 v6 < <(blocklist_rule_count 2>/dev/null || echo "0 0")
    fi

    local persist="no"
    dpkg -s iptables-persistent &>/dev/null && persist="yes"

    local iptables_state
    if command -v iptables &>/dev/null; then
        iptables_state="installed"
    else
        iptables_state="${C_RED}MISSING${C_RESET}"
    fi

    printf '\n%s%s%s\n' "$C_BOLD" "=== custkal scope-firewall status ===" "$C_RESET"
    printf 'engagement:     %s%s%s\n' "$C_MAG" "$(engagement_label)" "$C_RESET"
    printf 'config dir:     %s\n' "$CONFIG_DIR"
    printf 'iptables:       %s\n' "$iptables_state"
    printf 'persistence:    %s\n' "$persist"
    printf 'kernel rules:   IPv4=%s  IPv6=%s  (chain: CUSTKAL_BLOCK)\n' "$v4" "$v6"

    printf '\n%sscope:%s\n' "$C_BOLD" "$C_RESET"
    print_list "$SCOPE_FILE" "scope"

    printf '\n%sblocklist:%s\n' "$C_BOLD" "$C_RESET"
    print_list "$BLOCK_FILE" "blocklist"
    printf '\n'
}

#=======================================================================
# Interactive init
#=======================================================================

read_cidrs_interactive() {
    # $1 = prompt prefix
    local prefix="$1" line out=() fam
    while true; do
        read -r -p "  ${prefix}> " line || break
        [[ -z "$line" ]] && break
        if is_entire_internet "$line"; then
            err "refusing '$line' (would match everything). Try again."
            continue
        fi
        if ! fam="$(cidr_family "$line")"; then
            err "invalid — expected an IP or CIDR like 10.1.2.3 or 10.1.0.0/16"
            continue
        fi
        if [[ "$fam" == "4" && "$line" != */* ]] \
           && [[ "$line" =~ \.0$|\.255$ ]]; then
            err "'$line' has no /mask — did you mean '$line/24'?"
            err "  (if you really want a single host, enter '$line/32')"
            continue
        fi
        out+=("$line")
    done
    (( ${#out[@]} )) && printf '%s\n' "${out[@]}"
}

cmd_init() {
    need_sudo
    ensure_config_dir
    hdr "custkal scope-firewall — initial setup"

    # Parse optional --scope-file / --block-file flags
    local scope_file="" block_file=""
    while (( $# )); do
        case "$1" in
            --scope-file) scope_file="$2"; shift 2 ;;
            --block-file) block_file="$2"; shift 2 ;;
            *) err "unknown init flag: $1"; exit 2 ;;
        esac
    done

    local existing_engagement
    existing_engagement="$(engagement_label)"
    local eng
    read -r -p "Engagement name [$existing_engagement]: " eng
    [[ -z "$eng" && "$existing_engagement" != "(unset)" ]] && eng="$existing_engagement"
    if [[ -n "$eng" && "$eng" != "(unset)" ]]; then
        printf '%s\n' "$eng" | $SUDO tee "$ENGAGEMENT_FILE" >/dev/null
    fi

    # Helper: read CIDRs from file (one per line, # comments, blank lines OK)
    _read_from_file() {
        local f="$1" label="$2"
        [[ -f "$f" ]] || { err "$label file not found: $f"; exit 1; }
        local -a cidrs=()
        local line
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%%#*}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -z "$line" ]] && continue
            cidrs+=("$line")
        done <"$f"
        (( ${#cidrs[@]} )) && printf '%s\n' "${cidrs[@]}"
    }

    local -a scope=() block=()

    if [[ -n "$scope_file" ]]; then
        mapfile -t scope < <(_read_from_file "$scope_file" "scope")
        echo
        echo "--- Scope (from $scope_file) ---"
        printf '  %s\n' "${scope[@]:-(empty)}"
    else
        cat <<EOF

--- Scope ---
Enter authorized target CIDRs (one per line). Empty line to finish.
This list is informational; it does NOT enforce anything by itself.
EOF
        mapfile -t scope < <(read_cidrs_interactive "scope")
    fi

    if [[ -n "$block_file" ]]; then
        mapfile -t block < <(_read_from_file "$block_file" "blocklist")
        echo
        echo "--- Blocklist (from $block_file) ---"
        printf '  %s\n' "${block[@]:-(empty)}"
    else
        cat <<EOF

--- Blocklist ---
Enter CIDRs you MUST NEVER touch. These will be blocked at the kernel firewall.
Typical examples: mgmt networks, ICS/OT, executive devices, out-of-scope prod.
Empty line to finish.
EOF
        mapfile -t block < <(read_cidrs_interactive "block")
    fi

    # Validate file-sourced entries (interactive entries were already validated)
    if [[ -n "$scope_file" && ${#scope[@]} -gt 0 ]]; then
        validate_cidrs_or_die "${scope[@]}"
    fi
    if [[ -n "$block_file" && ${#block[@]} -gt 0 ]]; then
        validate_cidrs_or_die "${block[@]}"
    fi

    cat <<EOF

--- Summary ---
Engagement: ${eng:-(unset)}
Scope     : ${#scope[@]} entr$([[ ${#scope[@]} -eq 1 ]] && echo y || echo ies)
EOF
    (( ${#scope[@]} )) && printf '  %s\n' "${scope[@]}"
    cat <<EOF
Blocklist : ${#block[@]} entr$([[ ${#block[@]} -eq 1 ]] && echo y || echo ies)  ${C_RED}(will be REJECTED by iptables)${C_RESET}
EOF
    (( ${#block[@]} )) && printf '  %s\n' "${block[@]}"

    echo
    local reply
    read -r -p "Write config and apply firewall rules now? [Y/n] " reply
    [[ -z "$reply" || "$reply" =~ ^[Yy] ]] || { warn "aborted — no changes made"; exit 0; }

    if (( ${#scope[@]} )); then
        {
            echo "# custkal scope — authorized CIDRs"
            echo "# engagement: ${eng:-(unset)}"
            echo "# created: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
            printf '%s\n' "${scope[@]}"
        } | write_entries "$SCOPE_FILE"
    fi

    if (( ${#block[@]} )); then
        {
            echo "# custkal blocklist — must-never-touch CIDRs"
            echo "# engagement: ${eng:-(unset)}"
            echo "# created: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
            printf '%s\n' "${block[@]}"
        } | write_entries "$BLOCK_FILE"
    fi

    apply_blocklist

    echo
    read -r -p "Persist firewall rules across reboots? [Y/n] " reply
    if [[ -z "$reply" || "$reply" =~ ^[Yy] ]]; then
        persist_enable
    else
        warn "rules will NOT survive a reboot — re-run 'apply' or use 'persist-enable' later"
    fi

    cmd_status
}

#=======================================================================
# Dispatchers
#=======================================================================

cmd_scope() {
    local action="${1:-list}"; shift || true
    case "$action" in
        list|ls|show|"")
            print_list "$SCOPE_FILE" "scope"
            ;;
        add)
            (( $# )) || { err "usage: scope add CIDR [CIDR...]"; exit 2; }
            validate_cidrs_or_die "$@"
            ensure_config_dir
            add_entries_to_file "$SCOPE_FILE" "$@"
            ok "added ${#@} entr$([[ ${#@} -eq 1 ]] && echo y || echo ies) to scope"
            ;;
        rm|remove|del)
            (( $# )) || { err "usage: scope rm CIDR [CIDR...]"; exit 2; }
            remove_entries_from_file "$SCOPE_FILE" "$@"
            ok "removed from scope: $*"
            ;;
        clear)
            $SUDO : >"$SCOPE_FILE"
            ok "scope cleared"
            ;;
        *)
            err "unknown scope action: $action"; exit 2 ;;
    esac
}

cmd_block() {
    local action="${1:-list}"; shift || true
    case "$action" in
        list|ls|show|"")
            print_list "$BLOCK_FILE" "blocklist"
            ;;
        add)
            (( $# )) || { err "usage: block add CIDR [CIDR...]"; exit 2; }
            validate_cidrs_or_die "$@"
            need_sudo
            ensure_config_dir
            add_entries_to_file "$BLOCK_FILE" "$@"
            apply_blocklist
            ;;
        rm|remove|del)
            (( $# )) || { err "usage: block rm CIDR [CIDR...]"; exit 2; }
            need_sudo
            remove_entries_from_file "$BLOCK_FILE" "$@"
            apply_blocklist
            ;;
        clear)
            need_sudo
            $SUDO : >"$BLOCK_FILE"
            apply_blocklist
            ok "blocklist cleared and enforcement refreshed"
            ;;
        *)
            err "unknown block action: $action"; exit 2 ;;
    esac
}

cmd_check() {
    (( $# )) || { err "usage: check IP|CIDR|- |file"; exit 2; }
    local -a scope_entries block_entries
    mapfile -t scope_entries < <(read_entries "$SCOPE_FILE")
    mapfile -t block_entries < <(read_entries "$BLOCK_FILE")

    check_one() {
        local t="$1"
        if ! ip_or_cidr_family "$t" >/dev/null; then
            printf '  %s%-40s%s  invalid (not an IP or CIDR)\n' "$C_RED" "$t" "$C_RESET"
            return
        fi
        local in_scope="no" blocked="no"
        (( ${#scope_entries[@]} )) && ip_in_cidrs "$t" "${scope_entries[@]}" && in_scope="yes"
        (( ${#block_entries[@]} )) && ip_in_cidrs "$t" "${block_entries[@]}" && blocked="yes"

        local color tag
        if [[ "$blocked" == "yes" ]]; then
            color="$C_RED"; tag="BLOCKED"
        elif [[ "$in_scope" == "yes" ]]; then
            color="$C_GRN"; tag="in-scope"
        else
            color="$C_YLW"; tag="out-of-scope"
        fi
        printf '  %s%-40s  %-12s%s  (scope=%s, blocked=%s)\n' \
            "$color" "$t" "$tag" "$C_RESET" "$in_scope" "$blocked"
    }

    local arg t
    for arg in "$@"; do
        if [[ "$arg" == "-" ]]; then
            while IFS= read -r t; do
                t="${t%% *}"; t="${t%%	*}"; t="${t#"${t%%[![:space:]]*}"}"
                [[ -z "$t" || "${t:0:1}" == "#" ]] && continue
                check_one "$t"
            done
        elif [[ -f "$arg" ]]; then
            while IFS= read -r t; do
                t="${t%% *}"; t="${t%%	*}"; t="${t#"${t%%[![:space:]]*}"}"
                [[ -z "$t" || "${t:0:1}" == "#" ]] && continue
                check_one "$t"
            done <"$arg"
        else
            check_one "$arg"
        fi
    done
}

cmd_engagement() {
    if (( $# == 0 )); then
        engagement_label
    else
        ensure_config_dir
        printf '%s\n' "$1" | $SUDO tee "$ENGAGEMENT_FILE" >/dev/null
        ok "engagement set to: $1"
    fi
}

usage() {
    sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

main() {
    local sub="${1:-help}"; shift || true
    case "$sub" in
        init)               cmd_init "$@" ;;
        scope)              cmd_scope "$@" ;;
        block)              cmd_block "$@" ;;
        apply)              need_sudo; apply_blocklist ;;
        flush)
            need_sudo
            if [[ "${1:-}" != "--yes" ]]; then
                read -r -p "Remove all CUSTKAL_BLOCK enforcement from the firewall? [y/N] " r
                [[ "$r" =~ ^[Yy] ]] || { warn "aborted"; exit 0; }
            fi
            flush_firewall
            ;;
        status|show)        cmd_status ;;
        check)              cmd_check "$@" ;;
        engagement)         cmd_engagement "$@" ;;
        persist-enable)     persist_enable ;;
        persist-disable)    persist_disable ;;
        version|-v|--version) echo "kali-scope-firewall $VERSION" ;;
        help|-h|--help|"")  usage ;;
        *) err "unknown subcommand: $sub"; exit 2 ;;
    esac
}

main "$@"
