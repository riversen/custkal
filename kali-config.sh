#!/usr/bin/env bash
#
# kali-config.sh — Kali Linux pentesting environment configuration
#
# Configures:
#   • Passwordless sudo for PENTEST_USER
#   • Terminal (qterminal + Kanagawa, transparency off; GNOME fallback)
#   • Screensaver / lock / DPMS disabled (GNOME, XFCE, X11)
#   • zsh + oh-my-zsh (NO theme — custom PROMPT) + autosuggestions,
#     syntax-highlighting, history-substring-search
#   • UTC-timestamped prompt; huge timestamped history
#   • Automatic session logging via `script` (modern flags, hardened guards)
#   • Log rotation (gzip >7d, delete >365d) run at most once/day in background
#   • tmux, vim, git baseline configs
#   • Engagement directory template + `new-engagement` helper
#   • SSH ed25519 key (if absent)
#   • Desktop background → black (XFCE + GNOME fallback)
#
# Usage:
#   ./kali-config.sh                           # run as pentest user
#   PENTEST_USER=bob ./kali-config.sh          # override user
#   DRY_RUN=1 ./kali-config.sh                 # show actions, apply nothing
#   ./kali-config.sh --step zshrc              # run a single step
#   ./kali-config.sh --skip terminal,background
#   ./kali-config.sh --list                    # list step names
#
# Companion: kali-pentest-tools.sh — installs Go/Rust/pipx pentest tools.

set -Eo pipefail

#=======================================================================
# Config + helpers
#=======================================================================

SCRIPT_NAME="$(basename "$0")"
SCRIPT_START_TS="$(date -u +%Y%m%dT%H%M%SZ)"
SELF_LOG="/tmp/${SCRIPT_NAME%.sh}.${SCRIPT_START_TS}.log"

if [[ $EUID -eq 0 ]]; then
    SUDO=""
    PENTEST_USER="${PENTEST_USER:-root}"
else
    SUDO="sudo"
    PENTEST_USER="${PENTEST_USER:-$USER}"
fi

if [[ "$PENTEST_USER" == "root" ]]; then
    PENTEST_HOME="/root"
else
    PENTEST_HOME="$(getent passwd "$PENTEST_USER" 2>/dev/null | cut -d: -f6)"
    PENTEST_HOME="${PENTEST_HOME:-/home/$PENTEST_USER}"
fi

DRY_RUN="${DRY_RUN:-0}"
KEEP_BACKUPS="${KEEP_BACKUPS:-3}"

ALL_STEPS=(
    sudoers essentials terminal desktop_lock
    zsh_user zshrc_user zsh_root zshrc_root
    dotfiles engagement background apt_upgrade
)
RUN_STEPS=("${ALL_STEPS[@]}")
SKIP_STEPS=()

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
step() { printf '\n%s── [%s] %s%s\n' "$C_BOLD$C_CYN" "$1" "$2" "$C_RESET" | tee -a "$SELF_LOG"; }

on_error() {
    err "failed at line $1: $2"
    err "self-log: $SELF_LOG"
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR

ensure_user_exists() {
    getent passwd "$PENTEST_USER" >/dev/null || {
        err "user '$PENTEST_USER' does not exist. Set PENTEST_USER= and retry."
        exit 1
    }
}

backup_file() {
    local f="$1"
    [[ -f "$f" ]] || return 0
    cp -a "$f" "${f}.backup.${SCRIPT_START_TS}"
    # prune old backups, keep most recent $KEEP_BACKUPS
    # shellcheck disable=SC2012
    ls -1t "${f}.backup."* 2>/dev/null \
        | tail -n +$((KEEP_BACKUPS + 1)) \
        | xargs -r rm --
}

apt_install() {
    local want=("$@") need=() p
    for p in "${want[@]}"; do
        dpkg -s "$p" &>/dev/null || need+=("$p")
    done
    (( ${#need[@]} )) && $SUDO apt-get install -y --no-install-recommends "${need[@]}"
}

run_as_user() {
    # Execute a command as $PENTEST_USER from wherever we are
    if [[ "$PENTEST_USER" == "$USER" ]] || [[ "$PENTEST_USER" == "root" && $EUID -eq 0 ]]; then
        "$@"
    else
        $SUDO -u "$PENTEST_USER" -H "$@"
    fi
}

#=======================================================================
# CLI
#=======================================================================

usage() {
    sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
    echo
    echo "Available steps: ${ALL_STEPS[*]}"
    exit 0
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --step)
                IFS=',' read -r -a RUN_STEPS <<<"$2"; shift 2 ;;
            --skip)
                IFS=',' read -r -a SKIP_STEPS <<<"$2"; shift 2 ;;
            --dry-run)  DRY_RUN=1; shift ;;
            --list)     printf '%s\n' "${ALL_STEPS[@]}"; exit 0 ;;
            -h|--help)  usage ;;
            *) err "unknown arg: $1"; exit 2 ;;
        esac
    done
}

