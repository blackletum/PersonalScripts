#!/usr/bin/env bash
# Fortress Connected Linux content installer
# Inspired by Balimbanana's SourceScripts/unix/syndsinstall.sh.
# This script installs the FC Steam app and selected Source-game content.
# It intentionally does not guess an unverified dedicated-server launch command.

set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="0.1.0"
readonly FC_APP_ID="3561600"
readonly TF2_APP_ID="440"
readonly HL2_APP_ID="220"
readonly CSS_APP_ID="240"
readonly HL2DM_APP_ID="320"
readonly EZ1_APP_ID="714070"
readonly EZ2_APP_ID="1583720"
readonly L4D2_APP_ID="550"
readonly STEAMCMD_URL="https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz"

say()  { printf '%s\n' "$*"; }
info() { printf '\n[INFO] %s\n' "$*"; }
warn() { printf '\n[WARNING] %s\n' "$*" >&2; }
die()  { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

ask() {
    local prompt_text="$1" default_answer="${2:-N}" answer
    if [[ "$default_answer" == "Y" ]]; then
        read -r -p "$prompt_text [Y/n] " answer </dev/tty || die "Could not read from the terminal."
        answer="${answer:-Y}"
    else
        read -r -p "$prompt_text [y/N] " answer </dev/tty || die "Could not read from the terminal."
        answer="${answer:-N}"
    fi
    [[ "$answer" =~ ^([Yy]|[Yy][Ee][Ss])$ ]]
}

need_tty() {
    [[ -r /dev/tty && -w /dev/tty ]] || die "This installer is interactive and needs a terminal. Run it from an SSH/console session, not a non-interactive job."
}

as_root() {
    if (( EUID == 0 )); then
        "$@"
    else
        sudo "$@"
    fi
}

need_tty

say "============================================================"
say " Fortress Connected Linux Installer v${SCRIPT_VERSION}"
say " Base game AppID: ${FC_APP_ID}"
say "============================================================"
say ""

if (( EUID == 0 )); then
    warn "You are running this installer as root."
    warn "For a public server, it is strongly recommended to install/run the game server under a dedicated, unprivileged Linux account."
    warn "This warning is informational only; installation will continue as requested."
    say ""
fi

if [[ "$(uname -m)" != "x86_64" ]]; then
    die "This installer currently supports x86_64 Linux only. SteamCMD/FC Linux binaries are not being configured for $(uname -m)."
fi

if [[ ! -r /etc/os-release ]]; then
    die "Cannot identify this Linux distribution (/etc/os-release is missing)."
fi
# shellcheck disable=SC1091
source /etc/os-release
case "${ID:-}" in
    debian|ubuntu) ;;
    *)
        case " ${ID_LIKE:-} " in
            *" debian "*|*" ubuntu "*) ;;
            *) die "This first installer version supports Debian and Ubuntu (APT-based systems) only. Detected: ${PRETTY_NAME:-unknown}." ;;
        esac
        ;;
esac

if (( EUID != 0 )); then
    command -v sudo >/dev/null 2>&1 || die "sudo is required to install system dependencies. Run as root or install sudo first."
    sudo -v || die "Could not obtain sudo privileges."
fi

HOME_DIR="${HOME:-}"
[[ -n "$HOME_DIR" && -d "$HOME_DIR" ]] || die "HOME is not set to an existing directory."

STEAM_LIBRARY="${FC_STEAM_LIBRARY:-$HOME_DIR/SteamLibrary}"
STEAMCMD_DIR="${FC_STEAMCMD_DIR:-$HOME_DIR/SteamCMD}"
LOG_DIR="$STEAM_LIBRARY/logs"
STEAMCMD="$STEAMCMD_DIR/steamcmd.sh"
FC_DIR="$STEAM_LIBRARY/steamapps/common/Fortress Connected"

info "Install locations"
say "  Steam library: $STEAM_LIBRARY"
say "  SteamCMD:     $STEAMCMD_DIR"
say "  FC directory: $FC_DIR"
say ""

mkdir -p "$STEAM_LIBRARY" "$STEAMCMD_DIR" "$LOG_DIR"
[[ -w "$STEAM_LIBRARY" && -w "$STEAMCMD_DIR" ]] || die "The selected install directories are not writable by the current account."

info "Installing SteamCMD runtime dependencies (APT)"
if ! dpkg --print-foreign-architectures | grep -qx i386; then
    as_root dpkg --add-architecture i386
