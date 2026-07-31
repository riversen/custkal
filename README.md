# custkal

Setup scripts for a customized Kali Linux pentesting environment.

## Authorized use only

These scripts automate environment setup for **authorized** penetration testing
engagements. The tooling installed by `kali-pentest-tools.sh` (NetExec, Certipy,
Coercer, Rubeus, impacket, ligolo-ng, etc.) is publicly-distributed offensive-
security software. Using it against systems you do not own or do not have
written authorization to test is illegal in most jurisdictions.

## What's in here

| Script | Purpose |
|---|---|
| `kali-config.sh` | Base environment — shell, terminal, session logging, dotfiles, engagement template |
| `kali-pentest-tools.sh` | Pentest tooling — Go/Rust/pipx tools, reference repos, wordlists |
| `kali-nessus-install.sh` | **Optional.** Install Tenable Nessus with license registration |
| `kali-burp-install.sh` | **Optional.** Install Burp Suite Pro, back up / restore licence activation |
| `kali-scope-firewall.sh` | Engagement scope + firewall-enforced IP blocklist |
| `kali-dc-discover.sh` | Find DNS servers and AD Domain Controllers in scope, optionally set resolver |

All are safe to re-run — they check before they write and keep the last few backups.

## Quick start

```bash
git clone https://github.com/<you>/custkal.git
cd custkal

./kali-config.sh            # reopen the terminal after this finishes
./kali-pentest-tools.sh
```

Optional, in any order after the above:

```bash
./kali-nessus-install.sh                   # install Nessus (interactive)
sudo ./kali-scope-firewall.sh init         # define scope + blocklist
```

---

## `kali-config.sh` — base environment

- Passwordless sudo for the pentest user
- qterminal with Kanagawa color scheme, transparency off
- Screensaver / screen-lock / DPMS disabled (GNOME, XFCE, X11 fallback)
- zsh + oh-my-zsh, **no theme** — direct UTC-timestamped `PROMPT`
- Plugins: `zsh-autosuggestions`, `zsh-syntax-highlighting`, `zsh-history-substring-search`
- Huge timestamped history (1M lines, `EXTENDED_HISTORY`)
- Opt-in session logging via `log-session` function (manual — start it when you want to record)
- Background log rotation — gzip > 7 days, delete > 365 days, runs at most once per day
- tmux, vim, and git baseline configs
- Engagement directory template + `new-engagement` helper
- ed25519 SSH key generated if absent
- Desktop background set to solid black (XFCE + GNOME)

## `kali-pentest-tools.sh` — tooling

**Go ecosystem** — ProjectDiscovery stack (nuclei, httpx, subfinder, katana, dnsx, naabu, interactsh, notify), ffuf, gobuster, tomnomnom recon utilities (assetfinder, waybackurls, gau, gf, hakrawler), ligolo-ng agent/proxy.

**Rust** — rustup + stable profile.

**pipx isolated installs** — impacket, NetExec, certipy-ad, bloodyAD, coercer, dploot, pretender, ldapdomaindump, mitm6, donpapi, kerbrute, pypykatz, pywerview, updog.

**Reference repos** cloned to `~/tools/`:

- PayloadsAllTheThings, PEASS-ng, SecLists, nuclei-templates, reconftw
- Rubeus, Certify, BloodHound, impacket
- **gnmap-parser-ng** — gnmap file parser
- **statistically-likely-usernames** — username wordlists (symlinked under `/usr/share/wordlists/`)
- **kerberos_enum_userlists** — Kerberos username wordlists (symlinked under `/usr/share/wordlists/`)

**Wordlists** — `rockyou.txt` decompressed in place; all wordlist repos symlinked under `/usr/share/wordlists/` for drop-in use with `hydra`, `kerbrute`, etc.

**Other** — `msfdb init`, `nuclei -update-templates`.

## `kali-nessus-install.sh` — Tenable Nessus (optional)

Fetches the latest Nessus `.deb` for Debian/amd64 straight from Tenable's public downloads API, installs it, optionally registers it with an activation code, and starts the service.

The very first web-UI visit still needs the admin user to be created by hand — the admin credential is never scripted.

```bash
./kali-nessus-install.sh                              # fully interactive
./kali-nessus-install.sh --deb ./Nessus-10.8.3-*.deb  # use a local .deb
./kali-nessus-install.sh --code XXXX-XXXX-XXXX-XXXX   # non-interactive reg
./kali-nessus-install.sh --no-start                   # install but don't start
./kali-nessus-install.sh -y                           # assume "yes" on all prompts

NESSUS_DEB=/path NESSUS_CODE=XXXX ./kali-nessus-install.sh
```

After install, the Nessus web UI is at **https://localhost:8834/**. Accept the self-signed cert, create the admin user, wait for plugin compilation to finish (~10–30 min the first time).

Useful commands it reminds you of on exit:

```bash
sudo systemctl {start,stop,status,restart} nessusd
sudo /opt/nessus/sbin/nessuscli fetch --register <CODE>
sudo /opt/nessus/sbin/nessuscli update --all
```

## `kali-burp-install.sh` — Burp Suite Professional (optional)

Since Burp **2026.4** PortSwigger ships a single installer for every edition — the edition is decided by what you activate, not what you download. This script fetches and installs the current release, then reminds you to activate Pro.

Activation itself is interactive by design (it contacts PortSwigger and is tied to your account), so it isn't scripted. What *is* scripted is backing up and restoring an already-activated licence, which is how you avoid re-activating on every fresh engagement VM.

```bash
./kali-burp-install.sh                            # fetch latest + install
./kali-burp-install.sh --installer ./burpsuite.sh # use a local installer
./kali-burp-install.sh --version 2026.7.1         # pin a version
./kali-burp-install.sh --dir /opt/BurpSuite       # install location
./kali-burp-install.sh --no-verify                # skip checksum prompt
./kali-burp-install.sh -y                         # assume yes on prompts
```

Installs to `/opt/BurpSuitePro`, symlinked to `/usr/local/bin/burppro`.

After install: run `burppro`, choose **Professional**, paste your licence key from <https://portswigger.net/users/youraccount>.

### Reusing activation across VMs

Activation state lives in `~/.java/.userPrefs/burp/prefs.xml`.

```bash
# Once activated, back it up
./kali-burp-install.sh --backup-prefs ~/burp-prefs.xml

# On the next fresh VM, restore instead of re-activating
./kali-burp-install.sh --restore-prefs ~/burp-prefs.xml
```

That prefs file is a credential. Keep it out of git and out of any engagement directory you hand to a client. Burp licences are per-user and tied to your PortSwigger account.

## `kali-scope-firewall.sh` — engagement scope + hard blocklist

Safety rail: define the IPs/CIDRs that must **never** be touched during an engagement and have them blocked at the kernel firewall so no tool — regardless of typo, shell expansion, or target-file mistake — can reach them.

- **Blocklist is enforced** in iptables (+ ip6tables). A dedicated `CUSTKAL_BLOCK` chain is inserted at the top of `OUTPUT`; every entry gets a rate-limited `LOG` rule (so you can audit attempted hits) followed by a `REJECT` rule.
- **Scope is informational** — used for classification by the `check` subcommand and displayed in `status`.
- **Optionally persisted** across reboots via `iptables-persistent`.
- **0.0.0.0/0 and ::/0 are hard-refused** — you can't accidentally block your entire network.

### First-time setup

```bash
sudo ./kali-scope-firewall.sh init
```

Walks you through:

1. Engagement name
2. Scope CIDRs (authorized targets) — one per line, empty line to finish
3. Blocklist CIDRs (must-never-touch) — same
4. Summary + confirm
5. Apply rules
6. Optionally enable persistence across reboots

### Modify afterwards

```bash
sudo kali-scope-firewall.sh block add 10.0.0.50 192.168.99.0/24
sudo kali-scope-firewall.sh block rm  10.0.0.50
sudo kali-scope-firewall.sh block clear
sudo kali-scope-firewall.sh block list

sudo kali-scope-firewall.sh scope add 10.1.0.0/16
sudo kali-scope-firewall.sh scope rm  192.168.5.0/24

sudo kali-scope-firewall.sh apply          # re-apply blocklist to iptables
sudo kali-scope-firewall.sh flush          # remove all enforcement (keep config)
sudo kali-scope-firewall.sh persist-enable
sudo kali-scope-firewall.sh persist-disable
     kali-scope-firewall.sh status
```

### Sanity-check targets before scanning

```bash
# Single IPs / CIDRs
kali-scope-firewall.sh check 10.0.0.5 192.168.5.100 8.8.8.8

# A targets file
kali-scope-firewall.sh check targets.txt

# Stdin — feed output of another tool
nmap -sL -n 10.0.0.0/24 | awk '/Nmap scan report/{print $NF}' \
  | kali-scope-firewall.sh check -
```

Output classifies each target as one of:

- `in-scope` — green, in scope and not blocked
- `BLOCKED` — red, would be rejected at the firewall
- `out-of-scope` — yellow, not in the defined scope (but not explicitly blocked)

### Files

State lives in `/etc/custkal/` (override with `CUSTKAL_CONFIG_DIR=`):

```
scope.conf        authorized CIDRs (informational)
blocklist.conf    must-never-touch CIDRs (firewall-enforced)
engagement        engagement label
```

Plain text, one CIDR per line, `#` for comments — safe to version-control per engagement or keep out of the repo, your choice.

### Audit blocked-traffic attempts

Rate-limited logs land in the kernel log with the `CUSTKAL-BLOCK:` prefix:

```bash
sudo journalctl -k --grep='CUSTKAL-BLOCK:'
sudo dmesg --ctime | grep CUSTKAL-BLOCK
```

---

## CLI flags (kali-config.sh / kali-pentest-tools.sh)

Both support:

| Flag | Meaning |
|---|---|
| `--list` | list available step names |
| `--dry-run` | print actions without applying |
| `--help`, `-h` | usage text |
| `--skip a,b,c` | run everything except these steps |

`kali-config.sh` adds `--step a,b,c` (run only these steps).
`kali-pentest-tools.sh` adds `--only a,b,c` (run only these steps).

Environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `PENTEST_USER` | current non-root user | target user whose home gets configured |
| `DRY_RUN` | `0` | same as `--dry-run` |
| `KEEP_BACKUPS` | `3` | number of `.backup.<UTC>` copies to retain per file |

### Examples

```bash
# Re-run only the zsh config bits
./kali-config.sh --step zshrc_user,zshrc_root

# Skip the full system upgrade if you ran it recently
./kali-config.sh --skip apt_upgrade

# See what pentest-tools.sh would do, without doing it
DRY_RUN=1 ./kali-pentest-tools.sh

# Install only Go and pipx tools
./kali-pentest-tools.sh --only go,pipx

# Target a different user (e.g. when running as root)
PENTEST_USER=alice ./kali-config.sh
```

## Step names

```
kali-config.sh:
  sudoers  essentials  terminal  desktop_lock
  zsh_user  zshrc_user  zsh_root  zshrc_root
  dotfiles  engagement  background  apt_upgrade

kali-pentest-tools.sh:
  go  rust  pipx  repos  wordlists  msfdb  nuclei_templates
```

## Custom edits to `.zshrc`

The managed `.zshrc` ends with a preserved region:

```zsh
# ========== USER CUSTOMIZATIONS ==========
# your aliases, exports, functions below this line survive re-runs
```

Anything below that marker is kept when the script re-writes `.zshrc`. Put your personal aliases, exports, and functions there.

## Engagement workflow

```bash
new-engagement acme
# creates ~/engagements/acme-YYYYMMDD/ from the template
# cds into it, exports $ENGAGEMENT=acme and $ENGAGEMENT_DIR
```

`$ENGAGEMENT` shows in the zsh `RPROMPT` and the tmux status bar.

Recommended engagement checklist:

```bash
new-engagement acme
sudo kali-scope-firewall.sh init          # set scope + hard blocklist
# ...work the engagement...
sudo kali-scope-firewall.sh flush         # remove enforcement when done
```

Each engagement directory contains a preconfigured `.envrc` for [direnv](https://direnv.net/). Set `TARGET_SCOPE`, `HTTPS_PROXY`, etc. there and `direnv allow` per engagement.

Directory skeleton:

```
engagements/
└── acme-20260422/
    ├── 01-scope/
    ├── 02-recon/{nmap,web,dns}/
    ├── 03-loot/{creds,hashes}/
    ├── 04-exploits/
    ├── 05-evidence/screenshots/
    ├── 06-reports/
    ├── notes/README.md
    └── .envrc
```

List existing engagements: `list-engagements`.

## Session logs

Session logging is **opt-in**. Two complementary options:

**Full-shell recording** — call `log-session` when you want to start recording. It uses `script(1)` to capture every character of the session to `~/scriptlogs/session_<UTC>-<pid>.log` with a matching `.timing` file. Type `exit` to end the logged session and return to your normal shell.

```bash
log-session            # start recording
# ...work...
exit                   # stop recording
```

Replay:

```bash
scriptreplay --log-timing=session_TS.timing --log-out=session_TS.log
```

**Per-pane tmux logging** — in any tmux pane, press `<prefix> H` to toggle plaintext logging for that pane. Writes to `~/scriptlogs/tmux-<session>-<window>-<pane>.log`. Easier to `grep` than raw `script` output, and independent per pane.

**Auto-start logging on every shell** (the old v0.1.x / v0.2.x behavior) — add this line to the `USER CUSTOMIZATIONS` section at the bottom of your `.zshrc`:

```zsh
[[ -z "$KALI_SCRIPT_SESSION" ]] && export KALI_SCRIPT_SESSION=1 && log-session
```

Only do this if you've verified `script(1)` works cleanly on your system — wrapping every shell in `script` can cause a frozen prompt if PTY / SSH / util-linux quirks interact badly.

## Log rotation

Handled automatically by `_kali_rotate_logs` in `.zshrc`: gzip anything older than 7 days, delete anything older than 365 days, runs at most once per day in the background on shell startup.

## Tested against

Kali Linux 2025 Rolling. Should also work on recent Debian-derived distros; the only Kali-specific piece is the qterminal Kanagawa step (harmlessly skipped if qterminal is absent).

## License

MIT — see [LICENSE](LICENSE).