should_run() {
    local s="$1" x
    # explicit RUN_STEPS list (possibly subset of ALL_STEPS)
    local found=0
    for x in "${RUN_STEPS[@]}"; do [[ "$x" == "$s" ]] && found=1 && break; done
    (( found )) || return 1
    for x in "${SKIP_STEPS[@]}"; do [[ "$x" == "$s" ]] && return 1; done
    return 0
}

#=======================================================================
# STEP: sudoers — passwordless sudo for PENTEST_USER
#=======================================================================

step_sudoers() {
    step sudoers "passwordless sudo for '$PENTEST_USER'"
    if [[ "$PENTEST_USER" == "root" ]]; then
        warn "skipping — target is root"; return 0
    fi
    ensure_user_exists

    local f="/etc/sudoers.d/${PENTEST_USER}-nopasswd"
    [[ "$DRY_RUN" == "1" ]] && { log "DRY: write $f"; return 0; }

    $SUDO rm -f "$f"
    echo "$PENTEST_USER ALL=(ALL:ALL) NOPASSWD: ALL" | $SUDO tee "$f" >/dev/null
    $SUDO chmod 0440 "$f"

    if $SUDO visudo -c -f "$f" &>/dev/null; then
        ok "sudoers OK ($f)"
    else
        err "sudoers validation failed; removing"
        $SUDO rm -f "$f"
        return 1
    fi
}

#=======================================================================
# STEP: essentials — install base CLI utilities
#=======================================================================

step_essentials() {
    step essentials "CLI utilities, shells, editors, clipboard tools"
    [[ "$DRY_RUN" == "1" ]] && { log "DRY: apt update + install essentials"; return 0; }

    $SUDO apt-get update -qq || warn "apt update had issues"
    apt_install \
        zsh tmux vim neovim git curl wget ca-certificates gnupg \
        ripgrep fd-find bat jq fzf zoxide direnv \
        xclip xsel wl-clipboard \
        htop tree ncdu pv rlwrap age pipx tealdeer \
        dnsutils whois iputils-tracepath mtr-tiny net-tools bsdmainutils \
        python3-venv python3-pip \
        build-essential pkg-config libssl-dev \
        bsdutils util-linux
    ok "essentials installed"
}

#=======================================================================
# STEP: terminal — qterminal Kanagawa + GNOME fallback
#=======================================================================

step_terminal() {
    step terminal "qterminal Kanagawa + transparency off"
    local cfg="$PENTEST_HOME/.config/qterminal.org/qterminal.ini"
    local dir="$PENTEST_HOME/.config/qterminal.org"
    local schemes="$dir/color-schemes"

    run_as_user mkdir -p "$dir" "$schemes"

    if [[ -f "$cfg" ]]; then
        backup_file "$cfg"
        if grep -q '^TerminalTransparency=' "$cfg"; then
            sed -i 's/^TerminalTransparency=.*/TerminalTransparency=0/' "$cfg"
        elif grep -q '^\[General\]' "$cfg"; then
            sed -i '/^\[General\]/a TerminalTransparency=0' "$cfg"
        else
            printf '[General]\nTerminalTransparency=0\n\n%s\n' "$(cat "$cfg")" >"$cfg.new"
            mv "$cfg.new" "$cfg"
        fi
        sed -i '/^colorScheme=/d' "$cfg"
        sed -i '/^\[General\]/a colorScheme=Kanagawa' "$cfg"
    else
        run_as_user tee "$cfg" >/dev/null <<'EOF'
[General]
TerminalTransparency=0
colorScheme=Kanagawa

[MainWindow]
ApplicationTransparency=0
EOF
    fi
    ok "qterminal configured"

    local kanagawa="$schemes/Kanagawa.colorscheme"
    if [[ ! -f "$kanagawa" ]]; then
        run_as_user tee "$kanagawa" >/dev/null <<'EOF'
[Background]
Color=#1f1f28
[BackgroundIntense]
Color=#16161d
[Foreground]
Color=#dcd7ba
[ForegroundIntense]
Color=#c8c093
[Color0]
Color=#090618
[Color0Intense]
Color=#727169
[Color1]
Color=#c34043
[Color1Intense]
Color=#e82424
[Color2]
Color=#76946a
[Color2Intense]
Color=#98bb6c
[Color3]
Color=#c0a36e
[Color3Intense]
Color=#e6c384
[Color4]
Color=#7e9cd8
[Color4Intense]
Color=#7fb4ca
[Color5]
Color=#957fb8
[Color5Intense]
Color=#938aa9
[Color6]
Color=#6a9589
[Color6Intense]
Color=#7aa89f
[Color7]
Color=#c8c093
[Color7Intense]
Color=#dcd7ba
EOF
        ok "Kanagawa scheme created"
    fi

    # GNOME Terminal fallback
    if command -v gsettings &>/dev/null; then
        local profile
        profile="$(gsettings get org.gnome.Terminal.ProfilesList default 2>/dev/null | tr -d "'")" || true
        if [[ -n "${profile:-}" ]]; then
            gsettings set "org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:${profile}/" \
                use-transparent-background false 2>/dev/null || true
        fi
    fi
}