fi
as_root apt-get update
as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl tar gzip lib32gcc-s1 lib32stdc++6

info "Downloading/updating SteamCMD"
if [[ ! -x "$STEAMCMD" ]]; then
    archive_file="$(mktemp)"
    trap 'rm -f "${archive_file:-}"' EXIT
    curl -fL --retry 3 --retry-delay 2 "$STEAMCMD_URL" -o "$archive_file"
    tar -xzf "$archive_file" -C "$STEAMCMD_DIR"
    rm -f "$archive_file"
    trap - EXIT
fi
[[ -x "$STEAMCMD" ]] || die "SteamCMD was not found after extraction: $STEAMCMD"

# Bootstrap SteamCMD itself before asking it to install any games.
"$STEAMCMD" +quit </dev/tty

# Some Source dedicated-server setups look for steamclient.so at this path.
if [[ -f "$STEAMCMD_DIR/linux64/steamclient.so" ]]; then
    mkdir -p "$HOME_DIR/.steam/sdk64"
    ln -sfn "$STEAMCMD_DIR/linux64/steamclient.so" "$HOME_DIR/.steam/sdk64/steamclient.so"
fi

say ""
say "The installer will use your own Steam account."
say "The account must have access to Fortress Connected (AppID ${FC_APP_ID}) and own the paid game content you choose to install."
say "SteamCMD will handle the password and Steam Guard prompts; this script never asks for or stores your password."
say ""
read -r -p "Steam account username: " STEAM_USERNAME </dev/tty
[[ -n "$STEAM_USERNAME" ]] || die "A Steam username is required."

say ""
say "Choose how SteamCMD should handle files:"
say "  1) Install/repair (validate downloaded files; may replace locally modified files)"
say "  2) Update (do not validate; preserves local file modifications where possible)"
read -r -p "Selection [1]: " install_mode </dev/tty
install_mode="${install_mode:-1}"
case "$install_mode" in
    1) VALIDATE=1 ;;
    2) VALIDATE=0 ;;
    *) die "Invalid selection: $install_mode" ;;
esac

say ""
say "Required content (always installed):"
say "  - Fortress Connected (AppID ${FC_APP_ID})"
say "  - Team Fortress 2 (AppID ${TF2_APP_ID})"
say "  - Half-Life 2 (AppID ${HL2_APP_ID}; includes Episodes One and Two in the post-20th-anniversary release)"
say ""
say "Optional FC mount content. Choose what this machine needs:"
WANT_CSS=0
WANT_HL2DM=0
WANT_EZ1=0
WANT_EZ2=0
WANT_L4D2=0
ask "Install Counter-Strike: Source?" N && WANT_CSS=1
ask "Install Half-Life 2: Deathmatch?" N && WANT_HL2DM=1
ask "Install Entropy: Zero 1? (Windows content depot; SteamCMD will be forced to download Windows files)" N && WANT_EZ1=1
ask "Install Entropy: Zero 2?" N && WANT_EZ2=1
ask "Install Left 4 Dead 2? (requires ownership on this Steam account)" N && WANT_L4D2=1

say ""
say "The following will be installed into the same Steam library so FC's supplied mount definitions can locate them:"
say "  Required: Fortress Connected, Team Fortress 2, Half-Life 2"
(( WANT_CSS ))   && say "  Optional: Counter-Strike: Source"
(( WANT_HL2DM )) && say "  Optional: Half-Life 2: Deathmatch"
(( WANT_EZ1 ))   && say "  Optional: Entropy: Zero 1 (Windows data files)"
(( WANT_EZ2 ))   && say "  Optional: Entropy: Zero 2"
(( WANT_L4D2 ))  && say "  Optional: Left 4 Dead 2"
say ""

if ask "Continue with the Steam downloads?" Y; then
    :
else
    die "Cancelled by user before downloading game content."
fi

LOG_FILE="$LOG_DIR/steamcmd-install-$(date +%Y%m%d-%H%M%S).log"

build_app_update_args() {
    local -n app_ids_ref="$1"
    local -n args_ref="$2"
    local app_id
    for app_id in "${app_ids_ref[@]}"; do
        args_ref+=(+app_update "$app_id")
        if (( VALIDATE )); then
            args_ref+=(validate)
        fi
    done
}

