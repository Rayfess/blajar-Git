#!/usr/bin/env bash
# provision-wsl.sh - Linux side of the WSL2 + DDEV setup automation.
#
# Run inside WSL (see wsl-setup.ps1's printed handoff guide):
#     bash provision-wsl.sh [--no-upgrade] [--skip-ca-import] [--log F]
#
# Unattended after ONE sudo password prompt (timestamp kept alive).
# Fail fast on the first failed step (set -euo pipefail).
set -euo pipefail

# USER may be unset in minimal/non-login invocation contexts (e.g. wsl -e bash);
# resolve it once so set -u cannot abort later tasks.
USER="${USER:-$(id -un)}"

# Windows-PATH scrub: appendWindowsPath=false applies only after the final
# wsl --shutdown, so Windows node/npm still shadow tool detection during this run.
if [[ "$PATH" == */mnt/* ]]; then
    PATH="$(printf '%s' "$PATH" | tr ':' '\n' | grep -v -e '^/mnt/' -e '^$' | paste -sd:)"
    export PATH
fi

# Colors, TTY-gated: piped output stays plain (sim assertions hold)
if [[ -t 1 ]]; then
    C_STAGE=$'\e[1;36m'   # stage headers - cyan
    C_OK=$'\e[0;32m'      # success - green
    C_CHG=$'\e[0;35m'     # change made - magenta
    C_SKIP=$'\e[0;90m'    # skipped/absent info - gray
    C_WARN=$'\e[0;33m'    # warning - yellow
    C_FAIL=$'\e[1;31m'    # error/abort - red
    C_RESET=$'\e[0m'
else
    C_STAGE=''; C_OK=''; C_CHG=''; C_SKIP=''; C_WARN=''; C_FAIL=''; C_RESET=''
fi

# ---------------------------------------------------------------- flags ----
UPGRADE=1
SKIP_CA=0
LOG_FILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-upgrade)           UPGRADE=0 ;;
        --skip-ca-import)       SKIP_CA=1 ;;
        --log)                  LOG_FILE="${2:?--log needs a file path}"; shift ;;
        *) echo "${C_FAIL}[ABORT] Unknown flag: $1${C_RESET}" >&2; exit 2 ;;
    esac
    shift
done

# Installs must land in the real user's home; sudo only where required.
if [[ $EUID -eq 0 ]]; then
    echo "${C_FAIL}[ABORT] Running as root is not supported. Run as your normal WSL user.${C_RESET}" >&2
    echo "        (Installs would land in /root and 'usermod' would target the wrong user.)" >&2
    echo "${C_FAIL}        Debian without a completed first launch defaults to root.${C_RESET}" >&2
    echo "        run wsl-setup.ps1 (its default-user gate creates the UNIX user)," >&2
    echo "        or create one manually: useradd -m -G sudo -s /bin/bash <name>" >&2
    exit 1
fi

# --------------------------------- configuration & references --------------
# Pinned upstream versions - bump deliberately; verify-all HEAD-checks the URLs.
NVM_VERSION="v0.40.3"
MKCERT_VERSION="v1.4.4"
ANTIDOTE_REF="v2.3.0"
ZSH_SMARTCACHE_SHA="54aba13a6824e212992fd754c598c9e9acd259a3"
FZF_TAB_REF="v1.3.0"
ZSH_AUTOSUGGESTIONS_REF="v0.7.1"
ZSH_COMPLETIONS_REF="0.36.0"
ZSH_PATINA_VERSION="1.12.0"
ATUIN_VERSION="v18.24.8"
ZOXIDE_VERSION="v0.10.0"
NVIM_VERSION="v0.13.0"

# ------------------------------------------------------- presentation ------
RUN_START_TS=$SECONDS
# --log F: tee the whole transcript to a file (after colors so a colored console stays colored).
if [[ -n "$LOG_FILE" ]]; then
    mkdir -p "$(dirname "$LOG_FILE")"
    exec > >(tee -a "$LOG_FILE") 2>&1
    echo "transcript logging enabled: $LOG_FILE"
fi
fmt_time(){ local s="$1"; printf '%dm%02ds' $(( s / 60 )) $(( s % 60 )); }
task_start() { # $1 title, $2 description
    echo ""
    echo "${C_STAGE}=== $1 ===${C_RESET}"
    echo "$2"
}

ok()   { echo "  ${C_OK}[OK]${C_RESET}   $*"; }
chg()  { echo "  ${C_CHG}[CHG]${C_RESET}  $*"; }
skip() { echo "  ${C_SKIP}[SKIP]${C_RESET} $*"; }
warn() { echo "  ${C_WARN}[WARN]${C_RESET} $*"; }
die()  { echo "  ${C_FAIL}[ABORT]${C_RESET} $*" >&2; exit 1; }
ab()   { echo "  ${C_SKIP}[ABSENT]${C_RESET} $*"; }
san()  { echo "  ${C_SKIP}[SANITIZE]${C_RESET} $*"; }

# ------------------------------------------------------- shared helpers ----
inv() { # label, stage, binary, [version args...] - reports installed-or-queued
    local label="$1" stage="$2" binname="$3"; shift 3
    if c="$(command -v "$binname" 2>/dev/null)"; then
        local v
        v=$("$binname" "${@:---version}" 2>/dev/null | head -n1 || true)
        ok "$label: $c ${v:+[$v]}"
    else
        ab "$label: not installed (queued for installation in $stage)"
    fi
}
run_docker() {
    # id -nG reads the group DATABASE (usermod already updated it); the socket
    # follows the SESSION's groups, which refresh only on re-login - hence sg.
    if id -nG 2>/dev/null | grep -qw docker; then
        docker "$@"
    else
        # %q quoting survives one sg -c evaluation for our simple arg shapes.
        sg docker -c "$(printf '%q ' docker "$@")"
    fi
}
# docker name filters are substring matches - match portainer exactly
portainer_exists() {
    run_docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx portainer
}
portainer_state() {
    run_docker ps -a --format '{{.Names}} {{.State}}' 2>/dev/null | awk '$1 == "portainer" { print $2 }'
}
write_owned() { # path, content - no [CHG] churn on rerun when content is identical
    local f="$1" content="$2"
    if [[ -f "$f" && "$(cat "$f")" == "$content" ]]; then
        skip "$(basename "$f") unchanged"
    else
        printf '%s\n' "$content" > "$f"
        chg "wrote $(basename "$f")"
    fi
}
status() { # name, 0=pass|1=fail, detail
    if [[ "$2" == "0" ]]; then echo "  ${C_OK}[PASS]${C_RESET} $1: $3"; else echo "  ${C_FAIL}[FAIL]${C_RESET} $1: $3"; FAIL=1; fi
}

# --------------------------------- sudo keepalive (one prompt, kept alive) -
SUDO_KEEPALIVE_PID=""
cleanup() { [[ -n "${SUDO_KEEPALIVE_PID}" ]] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true; }
trap cleanup EXIT
sudo -v
keep_sudo_alive() { while true; do sudo -n true 2>/dev/null || return; sleep 55; done; }
keep_sudo_alive &
SUDO_KEEPALIVE_PID=$!

task_start "Inventory & preflight" \
    "Detect distro/systemd; report installed tools. Nothing is reinstalled."

if [[ ! -r /etc/os-release ]]; then
    die "/etc/os-release not readable - unsupported distro"
fi
. /etc/os-release
ID_LC="${ID,,}"
if [[ -z "${VERSION_ID:-}" ]]; then
    die "VERSION_ID missing in /etc/os-release (testing/sid?) - unsupported"
fi
case "$ID_LC" in
    debian)
        [[ "${VERSION_ID%%.*}" -ge 12 ]] || die "Debian >= 12 required, found $VERSION_ID"
        if [[ -z "${VERSION_CODENAME:-}" ]]; then
            die "VERSION_CODENAME missing - required on Debian for the Docker apt source"
        fi
        ;;
    *)
        die "Unsupported distro: $ID (this automation is Debian-only, >= 12)"
        ;;
esac
ok "Distro: $PRETTY_NAME"
if [[ -n "${VERSION_CODENAME:-}" ]]; then ok "Codename: $VERSION_CODENAME"; fi

SYSTEMD_ACTIVE=0
if [[ "$(ps -p 1 -o comm=)" == "systemd" ]]; then
    SYSTEMD_ACTIVE=1
fi
if [[ "$SYSTEMD_ACTIVE" == "1" ]]; then ok "systemd: active"; else warn "systemd: NOT active (the /etc/wsl.conf stage will gate on this)"; fi

inv docker "Docker CE" docker --version
inv ddev   "DDEV" ddev -v
inv git    "Development tools" git --version
# node/npm come from nvm (~/.nvm) - load it in-session to report versions
if [[ -s "$HOME/.nvm/nvm.sh" ]]; then
    . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1 || true
    if command -v node >/dev/null 2>&1; then
        ok "node: $(node --version) (npm $(npm --version)) via nvm"
    else
        ab "node: nvm present but no Node version installed yet (Node.js is installed later in this run)"
    fi
else
    ab "node/npm: not installed (nvm is the install path)"
fi
inv zsh    "Development tools" zsh --version
inv curl   "Development tools" curl --version
inv fzf    "Development tools" fzf --version
# uv + uv-managed python/python3/py shims (queued for installation in the python-uv stage)
UV_PY_DIR="$HOME/.local/share/uv/python"
if [[ -x "$HOME/.local/bin/uv" ]]; then
    UV_PY_DIR="$("$HOME/.local/bin/uv" python dir 2>/dev/null || echo "$UV_PY_DIR")"
fi
if c="$(command -v uv 2>/dev/null)" || [[ -x "$HOME/.local/bin/uv" ]]; then
    UV_BIN="${c:-$HOME/.local/bin/uv}"
    ok "uv: $UV_BIN [$("$UV_BIN" --version 2>/dev/null | head -n1)]"
else
    ab "uv: not installed (queued for installation in the python-uv stage)"
fi
for pyname in python python3 py; do
    if c="$(command -v "$pyname" 2>/dev/null)"; then
        pv="$("$pyname" --version 2>&1 | head -n1 || true)"
        if [[ "$(readlink -f "$c" 2>/dev/null || echo "$c")" == "$UV_PY_DIR/"* ]]; then
            ok "$pyname: $c [$pv] (uv-managed)"
        else
            ab "$pyname: $c [$pv] (not uv-managed; queued for replacement in the python-uv stage)"
        fi
    else
        ab "$pyname: not installed (queued for installation in the python-uv stage)"
    fi
done
# atuin lives outside PATH (~/.atuin/bin) - check the file too, same pattern as bun
if c="$(command -v atuin 2>/dev/null)" || [[ -x "$HOME/.atuin/bin/atuin" ]]; then
    ATUIN_BIN="${c:-$HOME/.atuin/bin/atuin}"
    ok "atuin: $ATUIN_BIN [$("$ATUIN_BIN" --version 2>/dev/null | head -n1)]"
else
    ab "atuin: not installed (queued for installation in the zsh-setup stage)"
fi
inv zoxide     "Shell setup (zsh)" zoxide --version
inv zsh-patina "Shell setup (zsh)" zsh-patina --version
# bun lives outside PATH (~/.bun/bin) until a session adds it - check the file too
if c="$(command -v bun 2>/dev/null)" || [[ -x "$HOME/.bun/bin/bun" ]]; then
    BUN_BIN="${c:-$HOME/.bun/bin/bun}"
    ok "bun: $BUN_BIN [$("$BUN_BIN" --version)]"
else
    ab "bun: not installed (queued for installation in the tools stage)"
fi
inv mkcert "mkcert" mkcert --version
if command -v docker >/dev/null 2>&1; then
    PT="$(portainer_state 2>/dev/null || true)"
    if [[ -n "$PT" ]]; then ok "portainer container: $PT"; else ab "portainer container: not present (created later in this run)"; fi
fi

task_start "/etc/wsl.conf" \
    "Write /etc/wsl.conf (systemd, interop, automount) with backup + systemd gate."
WCONF="/etc/wsl.conf"
WCONF_CONTENT='[boot]
systemd=true

[interop]
enabled=true
appendWindowsPath=false

[network]
generateHosts=true
generateResolvConf=true

[automount]
enabled=true
options="metadata,umask=22"'
NEEDS_WRITE=1
if sudo test -f "$WCONF"; then
    if sudo grep -q 'managed by provision-wsl.sh' "$WCONF"; then
        ok "/etc/wsl.conf already managed by this script"
        NEEDS_WRITE=0
    elif sudo diff -q "$WCONF" <(printf '%s\n' "$WCONF_CONTENT") >/dev/null 2>&1; then
        ok "/etc/wsl.conf already matches the documented content"
        NEEDS_WRITE=0
    else
        sudo cp "$WCONF" "$WCONF.bak-$(date +%Y%m%d-%H%M%S)"
        chg "backed up existing /etc/wsl.conf"
    fi
fi
if [[ "$NEEDS_WRITE" == "1" ]]; then
    {
        printf '# managed by provision-wsl.sh (wslddev.md doc-exact)\n'
        printf '%s\n' "$WCONF_CONTENT"
    } | sudo tee "$WCONF" >/dev/null
    chg "wrote /etc/wsl.conf"
fi
if [[ "$SYSTEMD_ACTIVE" != "1" ]]; then
    echo ""
    echo "[RESTART REQUIRED] systemd is not active yet."
    echo "  1. From PowerShell run:  wsl --shutdown"
    echo "  2. Close this WSL window, then reopen WSL."
    echo "  3. Run this script again - provisioning continues."
    exit 0
fi
ok "systemd active - config in effect"

task_start "Package index + base upgrade" \
    "apt-get update + full base upgrade (--no-upgrade skips)."
sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq
ok "package index refreshed (apt)"
if [[ "$UPGRADE" == "1" ]]; then
    sudo env DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq
    ok "full base upgrade complete (security currency)"
else
    skip "full base upgrade skipped (--no-upgrade)"
fi

task_start "Development tools" \
    "Install missing tools (curl, git, zsh, fzf, unzip, xz-utils, build-essential) + Node LTS via nvm + bun + Windows clip.exe bridge + Neovim (GitHub release)."
BASE_PKGS=(curl git zsh ca-certificates unzip xz-utils build-essential fzf)   # unzip: bun installer; xz-utils: nvm node tarballs; fzf: fzf-tab backend
MISSING_PKGS=()
for p in "${BASE_PKGS[@]}"; do
    if ! dpkg -s "$p" >/dev/null 2>&1; then MISSING_PKGS+=("$p"); fi
done
if [[ ${#MISSING_PKGS[@]} -gt 0 ]]; then
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${MISSING_PKGS[@]}"
    chg "installed: ${MISSING_PKGS[*]}"
else
    skip "base packages all present"
fi
if [[ -s "$HOME/.nvm/nvm.sh" ]] && . "$HOME/.nvm/nvm.sh" && command -v node >/dev/null 2>&1; then
    # nvm.sh without Node = interrupted run - the conditions fall through to install
    skip "node/npm already present via nvm ($(node --version))"
elif command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1 && [[ "$(command -v node)" != /mnt/* ]]; then
    skip "node/npm already present ($(node --version))"
else
    if command -v node >/dev/null 2>&1 && [[ "$(command -v node)" == /mnt/* ]]; then
        warn "node on PATH is the Windows one ($(command -v node)) - ignored; installing Linux Node via nvm"
    fi
    NVM_INSTALLER="$(mktemp)"
    curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/${NVM_VERSION}/install.sh" -o "$NVM_INSTALLER"   # inspectable before running
    # PROFILE=/dev/null: nvm's documented switch to skip rc-file appends;
    # zsh wiring lives in the managed block instead.
    PROFILE=/dev/null bash "$NVM_INSTALLER"
    rm -f "$NVM_INSTALLER"
    . "$HOME/.nvm/nvm.sh"          # load nvm in this session (zsh wiring happens in the managed block)
    nvm install --lts              # current LTS Node + bundled npm (official nvm flow)
    chg "Node.js LTS installed via nvm: $(node --version) (npm $(npm --version)) (nvm $(nvm --version))"
fi
if [[ -x "$HOME/.bun/bin/bun" ]] || command -v bun >/dev/null 2>&1; then
    skip "bun already present"
else
    BUN_INSTALLER="$(mktemp)"
    curl -fsSL https://bun.sh/install -o "$BUN_INSTALLER"   # inspectable before running
    bash "$BUN_INSTALLER"
    rm -f "$BUN_INSTALLER"
    chg "bun installed: $("$HOME/.bun/bin/bun" --version)"
fi

# --- Windows clipboard bridge: echo <text> | clip.exe -> Windows clipboard ---
if [[ -e /mnt/c/Windows/System32/clip.exe ]]; then
    mkdir -p "$HOME/.local/bin"
    ln -sf /mnt/c/Windows/System32/clip.exe "$HOME/.local/bin/clip.exe"
    chg "linked clip.exe into ~/.local/bin"
else
    warn "clip.exe not found at /mnt/c/Windows/System32 - clipboard bridge skipped"
fi

# --- Neovim: pinned GitHub release to /opt; PATH wired in the managed .zshrc ---
NVIM_ARCH="$(uname -m | sed 's/^aarch64$/arm64/')"   # x86_64 | arm64
NVIM_ROOT="/opt/nvim-linux-${NVIM_ARCH}"
if [[ "$("$NVIM_ROOT/bin/nvim" --version 2>/dev/null | head -n1)" == "NVIM ${NVIM_VERSION}" ]]; then
    skip "neovim ${NVIM_VERSION} already present"
else
    curl -fsSL "https://github.com/neovim/neovim/releases/download/${NVIM_VERSION}/nvim-linux-${NVIM_ARCH}.tar.gz" -o /tmp/nvim.tar.gz
    sudo rm -rf "$NVIM_ROOT"
    sudo tar -C /opt -xzf /tmp/nvim.tar.gz
    rm -f /tmp/nvim.tar.gz
    chg "neovim ${NVIM_VERSION} installed to $NVIM_ROOT (PATH entry in .zshrc)"
fi

task_start "Python (uv)" \
    "Update/install uv, install latest stable Python, and wire uv-managed python/python3/py into ~/.local/bin."
export PATH="$HOME/.local/bin:$PATH"
UV_BIN="$HOME/.local/bin/uv"
if [[ -x "$UV_BIN" ]]; then
    UV_OLD="$("$UV_BIN" --version 2>/dev/null | head -n1 || echo 'unknown')"
    "$UV_BIN" self update >/dev/null
    UV_NEW="$("$UV_BIN" --version 2>/dev/null | head -n1 || echo 'unknown')"
    if [[ "$UV_OLD" == "$UV_NEW" ]]; then
        skip "uv already latest ($UV_NEW)"
    else
        chg "uv updated: $UV_OLD -> $UV_NEW"
    fi
else
    UV_INSTALLER="$(mktemp)"
    curl -fsSL https://astral.sh/uv/install.sh -o "$UV_INSTALLER"   # inspectable before running
    env UV_NO_MODIFY_PATH=1 sh "$UV_INSTALLER"
    rm -f "$UV_INSTALLER"
    chg "uv installed: $("$UV_BIN" --version 2>/dev/null | head -n1)"
fi
UV_PY_DIR="$("$UV_BIN" python dir 2>/dev/null || echo "$HOME/.local/share/uv/python")"
# Preserve foreign executables/symlinks (not pointing into uv's managed Python dir) before uv manages them.
for pyname in python python3 py; do
    target="$HOME/.local/bin/$pyname"
    if [[ -e "$target" || -L "$target" ]]; then
        resolved="$(readlink -f "$target" 2>/dev/null || true)"
        if [[ "$resolved" != "$UV_PY_DIR/"* ]]; then
            backup="${target}.bak-$(date +%Y%m%d-%H%M%S)"
            mv "$target" "$backup"
            chg "backed up non-uv $pyname to $(basename "$backup")"
        fi
    fi
done
PY_BEFORE="$("$UV_BIN" python find --managed-python 2>/dev/null || true)"
"$UV_BIN" python install --default   # latest stable CPython + uv-managed python/python3 shims
PY_AFTER="$("$UV_BIN" python find --managed-python 2>/dev/null || true)"
if [[ -z "$PY_AFTER" ]]; then
    die "uv python install --default did not produce a managed Python interpreter"
elif [[ "$PY_BEFORE" == "$PY_AFTER" ]]; then
    skip "latest stable Python already present: $PY_AFTER"
else
    chg "latest stable Python installed via uv: $PY_AFTER"
fi
if [[ "$(readlink "$HOME/.local/bin/py" 2>/dev/null || true)" == "python3" ]]; then
    skip "py -> python3 link already present"
else
    ln -sfn python3 "$HOME/.local/bin/py"
    chg "linked py -> python3 (Linux alias; Windows py launcher flags not supported)"
fi

task_start "Shell setup (zsh)" \
    "Install the zsh stack (antidote, patina, fzf-tab, smartcache, atuin, zoxide) and write the managed ~/.zshrc block."
ARCH="$(dpkg --print-architecture)"   # amd64 / arm64 - matches .deb asset naming

# --- antidote (plugin manager; pinned tag clone, per antidote README) ---
ANTIDOTE_OK=0
if [[ -d "$HOME/.antidote/.git" ]]; then
    CLONED_REF="$(git -C "$HOME/.antidote" describe --tags --exact-match 2>/dev/null || echo '?')"
    if [[ "$CLONED_REF" == "$ANTIDOTE_REF" ]]; then
        skip "antidote already cloned ($CLONED_REF)"
        ANTIDOTE_OK=1
    else
        # pin bump: the on-disk clone no longer matches the pin - re-clone
        warn "antidote cloned at $CLONED_REF but the pin is $ANTIDOTE_REF - re-cloning"
        rm -rf "$HOME/.antidote"
    fi
fi
if [[ "$ANTIDOTE_OK" == "0" ]]; then
    git -c advice.detachedHead=false clone --depth=1 -q --branch "$ANTIDOTE_REF" https://github.com/mattmc3/antidote.git "$HOME/.antidote"
    chg "antidote cloned (ref: $ANTIDOTE_REF)"
fi

# --- zsh-patina (syntax highlighter daemon; .deb -> dpkg-managed, uninstallable) ---
if dpkg -s zsh-patina >/dev/null 2>&1; then
    skip "zsh-patina already installed"
else
    PATINA_DEB="$(mktemp)"
    # NOTE: patina's release tags carry NO 'v' prefix (download/1.12.0/..., not /v1.12.0/)
    curl -fsSL "https://github.com/michel-kraemer/zsh-patina/releases/download/${ZSH_PATINA_VERSION}/zsh-patina_${ZSH_PATINA_VERSION}_${ARCH}.deb" -o "$PATINA_DEB"
    sudo dpkg -i "$PATINA_DEB"
    rm -f "$PATINA_DEB"
    chg "zsh-patina installed (.deb v${ZSH_PATINA_VERSION}: $(zsh-patina --version 2>/dev/null || echo '?'))"
fi

# --- zoxide (smarter cd; not in bookworm repos -> pinned .deb) ---
if dpkg -s zoxide >/dev/null 2>&1; then
    skip "zoxide already installed"
else
    ZOXIDE_DEB="$(mktemp)"
    # tag from the pin var; asset name uses the bare version (${ZOXIDE_VERSION#v}) + the '-1' Debian revision
    curl -fsSL "https://github.com/ajeetdsouza/zoxide/releases/download/${ZOXIDE_VERSION}/zoxide_${ZOXIDE_VERSION#v}-1_${ARCH}.deb" -o "$ZOXIDE_DEB"
    sudo dpkg -i "$ZOXIDE_DEB"
    rm -f "$ZOXIDE_DEB"
    chg "zoxide installed (.deb v${ZOXIDE_VERSION}: $(zoxide --version 2>/dev/null || echo '?'))"
fi

# --- atuin (Rust shell history; pinned release tarball, downloaded to file -
#     never piped into a shell, matching the nvm/bun pattern) ---
ATUIN_TARGET="$(uname -m)-unknown-linux-gnu"   # x86_64 / aarch64
if [[ -x "$HOME/.atuin/bin/atuin" ]]; then
    skip "atuin already present"
else
    ATUIN_TGZ="$(mktemp)"
    curl -fsSL "https://github.com/atuinsh/atuin/releases/download/${ATUIN_VERSION}/atuin-${ATUIN_TARGET}.tar.gz" -o "$ATUIN_TGZ"
    ATUIN_TMP="$(mktemp -d)"
    tar -xzf "$ATUIN_TGZ" -C "$ATUIN_TMP"
    mkdir -p "$HOME/.atuin/bin"
    ATUIN_BIN_SRC="$(find "$ATUIN_TMP" -name atuin -type f -print -quit)"
    [[ -n "$ATUIN_BIN_SRC" ]] || die "atuin binary not found inside the release tarball (upstream layout changed? verify ATUIN_VERSION)"
    install -m 755 "$ATUIN_BIN_SRC" "$HOME/.atuin/bin/atuin"
    rm -rf "$ATUIN_TMP" "$ATUIN_TGZ"
    chg "atuin installed ($("$HOME/.atuin/bin/atuin" --version 2>/dev/null || echo '?'))"
fi

# --- antidote plugin files (script-owned; rewritten only when content differs) ---
# fpath group loads BEFORE compinit; main group AFTER (fzf-tab load-order requirement).
write_owned "$HOME/.zsh_plugins_fpath.txt" \
"zsh-users/zsh-completions branch:${ZSH_COMPLETIONS_REF} path:src kind:fpath"
write_owned "$HOME/.zsh_plugins.txt" \
"QuarticCat/zsh-smartcache pin:${ZSH_SMARTCACHE_SHA}
Aloxaf/fzf-tab branch:${FZF_TAB_REF}
zsh-users/zsh-autosuggestions branch:${ZSH_AUTOSUGGESTIONS_REF}"

# --- ~/.zshrc: written from the canonical template (skip if identical; backup + overwrite when different) ---
ZRC="$HOME/.zshrc"
NEW_BLOCK="$(cat <<'CODE_BLOCK_EOF'
# 1. PATH & history

PROMPT="%B%F{green}%n@%m%F{blue}[%1~] "
alias ll='ls -l'
alias la='ls -A'
alias l='ls -CF'

export PATH="$HOME/.local/bin:$HOME/.atuin/bin:$HOME/.bun/bin:/opt/nvim-linux-x86_64/bin:$PATH"
HISTFILE="${ZDOTDIR:-$HOME}/.zsh_history"
HISTSIZE=50000
SAVEHIST=50000
setopt HIST_IGNORE_ALL_DUPS HIST_FIND_NO_DUPS SHARE_HISTORY EXTENDED_HISTORY AUTO_CD

# 2. nvm
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"

# 3. antidote - fpath group first (zsh-completions registers BEFORE compinit)
source "${ZDOTDIR:-$HOME}/.antidote/antidote.zsh"
antidote load "${ZDOTDIR:-$HOME}/.zsh_plugins_fpath.txt"

autoload -Uz compinit
# compinit -C: cached, skips the security audit (compaudit) - deliberate speed tradeoff
compinit -C

# 4. antidote - main plugins AFTER compinit (fzf-tab order requirement, see its README)
antidote load

# 5. fzf-tab styling (README-recommended zstyles)
zstyle ':completion:*' menu no
[[ -n "$LS_COLORS" ]] && zstyle ':completion:*' list-colors "${(s.:.)LS_COLORS}"
zstyle ':fzf-tab:complete:cd:*' fzf-preview 'ls -la --color=always $realpath'

# 6. Navigation: AUTO_CD (setopt above) + rationalise-dot widget + zoxide
rationalise-dot() {
  if [[ $LBUFFER == *.. ]]; then
    LBUFFER+=/..
  else
    LBUFFER+=.
  fi
}
zle -N rationalise-dot
bindkey . rationalise-dot
bindkey -M isearch . self-insert
smartcache eval zoxide init zsh

# 7. History: native prefix search (Up/Down) + atuin (Ctrl-R only)
autoload -Uz up-line-or-beginning-search down-line-or-beginning-search
zle -N up-line-or-beginning-search
zle -N down-line-or-beginning-search
[[ -n "${terminfo[kcuu1]}" ]] && bindkey "${terminfo[kcuu1]}" up-line-or-beginning-search
[[ -n "${terminfo[kcud1]}" ]] && bindkey "${terminfo[kcud1]}" down-line-or-beginning-search
bindkey '^[[A' up-line-or-beginning-search
bindkey '^[OA' up-line-or-beginning-search
bindkey '^[[B' down-line-or-beginning-search
bindkey '^[OB' down-line-or-beginning-search
smartcache eval atuin init zsh --disable-up-arrow

# 8. Syntax highlighting - zsh-patina, activated last (NOT via smartcache: it mangles multi-line output)
command -v zsh-patina >/dev/null 2>&1 && eval "$(zsh-patina activate)"
CODE_BLOCK_EOF
)"
if [[ -f "$ZRC" ]] && [[ "$(cat "$ZRC")" == "$NEW_BLOCK" ]]; then
    skip ".zshrc unchanged"
else
    if [[ -f "$ZRC" ]]; then
        cp "$ZRC" "$ZRC.bak-$(date +%Y%m%d-%H%M%S)"
        chg "backed up existing .zshrc"
    fi
    printf '%s\n' "$NEW_BLOCK" > "$ZRC"
    chg "wrote ~/.zshrc"
fi

# --- migrate off the v1 stack (old clones are replaced by antidote management) ---
for d in "$HOME/.zsh/plugins/zsh-autosuggestions" "$HOME/.zsh/plugins/zsh-completions" "$HOME/.zsh/plugins/zsh-syntax-highlighting"; do
    if [[ -e "$d" ]]; then
        rm -rf "$d"
        chg "removed v1 stack clone: $(basename "$d")"
    fi
done
if rmdir "$HOME/.zsh/plugins" "$HOME/.zsh" 2>/dev/null; then
    chg "removed empty ~/.zsh tree"
fi

# --- pre-warm antidote so the startup measurement reflects steady state ---
if [[ -f "$HOME/.antidote/antidote.zsh" ]]; then
    if zsh -c 'source "$HOME/.antidote/antidote.zsh"; antidote load' >/dev/null 2>&1; then
        ok "antidote plugins loaded (pre-warm)"
    else
        warn "antidote pre-warm had errors - check the refs in ~/.zsh_plugins*.txt"
    fi
fi

ZSH_PATH="$(command -v zsh)"
if [[ "$(getent passwd "$USER" | cut -d: -f7)" == "$ZSH_PATH" ]]; then
    ok "default shell already zsh"
else
    sudo chsh -s "$ZSH_PATH" "$USER"
    chg "default shell -> zsh (applies to newly opened sessions)"
fi

TIMEFORMAT='%3R'
STARTUP_S=$( { time zsh -i -c exit >/dev/null 2>&1; } 2>&1 || true )
STARTUP_MS=$(awk -v s="$STARTUP_S" 'BEGIN{printf "%d", s*1000}')
ok "interactive zsh startup: ${STARTUP_MS} ms (soft target < 150 ms; first run builds the completion cache)"

task_start "Cleanup conflicting providers" \
    "Remove Docker-conflicting packages (Docker docs loop)."
CONFLICTS=(docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc)
for p in "${CONFLICTS[@]}"; do
    if dpkg -s "$p" >/dev/null 2>&1; then
        sudo env DEBIAN_FRONTEND=noninteractive apt-get remove -y -qq "$p"
        chg "removed conflicting package: $p"
    else
        san "$p: absent - nothing to remove (docs loop ran regardless)"
    fi
done

task_start "Docker CE" \
    "Install Docker CE from the official deb822 repo, add the docker group, start the service."
if command -v docker >/dev/null 2>&1; then
    ok "docker already installed: $(docker --version)"
else
    REPO="https://download.docker.com/linux/$ID_LC"
    sudo install -m 0755 -d /etc/apt/keyrings
    GPG_TMP="$(mktemp)"
    curl -fsSL "$REPO/gpg" -o "$GPG_TMP"   # download as user (least privilege)
    sudo install -m 0644 "$GPG_TMP" /etc/apt/keyrings/docker.asc
    rm -f "$GPG_TMP"
    sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: $REPO
Suites: $VERSION_CODENAME
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
    chg "added apt source /etc/apt/sources.list.d/docker.sources ($ID_LC / $VERSION_CODENAME)"
    sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    chg "installed Docker CE + buildx + compose plugin (apt)"
fi
if id -nG "$USER" | grep -qw docker; then
    ok "user already in docker group"
else
    sudo usermod -aG docker "$USER"
    chg "user added to docker group (new sessions; this session uses sg docker)"
fi
sudo systemctl enable --now docker >/dev/null 2>&1 || sudo systemctl restart docker >/dev/null
ok "docker service: $(sudo systemctl is-active docker)"

task_start "Docker verification" \
    "Verify docker: run hello-world without sudo."
if sudo docker image inspect hello-world >/dev/null 2>&1; then
    skip "hello-world image already present (verified previously)"
else
    run_docker pull hello-world >/dev/null
    run_docker run hello-world | sed 's/^/    /'
    ok "hello-world ran without sudo"
fi

task_start "DDEV" \
    "Install DDEV (official installer)."
if command -v ddev >/dev/null 2>&1; then
    ok "ddev already installed: $(ddev -v)"
else
    DDEV_INSTALLER="$(mktemp)"
    curl -fsSL https://ddev.com/install.sh -o "$DDEV_INSTALLER"   # inspectable before running
    bash "$DDEV_INSTALLER"
    rm -f "$DDEV_INSTALLER"
    chg "ddev installed: $(ddev -v)"
fi

task_start "mkcert" \
    "Install mkcert + libnss3-tools and register the local CA."
NSS_PKG="libnss3-tools"
if ! dpkg -s "$NSS_PKG" >/dev/null 2>&1; then
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$NSS_PKG"
    chg "installed $NSS_PKG"
fi
if command -v mkcert >/dev/null 2>&1; then
    ok "mkcert already installed ($(command -v mkcert))"
else
    case "$(uname -m)" in
        x86_64)  MKCERT_ARCH="amd64" ;;
        aarch64) MKCERT_ARCH="arm64" ;;
        *) die "Unsupported architecture: $(uname -m)" ;;
    esac
    MKCERT_URL="https://github.com/FiloSottile/mkcert/releases/download/${MKCERT_VERSION}/mkcert-${MKCERT_VERSION}-linux-${MKCERT_ARCH}"
    MKCERT_BIN="$(mktemp)"
    curl -fsSL "$MKCERT_URL" -o "$MKCERT_BIN"   # pinned version, downloaded as user
    sudo install -m 0755 "$MKCERT_BIN" /usr/local/bin/mkcert
    rm -f "$MKCERT_BIN"
    chg "mkcert $MKCERT_VERSION installed to /usr/local/bin/mkcert (arch: $MKCERT_ARCH)"
fi
if [[ ! -f "$(mkcert -CAROOT)/rootCA.pem" ]]; then
    mkcert -install
    chg "mkcert -install (system trust store + NSS)"
else
    ok "mkcert CA already installed ($(mkcert -CAROOT))"
fi

task_start "Import CA to Windows" \
    "Import the mkcert CA into Windows (certutil, current-user store)."
if [[ "$SKIP_CA" == "1" ]]; then
    skip "CA import skipped (--skip-ca-import)"
else
    CERTUTIL="/mnt/c/Windows/System32/certutil.exe"
    if [[ ! -x "$CERTUTIL" ]]; then
        warn "certutil.exe not reachable (interop disabled?) - import manually: $(mkcert -CAROOT)/rootCA.pem"
    else
        WIN_USER=$(/mnt/c/Windows/System32/cmd.exe /c "echo %USERNAME%" 2>/dev/null | tr -d '\r\n')
        if [[ -z "$WIN_USER" ]]; then
            warn "could not resolve Windows username - import manually from $(mkcert -CAROOT)/rootCA.pem"
        else
            DEST="/mnt/c/Users/${WIN_USER}/AppData/Local/Temp/mkcert-rootCA.pem"
            cp "$(mkcert -CAROOT)/rootCA.pem" "$DEST"
            if "$CERTUTIL" -user -store Root 2>/dev/null | grep -qi 'mkcert'; then
                rm -f "$DEST"
                skip "mkcert root CA already trusted in Windows current-user store"
            elif "$CERTUTIL" -user -addstore Root "$(wslpath -w "$DEST")" >/dev/null 2>&1; then
                rm -f "$DEST"
                chg "mkcert root CA imported to Windows (current-user Trusted Root)"
            else
                warn "certutil import failed - staged copy kept for manual import: $DEST"
            fi
        fi
    fi
fi

task_start "Portainer" \
    "Deploy Portainer on https://127.0.0.1:9443 with a mkcert TLS cert (loopback-only)."
TLS_DIR="$HOME/.local/share/portainer-tls"   # persistent ext4 - /tmp is wiped on VM boot (Debian tmpfiles.d)
mkdir -p "$TLS_DIR" && chmod 700 "$TLS_DIR" 2>/dev/null || true   # chmod may no-op on Windows ACL emulation (Git Bash)
CERT_OK=0
if command -v mkcert >/dev/null 2>&1 && [[ -f "$(mkcert -CAROOT)/rootCA.pem" ]]; then
    if [[ -f "$TLS_DIR/portainer.crt" && -f "$TLS_DIR/portainer.key" ]]; then
        skip "mkcert-signed cert already present in $TLS_DIR (delete the pair to force regeneration)"
        CERT_OK=1
    else
        mkcert -cert-file "$TLS_DIR/portainer.crt" -key-file "$TLS_DIR/portainer.key" localhost 127.0.0.1
        chmod 600 "$TLS_DIR/portainer.key"
        CERT_OK=1
        chg "generated mkcert-signed TLS cert for localhost/127.0.0.1 in $TLS_DIR (persistent; CA trusted on Windows)"
    fi
fi
# permission check: 700 dir / 600 key
if [[ "$CERT_OK" == "1" ]]; then
    DIR_PERM="$(stat -c '%a' "$TLS_DIR" 2>/dev/null || echo '?')"
    KEY_PERM="$(stat -c '%a' "$TLS_DIR/portainer.key" 2>/dev/null || echo '?')"
    if [[ "$DIR_PERM" == "700" && "$KEY_PERM" == "600" ]]; then
        ok "cert permissions verified: dir $DIR_PERM, key $KEY_PERM"
    else
        warn "cert permissions unexpected: dir $DIR_PERM, key $KEY_PERM (expected 700/600)"
    fi
fi
rm -rf /tmp/portainer.crt /tmp/portainer.key   # cleanup /tmp leftovers (auto-created dirs from the pre-fix bug; remove after the first clean real run)
CERT_MOUNTS=""
CERT_FLAGS=""
if [[ "$CERT_OK" == "1" ]]; then
    CERT_MOUNTS="-v $TLS_DIR/portainer.crt:/data/tls/portainer.crt -v $TLS_DIR/portainer.key:/data/tls/portainer.key"
    # Portainer reads the pair ONLY via CLI flags (certSupplied in
    # api/internal/ssl/ssl.go) - a bare mount is never read, it serves self-signed.
    CERT_FLAGS="--sslcert /data/tls/portainer.crt --sslkey /data/tls/portainer.key"
fi
create_portainer() {   # args: mounts, flags - single home for the exact run invocation
    local mounts="$1" flags="$2"
    run_docker run -d -p 127.0.0.1:9443:9443 --name portainer --restart=always \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v portainer_data:/data \
        $mounts \
        portainer/portainer-ce:latest \
        $flags >/dev/null
}
if portainer_exists; then
    # Heal first (LAN exposure auto-recreates, not just warns); do NOT wipe
    # portainer_data - with the flags, Portainer copies the pair over the self-signed one.
    RECREATE=0
    RECREATE_WHY=""
    if [[ "$CERT_OK" == "1" ]] && ! run_docker inspect portainer --format '{{json .Mounts}}' 2>/dev/null | grep -q portainer.crt; then
        RECREATE=1; RECREATE_WHY="cert mount missing"
    elif [[ "$CERT_OK" == "1" ]] && ! run_docker inspect portainer --format '{{json .Config.Cmd}}' 2>/dev/null | grep -q sslcert; then
        RECREATE=1; RECREATE_WHY="--sslcert/--sslkey missing (a bare mount is not read by Portainer)"
    fi
    if run_docker port portainer 2>/dev/null | grep -q '0.0.0.0:9443'; then
        RECREATE=1; RECREATE_WHY="${RECREATE_WHY:+$RECREATE_WHY; }LAN-exposed (0.0.0.0:9443)"
    fi
    if [[ "$RECREATE" == "1" ]]; then
        warn "existing portainer container needs recreation ($RECREATE_WHY)"
        run_docker rm -f portainer >/dev/null
        run_docker volume create portainer_data >/dev/null
        create_portainer "$CERT_MOUNTS" "$CERT_FLAGS"
        chg "portainer recreated (loopback-only: 127.0.0.1:9443, mkcert TLS applied via --sslcert/--sslkey)"
    else
        PSTATE="$(portainer_state)"
        if [[ "$PSTATE" == "running" ]]; then
            ok "portainer container already running"
        else
            run_docker start portainer >/dev/null
            chg "portainer container started"
        fi
    fi
else
    run_docker volume create portainer_data >/dev/null
    create_portainer "$CERT_MOUNTS" "$CERT_FLAGS"
    chg "portainer container created (loopback-only: 127.0.0.1:9443, not reachable from LAN)${CERT_OK:+ - mkcert TLS applied via --sslcert/--sslkey}"
fi

task_start "Final status report" \
    "Final status report (docker, ddev, Portainer, containers); exit non-zero on failure."
FAIL=0
DOCKER_STATE=$(sudo systemctl is-active docker 2>/dev/null || true)
if [[ "$DOCKER_STATE" == "active" ]]; then
    status "docker daemon" 0 "active"
else
    status "docker daemon" 1 "${DOCKER_STATE:-unknown}"
fi
DDEV_V=$(ddev -v 2>/dev/null | head -n1 || true)
if [[ -n "$DDEV_V" ]] && run_docker info >/dev/null 2>&1; then
    status "ddev" 0 "$DDEV_V (docker reachable)"
else
    status "ddev" 1 "not installed or docker unreachable"
fi
# zsh stack v2: manager + plugins + binaries all present
STACK_MISSING=""
command -v zsh >/dev/null 2>&1                     || STACK_MISSING="${STACK_MISSING} zsh"
[[ -f "$HOME/.antidote/antidote.zsh" ]]            || STACK_MISSING="${STACK_MISSING} antidote"
command -v zsh-patina >/dev/null 2>&1              || STACK_MISSING="${STACK_MISSING} patina"
command -v zoxide >/dev/null 2>&1                  || STACK_MISSING="${STACK_MISSING} zoxide"
[[ -x "$HOME/.atuin/bin/atuin" ]]                  || STACK_MISSING="${STACK_MISSING} atuin"
command -v fzf >/dev/null 2>&1                     || STACK_MISSING="${STACK_MISSING} fzf"
[[ -f "$HOME/.zsh_plugins.txt" ]]                  || STACK_MISSING="${STACK_MISSING} plugins-file"
if [[ -z "$STACK_MISSING" ]]; then
    status "zsh stack (antidote/patina/atuin/zoxide/fzf)" 0 "all present"
else
    status "zsh stack (antidote/patina/atuin/zoxide/fzf)" 1 "missing:${STACK_MISSING}"
fi
# uv + latest stable Python: all three names must resolve to the same uv-managed interpreter
UV_BIN="$HOME/.local/bin/uv"
UV_PY_DIR="$HOME/.local/share/uv/python"
UV_LATEST_REAL=""
if [[ -x "$UV_BIN" ]]; then
    UV_PY_DIR="$("$UV_BIN" python dir 2>/dev/null || echo "$UV_PY_DIR")"
    UV_LATEST_REAL="$(readlink -f "$("$UV_BIN" python find --managed-python 2>/dev/null || true)" 2>/dev/null || true)"
    status "uv" 0 "$("$UV_BIN" --version 2>/dev/null | head -n1)"
else
    status "uv" 1 "not installed at $UV_BIN"
fi
PY_MISSING=""
PY_DIFF=""
PY_VERS=""
for pyname in python python3 py; do
    if c="$(command -v "$pyname" 2>/dev/null)" && [[ "$(readlink -f "$c" 2>/dev/null || echo "$c")" == "$UV_PY_DIR/"* ]]; then
        pv="$("$pyname" --version 2>&1 | head -n1 || true)"
        PY_VERS="${PY_VERS:+$PY_VERS; }$pyname=$pv"
        if [[ -n "$UV_LATEST_REAL" && "$(readlink -f "$c" 2>/dev/null || echo "$c")" != "$UV_LATEST_REAL" ]]; then
            PY_DIFF="${PY_DIFF} $pyname"
        fi
    else
        PY_MISSING="${PY_MISSING} $pyname"
    fi
done
if [[ -n "$PY_MISSING" ]]; then
    status "python (uv latest stable)" 1 "missing/not uv-managed:${PY_MISSING}"
elif [[ -n "$PY_DIFF" ]]; then
    status "python (uv latest stable)" 1 "not pointing at latest managed Python:${PY_DIFF} ($PY_VERS)"
else
    status "python (uv latest stable)" 0 "$PY_VERS"
fi
# must serve the mkcert-signed cert, not Portainer's self-signed one
if [[ -x /mnt/c/Windows/System32/wsl.exe ]]; then
    SERVED_ISSUER=""
    for _ in 1 2 3; do   # bounded grace: Portainer needs seconds to bind after create/start
        SERVED_ISSUER="$(timeout 5 openssl s_client -connect 127.0.0.1:9443 </dev/null 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null || true)"
        [[ "$SERVED_ISSUER" == *"mkcert"* ]] && break
        sleep 2
    done
    if [[ "$SERVED_ISSUER" == *"mkcert"* ]]; then
        status "portainer serving mkcert-signed TLS" 0 "$SERVED_ISSUER"
    else
        status "portainer serving mkcert-signed TLS" 1 "issuer: ${SERVED_ISSUER:-none} (self-signed? rerun this script to recreate)"
    fi
else
    skip "portainer serving mkcert-signed TLS: no interop (sandbox)"
fi
if [[ "$SKIP_CA" == "1" ]]; then
    echo "  ${C_SKIP}[SKIP]${C_RESET} mkcert CA trusted on Windows: skipped (--skip-ca-import)"
else
    CERTUTIL="/mnt/c/Windows/System32/certutil.exe"
    CA_TRUSTED=0; CA_DETAIL="certutil.exe not reachable (no interop)"
    if [[ -x "$CERTUTIL" ]]; then
        if "$CERTUTIL" -user -store Root 2>/dev/null | grep -qi 'mkcert'; then
            CA_TRUSTED=1; CA_DETAIL="found in current-user Trusted Root"
        else
            CA_DETAIL="NOT found in Windows store - browser will warn on https://127.0.0.1:9443 and *.ddev.site"
        fi
    fi
    status "mkcert CA trusted on Windows" "$CA_TRUSTED" "$CA_DETAIL"
fi
PSTATE=$(portainer_state || true)
PORT_OK=0
if [[ "$PSTATE" == "running" ]]; then
    for _ in 1 2 3; do   # bounded grace: a fresh container may not accept connections yet
        if curl -k -fsS https://127.0.0.1:9443 >/dev/null 2>&1 || curl -k -fsS https://localhost:9443 >/dev/null 2>&1; then
            PORT_OK=1; break
        fi
        sleep 2
    done
fi
if [[ "$PORT_OK" == "1" ]]; then
    status "portainer" 0 "running; https://127.0.0.1:9443 responds (loopback-only)"
else
    status "portainer" 1 "state=${PSTATE:-unknown}"
fi
echo ""
echo "  All containers (docker ps -a):"
run_docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' | sed 's/^/    /'
echo ""
echo "  total run runtime: $(fmt_time "$SECONDS")"
if [[ "$FAIL" == "0" ]]; then
    echo "${C_OK}RESULT: PASS - environment ready (no project created, per definition of done)${C_RESET}"
else
    echo "${C_FAIL}RESULT: FAIL - see [FAIL] items above${C_RESET}"
fi
echo ""
echo "${C_STAGE}[RESTART]${C_RESET} Applying configuration - restarting WSL now."
echo "${C_STAGE}         This terminal will close as the VM restarts. Reopen with 'wsl -d Debian'.${C_RESET}"
sleep 2
/mnt/c/Windows/System32/wsl.exe --shutdown 2>/dev/null || true
exit "$FAIL"