#=======================================================================
# STEP: desktop_lock — disable screensaver/lock/DPMS
#=======================================================================

step_desktop_lock() {
    step desktop_lock "disable screensaver / lock / DPMS"
    local safe='gsettings set'

    local schemas=(
        "org.gnome.desktop.screensaver idle-activation-enabled false"
        "org.gnome.desktop.screensaver lock-enabled false"
        "org.gnome.desktop.screensaver lock-delay 0"
        "org.gnome.desktop.lockdown disable-lock-screen true"
        "org.gnome.desktop.session idle-delay 0"
        "org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing'"
        "org.gnome.settings-daemon.plugins.power sleep-inactive-battery-type 'nothing'"
        "org.gnome.settings-daemon.plugins.power sleep-inactive-ac-timeout 0"
        "org.gnome.settings-daemon.plugins.power sleep-inactive-battery-timeout 0"
    )
    local line
    for line in "${schemas[@]}"; do
        eval "$safe $line" 2>/dev/null || true
    done

    if command -v xfconf-query &>/dev/null; then
        xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/blank-on-ac      -s 0     2>/dev/null || true
        xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/blank-on-battery -s 0     2>/dev/null || true
        xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/dpms-enabled     -s false 2>/dev/null || true
        xfconf-query -c xfce4-screensaver   -p /saver/enabled                        -s false 2>/dev/null || true
        xfconf-query -c xfce4-session       -p /general/LockCommand                  -s ""    2>/dev/null || true
    fi

    if command -v xset &>/dev/null; then
        xset s off      2>/dev/null || true
        xset s noblank  2>/dev/null || true
        xset -dpms      2>/dev/null || true
    fi

    # Persist xset via ~/.profile
    local profile="$PENTEST_HOME/.profile"
    if ! grep -q 'kali-config: xset' "$profile" 2>/dev/null; then
        run_as_user tee -a "$profile" >/dev/null <<'EOF'

# kali-config: xset — keep display awake
if command -v xset &>/dev/null && [[ -n "$DISPLAY" ]]; then
    xset s off      2>/dev/null
    xset s noblank  2>/dev/null
    xset -dpms      2>/dev/null
fi
EOF
    fi
    ok "screensaver / lock / DPMS disabled"
}

#=======================================================================
# STEP: zsh_user — ensure zsh + oh-my-zsh + plugins for PENTEST_USER
#=======================================================================

install_omz_and_plugins() {
    # $1 = home dir (must be writable by current effective user in this subshell)
    local home="$1"
    export HOME="$home"
    if [[ ! -d "$home/.oh-my-zsh" ]]; then
        sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" \
            "" --unattended --keep-zshrc >/dev/null 2>&1 || true
    fi
    local custom="$home/.oh-my-zsh/custom/plugins"
    mkdir -p "$custom"
    local plug
    for plug in zsh-autosuggestions zsh-syntax-highlighting zsh-history-substring-search; do
        if [[ ! -d "$custom/$plug" ]]; then
            git clone --depth 1 "https://github.com/zsh-users/$plug" "$custom/$plug" \
                >/dev/null 2>&1 || true
        else
            git -C "$custom/$plug" pull --quiet --ff-only 2>/dev/null || true
        fi
    done
}

set_default_shell() {
    local user="$1" shell_path
    shell_path="$(command -v zsh)"
    [[ -z "$shell_path" ]] && { warn "zsh not found on PATH"; return 1; }
    grep -qxF "$shell_path" /etc/shells \
        || echo "$shell_path" | $SUDO tee -a /etc/shells >/dev/null
    local current
    current="$(getent passwd "$user" | cut -d: -f7)"
    if [[ "$current" != "$shell_path" ]]; then
        $SUDO chsh -s "$shell_path" "$user" && ok "zsh set as default shell for $user"
    else
        ok "$user already using zsh"
    fi
}

step_zsh_user() {
    step zsh_user "zsh + oh-my-zsh + plugins for '$PENTEST_USER'"
    [[ "$PENTEST_USER" == "root" ]] && { warn "skipping; use zsh_root for root"; return 0; }
    ensure_user_exists
    apt_install zsh git curl

    # Run the install as the target user so file perms are correct
    export -f install_omz_and_plugins
    run_as_user bash -c "install_omz_and_plugins \"$PENTEST_HOME\""
    ok "oh-my-zsh + plugins ready for $PENTEST_USER"

    set_default_shell "$PENTEST_USER"
}

#=======================================================================
# STEP: zshrc_user — write managed .zshrc for PENTEST_USER
#=======================================================================