run_steamcmd() {
    local -a steam_args=("$@")
    say ""
    info "Running SteamCMD. Complete any password / Steam Guard prompts in the terminal."
    say "Log file: $LOG_FILE"
    if "$STEAMCMD" "${steam_args[@]}" </dev/tty 2>&1 | tee -a "$LOG_FILE"; then
        return 0
    else
        warn "SteamCMD returned a non-zero exit status. Review the log: $LOG_FILE"
        return 1
    fi
}

LINUX_APPS=("$FC_APP_ID" "$TF2_APP_ID" "$HL2_APP_ID")
(( WANT_CSS ))   && LINUX_APPS+=("$CSS_APP_ID")
(( WANT_HL2DM )) && LINUX_APPS+=("$HL2DM_APP_ID")
(( WANT_EZ2 ))   && LINUX_APPS+=("$EZ2_APP_ID")
(( WANT_L4D2 ))  && LINUX_APPS+=("$L4D2_APP_ID")

LINUX_ARGS=(+force_install_dir "$STEAM_LIBRARY" +login "$STEAM_USERNAME")
build_app_update_args LINUX_APPS LINUX_ARGS
LINUX_ARGS+=(+quit)

if ! run_steamcmd "${LINUX_ARGS[@]}"; then
    warn "SteamCMD reported a failure during the Linux depot downloads. The script will still check whether FC was installed."
fi

if (( WANT_EZ1 )); then
    # Entropy: Zero 1 is currently Windows-only on Steam. Its game assets are
    # platform-neutral Source content, so fetch the Windows content depot.
    WIN_ARGS=(+@sSteamCmdForcePlatformType windows +force_install_dir "$STEAM_LIBRARY" +login "$STEAM_USERNAME" +app_update "$EZ1_APP_ID")
    if (( VALIDATE )); then WIN_ARGS+=(validate); fi
    WIN_ARGS+=(+quit)
    if ! run_steamcmd "${WIN_ARGS[@]}"; then
        warn "SteamCMD reported a failure downloading Entropy: Zero 1. Review the log."
    fi
fi

info "Checking the Fortress Connected installation"
if [[ ! -d "$FC_DIR/fc_tfsdk" ]]; then
    warn "Expected FC game directory was not found: $FC_DIR/fc_tfsdk"
    warn "The Steam login may not have access to AppID ${FC_APP_ID}, or SteamCMD may have failed. Review: $LOG_FILE"
    die "Fortress Connected was not verified as installed."
fi

CFG_DIR="$FC_DIR/fc_tfsdk/cfg"
if [[ -f "$CFG_DIR/server_example.cfg" && ! -e "$CFG_DIR/server.cfg" ]]; then
    cp -n "$CFG_DIR/server_example.cfg" "$CFG_DIR/server.cfg"
    say "Created server.cfg from FC's supplied server_example.cfg."
elif [[ -f "$CFG_DIR/server.cfg" ]]; then
    say "Existing server.cfg preserved."
else
    warn "FC's server_example.cfg was not found; no server.cfg was created."
fi

if [[ -f "$CFG_DIR/mapcycle_default.txt" && ! -e "$CFG_DIR/mapcycle.txt" ]]; then
    cp -n "$CFG_DIR/mapcycle_default.txt" "$CFG_DIR/mapcycle.txt"
    say "Created mapcycle.txt from FC's supplied default."
fi
if [[ -f "$CFG_DIR/motd_default.txt" && ! -e "$CFG_DIR/motd.txt" ]]; then
    cp -n "$CFG_DIR/motd_default.txt" "$CFG_DIR/motd.txt"
    say "Created motd.txt from FC's supplied default."
fi

say ""
say "============================================================"
say " Installation download phase finished"
say "============================================================"
say "Steam library: $STEAM_LIBRARY"
say "FC game files: $FC_DIR"
say "SteamCMD log:  $LOG_FILE"
say ""
say "Selected game content is installed in the same Steam library under:"
say "  $STEAM_LIBRARY/steamapps/common/"
say "FC's own fc_tfsdk/content mount-definition files have been left intact."
say ""
say "IMPORTANT: this first version does not register a systemd service or guess the dedicated-server launch command."
say "The current public Steam configuration documents the Linux game launch executable, but does not publish a dedicated-server launch option."
say "Before we automate headless startup, we need to verify the correct dedicated-mode binary/arguments against the installed FC build."
say ""
say "You can rerun this script later to add more optional game content or update the installed apps."
say "============================================================"