write_zshrc() {
    # $1 = target path
    local target="$1"
    cat >"$target" <<'ZSHRC_EOF'
# ~/.zshrc — managed by kali-config.sh
# Custom edits: add them BELOW the "USER CUSTOMIZATIONS" marker at the bottom.

# ========== oh-my-zsh ==========
export ZSH="$HOME/.oh-my-zsh"
ZSH_THEME=""   # intentionally empty — we set PROMPT manually below
plugins=(
    git sudo extract tmux docker kubectl
    colored-man-pages command-not-found
    history-substring-search
    zsh-autosuggestions
    zsh-syntax-highlighting     # keep LAST
)
[[ -f "$ZSH/oh-my-zsh.sh" ]] && source "$ZSH/oh-my-zsh.sh"

# ========== History ==========
HISTFILE="$HOME/.zsh_history"
HISTSIZE=1000000
SAVEHIST=1000000
HIST_STAMPS="yyyy-mm-dd"
setopt EXTENDED_HISTORY SHARE_HISTORY INC_APPEND_HISTORY \
       HIST_IGNORE_SPACE HIST_VERIFY HIST_REDUCE_BLANKS \
       HIST_IGNORE_ALL_DUPS

# ========== Environment ==========
export TZ=UTC
export EDITOR="${EDITOR:-vim}"
export VISUAL="$EDITOR"
export PAGER="${PAGER:-less}"
export LESS="-R -M -i"
export GOPATH="$HOME/go"

typeset -U path
path=(
    "$HOME/.local/bin"
    "$HOME/go/bin"
    "$HOME/.cargo/bin"
    "/usr/local/go/bin"
    $path
)
export PATH

# ========== Prompt (UTC timestamp; no theme) ==========
setopt PROMPT_SUBST
if [[ $EUID -eq 0 ]]; then
    PROMPT='%F{245}[%D{%Y-%m-%d %H:%M:%S UTC}]%f %F{red}%n@%m%f:%F{blue}%~%f %F{red}#%f '
else
    PROMPT='%F{245}[%D{%Y-%m-%d %H:%M:%S UTC}]%f %F{green}%n@%m%f:%F{blue}%~%f %F{green}$%f '
fi

# RPROMPT shows [$ENGAGEMENT] in yellow when set, empty otherwise.
# Uses a precmd hook because nesting %F{...} inside ${ENGAGEMENT:+...}
# breaks zsh's prompt expander (renders literal brace characters).
autoload -Uz add-zsh-hook
_kali_engagement_rprompt() {
    if [[ -n "$ENGAGEMENT" ]]; then
        RPROMPT="%F{yellow}[${ENGAGEMENT}]%f"
    else
        RPROMPT=""
    fi
}
add-zsh-hook precmd _kali_engagement_rprompt

# ========== Aliases ==========
command -v batcat &>/dev/null && alias bat='batcat'
command -v fdfind &>/dev/null && alias fd='fdfind'
alias ll='ls -lah --color=auto'
alias la='ls -A --color=auto'
alias l='ls -CF --color=auto'
alias grep='grep --color=auto'
alias egrep='grep -E --color=auto'
alias ..='cd ..'
alias ...='cd ../..'
alias utc='date -u +"%Y-%m-%d %H:%M:%S UTC"'
alias httpserv='python3 -m http.server'
alias myip='curl -s https://api.ipify.org && echo'
alias ports='ss -tulpn'
alias vi='vim'

# ========== Tool integrations ==========
command -v zoxide &>/dev/null && eval "$(zoxide init zsh)"
command -v direnv &>/dev/null && eval "$(direnv hook zsh)"
if command -v fzf &>/dev/null; then
    for f in /usr/share/doc/fzf/examples/key-bindings.zsh \
             /usr/share/doc/fzf/examples/completion.zsh; do
        [[ -f "$f" ]] && source "$f"
    done
fi

# history-substring-search up/down
bindkey '^[[A' history-substring-search-up
bindkey '^[[B' history-substring-search-down

# ========== Functions ==========
mkcd() { mkdir -p -- "$1" && cd -- "$1"; }

new-engagement() {
    local name="${1:?usage: new-engagement <client-slug>}"
    local dir="$HOME/engagements/${name}-$(date -u +%Y%m%d)"
    if [[ ! -d "$dir" ]]; then
        [[ -d "$HOME/engagements/_template" ]] || {
            echo "no template at ~/engagements/_template"; return 1; }
        cp -a "$HOME/engagements/_template" "$dir"
    fi
    export ENGAGEMENT="$name" ENGAGEMENT_DIR="$dir"
    cd "$dir" || return
    print -P "→ %F{yellow}engagement=$name%f  dir=$dir"
}

list-engagements() {
    ls -1 "$HOME/engagements" 2>/dev/null | grep -v '^_template$' || true
}

# ========== Log rotation (background, ≤ once/day) ==========
_kali_rotate_logs() {
    local marker="$HOME/.cache/kali-log-rotate"
    mkdir -p "${marker%/*}"
    local now last
    now=$(date +%s)
    last=$(stat -c %Y "$marker" 2>/dev/null || echo 0)
    (( now - last > 86400 )) || return 0
    find "$HOME/scriptlogs" -type f -name '*.log' -mtime +7 ! -name '*.gz' \
        -exec gzip -9 {} + 2>/dev/null
    find "$HOME/scriptlogs" -type f -mtime +365 -delete 2>/dev/null
    touch "$marker"
}
_kali_rotate_logs &!

# ========== Session logging — opt-in ==========
# Earlier versions wrapped every interactive shell in `script(1)` via
# `exec script ...`. That made the shell a single point of failure: any
# PTY/SSH/util-linux quirk that upsets `script` freezes the whole shell.
# So auto-wrap is disabled. Start logging manually with `log-session`,
# or use tmux `prefix + H` for per-pane plaintext logging (more robust).
#
# To auto-start logging on every shell anyway, add this to the USER
# CUSTOMIZATIONS section at the bottom of this file:
#     [[ -z "$KALI_SCRIPT_SESSION" ]] && export KALI_SCRIPT_SESSION=1 && log-session

log-session() {
    if [[ -n "$KALI_SCRIPT_SESSION" ]]; then
        echo "already logging this session (KALI_SCRIPT_SESSION=$KALI_SCRIPT_SESSION)" >&2
        return 1
    fi
    command -v script &>/dev/null || { echo "script(1) not installed" >&2; return 1; }
    local logdir="$HOME/scriptlogs"
    mkdir -p "$logdir" && chmod 700 "$logdir"
    local ts="$(date -u +%Y%m%dT%H%M%SZ)-$$"
    local logfile="$logdir/session_${ts}.log"
    local timingfile="$logdir/session_${ts}.timing"
    print -P "%F{245}📝 logging to:%f $logfile"
    print -P "%F{245}   replay:%f  scriptreplay --log-timing=$timingfile --log-out=$logfile"
    print -P "%F{245}   end with:%f exit"
    echo
    KALI_SCRIPT_SESSION="$ts" script -q --log-out "$logfile" --log-timing "$timingfile"
}

# ========== USER CUSTOMIZATIONS ==========
# Add your personal tweaks below this line; they will be preserved on re-run.
ZSHRC_EOF
}

write_zshrc_for() {
    # $1 = home dir, $2 = owning user
    local home="$1" user="$2"
    local target="$home/.zshrc"
    local custom_block=""

    # Preserve anything below the USER CUSTOMIZATIONS marker if present
    if [[ -f "$target" ]] && grep -q 'USER CUSTOMIZATIONS' "$target"; then
        custom_block="$(awk '/USER CUSTOMIZATIONS/{flag=1; next} flag' "$target")"
    fi

    backup_file "$target"
    local tmp; tmp="$(mktemp)"
    write_zshrc "$tmp"
    if [[ -n "$custom_block" ]]; then
        printf '\n%s\n' "$custom_block" >>"$tmp"
    fi

    install -o "$user" -g "$(id -gn "$user")" -m 0644 "$tmp" "$target"
    rm -f "$tmp"
}

step_zshrc_user() {
    step zshrc_user "write managed .zshrc for '$PENTEST_USER'"
    [[ "$PENTEST_USER" == "root" ]] && { warn "skipping; use zshrc_root for root"; return 0; }
    [[ "$DRY_RUN" == "1" ]] && { log "DRY: write $PENTEST_HOME/.zshrc"; return 0; }
    write_zshrc_for "$PENTEST_HOME" "$PENTEST_USER"
    ok ".zshrc written for $PENTEST_USER"
}

#=======================================================================
# STEP: zsh_root / zshrc_root
#=======================================================================

step_zsh_root() {
    step zsh_root "zsh + oh-my-zsh + plugins for root"
    apt_install zsh git curl
    $SUDO bash -c "$(declare -f install_omz_and_plugins); install_omz_and_plugins /root"
    ok "oh-my-zsh + plugins ready for root"
    set_default_shell "root"
}

step_zshrc_root() {
    step zshrc_root "write managed .zshrc for root"
    [[ "$DRY_RUN" == "1" ]] && { log "DRY: write /root/.zshrc"; return 0; }

    local tmp; tmp="$(mktemp)"
    write_zshrc "$tmp"

    # Preserve existing root customizations
    if $SUDO test -f /root/.zshrc && $SUDO grep -q 'USER CUSTOMIZATIONS' /root/.zshrc; then
        $SUDO awk '/USER CUSTOMIZATIONS/{flag=1; next} flag' /root/.zshrc >>"$tmp"
    fi

    $SUDO cp -a --preserve=timestamps /root/.zshrc "/root/.zshrc.backup.${SCRIPT_START_TS}" 2>/dev/null || true
    $SUDO install -o root -g root -m 0644 "$tmp" /root/.zshrc
    rm -f "$tmp"

    # Prune old root backups
    $SUDO bash -c "ls -1t /root/.zshrc.backup.* 2>/dev/null | tail -n +$((KEEP_BACKUPS + 1)) | xargs -r rm --"
    ok ".zshrc written for root"
}

#=======================================================================
# STEP: dotfiles — tmux, vim, git baseline, SSH key
#=======================================================================

write_tmux_conf() {
    cat <<'EOF'
# ~/.tmux.conf — managed by kali-config.sh

set -g default-terminal "tmux-256color"
set -ga terminal-overrides ",xterm-256color:Tc,*:Tc"
setw -g xterm-keys on

set -g mouse on
set -g history-limit 500000
set -g base-index 1
setw -g pane-base-index 1
set -g renumber-windows on
set -g escape-time 10
set -g focus-events on
set -sg repeat-time 600
set -g default-command "${SHELL}"

# Status
set -g status-interval 5
set -g status-style 'bg=black fg=green'
set -g status-left  '#[fg=cyan,bold]#S #[default]| '
set -g status-left-length 40
set -g status-right '#[fg=yellow]#{?ENGAGEMENT,[#{ENGAGEMENT}] ,}#[fg=cyan]%Y-%m-%d %H:%M:%S UTC'
set -g status-right-length 60
setw -g clock-mode-style 24

# Splits keep CWD
bind | split-window -h -c "#{pane_current_path}"
bind - split-window -v -c "#{pane_current_path}"
bind c new-window      -c "#{pane_current_path}"

# Vim-style pane navigation
bind -n M-h select-pane -L
bind -n M-j select-pane -D
bind -n M-k select-pane -U
bind -n M-l select-pane -R

# Window navigation
bind -n M-H previous-window
bind -n M-L next-window

# Reload
bind r source-file ~/.tmux.conf \; display "tmux.conf reloaded"

# vi copy mode + system clipboard (xclip)
setw -g mode-keys vi
bind -T copy-mode-vi v send -X begin-selection
bind -T copy-mode-vi y send -X copy-pipe-and-cancel 'xclip -selection clipboard -in'

# Toggle per-pane text logging (evidence; complements outer script(1))
bind-key H pipe-pane -o "exec cat >>$HOME/scriptlogs/tmux-#S-#I-#P.log" \; \
           display-message 'Toggled logging: ~/scriptlogs/tmux-#S-#I-#P.log'
EOF
}

write_vimrc() {
    cat <<'EOF'
" ~/.vimrc — managed by kali-config.sh

set nocompatible
syntax on
filetype plugin indent on

set number relativenumber
set cursorline ruler showcmd laststatus=2
set scrolloff=5 sidescrolloff=8

set expandtab tabstop=4 shiftwidth=4 softtabstop=4
set autoindent smartindent

set ignorecase smartcase incsearch hlsearch
set wildmenu wildmode=longest:full,full
set history=10000

set hidden autoread
set backspace=indent,eol,start
set clipboard=unnamedplus
set mouse=a
set splitbelow splitright
set termguicolors
set updatetime=300

" Persistent undo/backup/swap
set undofile
for d in ['undo', 'backup', 'swap']
  let s:p = expand('~/.vim/') . d
  if !isdirectory(s:p) | call mkdir(s:p, 'p') | endif
endfor
set undodir=~/.vim/undo//
set backupdir=~/.vim/backup//
set directory=~/.vim/swap//

" Strip trailing whitespace on save (except markdown)
autocmd BufWritePre * if &ft !~# 'markdown' | %s/\s\+$//e | endif

" Leader mappings
let mapleader = " "
nnoremap <Esc><Esc> :nohlsearch<CR>
nnoremap <leader>w :w<CR>
nnoremap <leader>q :q<CR>
nnoremap <leader>p "+p
vnoremap <leader>y "+y
EOF
}

write_gitignore_global() {
    cat <<'EOF'
# Global gitignore — managed by kali-config.sh
*.swp
*.swo
.DS_Store
Thumbs.db
__pycache__/
*.pyc
*.pyo
.env
.envrc
.venv/
venv/
node_modules/
target/
*.log
*.timing
scriptlogs/
.idea/
.vscode/
EOF
}

configure_git() {
    local user="$1" home="$2"
    run_as_user git config --global init.defaultBranch main
    run_as_user git config --global pull.rebase true
    run_as_user git config --global rebase.autoStash true
    run_as_user git config --global core.excludesfile "$home/.gitignore_global"
    run_as_user git config --global alias.lol "log --oneline --graph --decorate --all"
    run_as_user git config --global alias.st  "status -sb"
    run_as_user git config --global alias.co  "checkout"
    run_as_user git config --global alias.cm  "commit -m"
    run_as_user git config --global color.ui auto
}

ensure_ssh_key() {
    local home="$1" user="$2"
    local keyfile="$home/.ssh/id_ed25519"
    run_as_user mkdir -p "$home/.ssh"
    run_as_user chmod 700 "$home/.ssh"
    if [[ ! -f "$keyfile" ]]; then
        run_as_user ssh-keygen -t ed25519 -N '' -f "$keyfile" \
            -C "${user}@$(hostname)-${SCRIPT_START_TS}" >/dev/null
        ok "generated ed25519 SSH key for $user"
    else
        ok "$user already has an SSH key"
    fi
}

step_dotfiles() {
    step dotfiles "tmux.conf, vimrc, gitignore_global, SSH key"
    [[ "$DRY_RUN" == "1" ]] && { log "DRY: write tmux/vim/git dotfiles + SSH key"; return 0; }

    local home="$PENTEST_HOME" user="$PENTEST_USER"

    # tmux
    backup_file "$home/.tmux.conf"
    write_tmux_conf | run_as_user tee "$home/.tmux.conf" >/dev/null
    ok "~/.tmux.conf written for $user"

    # vim
    backup_file "$home/.vimrc"
    write_vimrc | run_as_user tee "$home/.vimrc" >/dev/null
    ok "~/.vimrc written for $user"

    # gitignore_global
    backup_file "$home/.gitignore_global"
    write_gitignore_global | run_as_user tee "$home/.gitignore_global" >/dev/null
    configure_git "$user" "$home"
    ok "git baseline configured for $user"

    # SSH key
    ensure_ssh_key "$home" "$user"

    # Same for root if we're not already root
    if [[ "$user" != "root" ]]; then
        backup_file /root/.tmux.conf
        write_tmux_conf | $SUDO tee /root/.tmux.conf >/dev/null
        backup_file /root/.vimrc
        write_vimrc | $SUDO tee /root/.vimrc >/dev/null
        backup_file /root/.gitignore_global
        write_gitignore_global | $SUDO tee /root/.gitignore_global >/dev/null
        $SUDO git config --global init.defaultBranch main
        $SUDO git config --global pull.rebase true
        $SUDO git config --global core.excludesfile /root/.gitignore_global
        $SUDO git config --global alias.lol "log --oneline --graph --decorate --all"
        if ! $SUDO test -f /root/.ssh/id_ed25519; then
            $SUDO mkdir -p /root/.ssh && $SUDO chmod 700 /root/.ssh
            $SUDO ssh-keygen -t ed25519 -N '' -f /root/.ssh/id_ed25519 \
                -C "root@$(hostname)-${SCRIPT_START_TS}" >/dev/null
        fi
        ok "dotfiles + key also provisioned for root"
    fi
}

#=======================================================================
# STEP: engagement — create ~/engagements/_template
#=======================================================================

step_engagement() {
    step engagement "create ~/engagements/_template skeleton"
    local base="$PENTEST_HOME/engagements/_template"
    run_as_user mkdir -p \
        "$base/01-scope" \
        "$base/02-recon/nmap" \
        "$base/02-recon/web" \
        "$base/02-recon/dns" \
        "$base/03-loot/creds" \
        "$base/03-loot/hashes" \
        "$base/04-exploits" \
        "$base/05-evidence/screenshots" \
        "$base/06-reports" \
        "$base/notes"

    local readme="$base/notes/README.md"
    if [[ ! -f "$readme" ]]; then
        run_as_user tee "$readme" >/dev/null <<'EOF'
# Engagement notes

- **Scope:** (paste ROE / scope / RoE exclusions here)
- **Window:** start → end (UTC)
- **Contacts:** client POC, internal lead
- **Comms:** channel / encryption / OOB

## Timeline
- [ ] Kickoff
- [ ] Recon complete
- [ ] Initial findings
- [ ] Draft report
- [ ] Final debrief

## Findings (chronological; promote to report later)

## Tooling deviations from baseline
EOF
    fi

    # Per-engagement .envrc template (direnv)
    local envrc="$base/.envrc"
    if [[ ! -f "$envrc" ]]; then
        run_as_user tee "$envrc" >/dev/null <<'EOF'
# direnv per-engagement config — run `direnv allow` to activate
export ENGAGEMENT="$(basename "$PWD" | sed 's/-[0-9]\{8\}$//')"
export ENGAGEMENT_DIR="$PWD"
# export TARGET_SCOPE="10.0.0.0/16 192.168.0.0/16"
# export HTTPS_PROXY="http://127.0.0.1:8080"
# export NO_PROXY="localhost,127.0.0.1"
EOF
    fi

    ok "engagement template at $base"
    log "Use: new-engagement <client-slug>     (defined in .zshrc)"
}

#=======================================================================
# STEP: background — set desktop to black
#=======================================================================

step_background() {
    step background "desktop background → black"
    [[ "$DRY_RUN" == "1" ]] && { log "DRY: configure xfconf / gsettings"; return 0; }

    if command -v xfconf-query &>/dev/null; then
        local ch=xfce4-desktop
        local -a workspaces
        # On non-XFCE systems (GNOME, KDE, minimal), xfconf-query exists but
        # returns no workspace channels, so grep returns 1 and — combined
        # with `set -Eo pipefail` + ERR trap — produces misleading "failed
        # at line N" output. Trailing `|| true` keeps the pipeline exit 0.
        mapfile -t workspaces < <(
            {
                xfconf-query -c "$ch" -l 2>/dev/null \
                    | grep -E '^/backdrop/screen[0-9]+/monitor[^/]+/workspace[0-9]+/' \
                    | sed -E 's#^(/backdrop/screen[0-9]+/monitor[^/]+/workspace[0-9]+)/.*#\1#' \
                    | sort -u
            } || true
        )
        if (( ${#workspaces[@]} == 0 )); then
            workspaces=(
                /backdrop/screen0/monitor0/workspace0
                /backdrop/screen0/monitorVirtual1/workspace0
                /backdrop/screen0/monitorHDMI-1/workspace0
                /backdrop/screen0/monitoreDP-1/workspace0
            )
        fi
        local ws
        for ws in "${workspaces[@]}"; do
            xfconf-query -c "$ch" -p "$ws/last-image"  -s "" 2>/dev/null \
                || xfconf-query -c "$ch" -p "$ws/last-image"  --create -t string -s "" 2>/dev/null || true
            xfconf-query -c "$ch" -p "$ws/color-style" -s 0 2>/dev/null \
                || xfconf-query -c "$ch" -p "$ws/color-style" --create -t int -s 0 2>/dev/null || true
            xfconf-query -c "$ch" -p "$ws/image-style" -s 0 2>/dev/null \
                || xfconf-query -c "$ch" -p "$ws/image-style" --create -t int -s 0 2>/dev/null || true
            xfconf-query -c "$ch" -p "$ws/rgba1" \
                -t double -t double -t double -t double \
                -s 0.0 -s 0.0 -s 0.0 -s 1.0 2>/dev/null \
                || xfconf-query -c "$ch" -p "$ws/rgba1" --create \
                    -t double -t double -t double -t double \
                    -s 0.0 -s 0.0 -s 0.0 -s 1.0 2>/dev/null || true
        done
        xfdesktop --reload 2>/dev/null || pkill -SIGUSR1 xfdesktop 2>/dev/null || true
        ok "XFCE desktop set to black"
    fi

    if command -v gsettings &>/dev/null; then
        gsettings set org.gnome.desktop.background picture-uri          ''        2>/dev/null || true
        gsettings set org.gnome.desktop.background picture-uri-dark     ''        2>/dev/null || true
        gsettings set org.gnome.desktop.background primary-color        '#000000' 2>/dev/null || true
        gsettings set org.gnome.desktop.background color-shading-type   'solid'   2>/dev/null || true
    fi
}

#=======================================================================
# STEP: apt_upgrade
#=======================================================================

step_apt_upgrade() {
    step apt_upgrade "apt update && apt full-upgrade"
    [[ "$DRY_RUN" == "1" ]] && { log "DRY: apt update + full-upgrade"; return 0; }

    local rc=0

    $SUDO apt-get update || { warn "apt update had issues"; rc=1; }

    # Use `env` rather than a bare VAR=val prefix: bash only treats an
    # assignment as an assignment when it is literally the first word at
    # parse time. With $SUDO empty (running as root) `$SUDO VAR=x cmd`
    # makes bash try to execute "VAR=x" as a command.
    if ! $SUDO env DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y; then
        warn "full-upgrade did not complete"
        warn "  usually a flaky mirror. Pin one and retry:"
        warn "    sudo sed -i 's|http://http.kali.org/kali|http://kali.download/kali|' /etc/apt/sources.list"
        warn "    sudo apt update && sudo apt full-upgrade -y"
        rc=1
    fi

    $SUDO apt-get autoremove -y || true

    if (( rc == 0 )); then
        ok "system updated"
    else
        warn "apt_upgrade finished with errors — system may be partially upgraded"
        return 1
    fi
}

#=======================================================================
# Driver
#=======================================================================

summary() {
    cat <<EOF

${C_BOLD}=== kali-config.sh: done ===${C_RESET}

User:         $PENTEST_USER  (home: $PENTEST_HOME)
Self-log:     $SELF_LOG
Session logs: ~/scriptlogs/      (auto-rotated: gzip >7d, delete >365d)

Next:
  • Reopen your terminal so the new .zshrc + session logger activate.
  • Review ~/.zshrc USER CUSTOMIZATIONS section for your own additions.
  • Run companion to install pentest tools:
        ./kali-pentest-tools.sh
  • Start a new engagement:
        new-engagement acme

Replay a session:
  scriptreplay --log-timing=session_TS.timing --log-out=session_TS.log

Tmux per-pane logging toggle: prefix + H
EOF
}

main() {
    parse_args "$@"

    log "${C_BOLD}kali-config.sh${C_RESET}  user=$PENTEST_USER  home=$PENTEST_HOME  dry-run=$DRY_RUN"
    if [[ $EUID -ne 0 ]]; then
        log "caching sudo credentials..."
        $SUDO -v || { err "sudo required"; exit 1; }
    fi

    # Ensure /root exists
    [[ -d /root ]] || $SUDO mkdir -p /root

    # Create log dirs now so session-logging works on first new shell
    run_as_user mkdir -p "$PENTEST_HOME/scriptlogs"
    run_as_user chmod 700 "$PENTEST_HOME/scriptlogs"
    $SUDO mkdir -p /root/scriptlogs && $SUDO chmod 700 /root/scriptlogs

    local s
    for s in "${RUN_STEPS[@]}"; do
        if should_run "$s"; then
            "step_${s}" || err "step $s returned non-zero"
        fi
    done

    summary
}

main "$@"
