#!/usr/bin/env bash
# Fortress Connected Linux content installer
# Inspired by Balimbanana's SourceScripts/unix/syndsinstall.sh.
# Installs Fortress Connected and selected Source-game content using SteamCMD.
# Dedicated-server launch/service setup is intentionally not included until
# the correct FC dedicated launch procedure has been verified.

set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="0.1.1"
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

run_steamcmd_app() {
    local app_id="$1"
    local app_name="$2"
    local install_dir="$3"
    local platform="${4:-linux}"
    local -a steam_args

    mkdir -p "$install_dir"

    steam_args=(+@ShutdownOnFailedCommand 1)
    if [[ "$platform" == "windows" ]]; then
        steam_args+=(+@sSteamCmdForcePlatformType windows)
    fi
    # SteamCMD installs an app's files directly into force_install_dir.
    # Therefore each app gets its own exact Steam installdir under
    # steamapps/common, matching FC's mount layout.
    steam_args+=(+force_install_dir "$install_dir" +login "$STEAM_USERNAME" +app_update "$app_id")
    if (( VALIDATE )); then
        steam_args+=(validate)
    fi
    steam_args+=(+quit)

    info "Installing/updating ${app_name} (AppID ${app_id})"
    say "  Destination: $install_dir"
    if "$STEAMCMD" "${steam_args[@]}" </dev/tty 2>&1 | tee -a "$LOG_FILE"; then
        return 0
    else
        warn "SteamCMD returned a failure while installing ${app_name}. See: $LOG_FILE"
        return 1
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
[[ "$STEAM_LIBRARY" == /* ]] || die "FC_STEAM_LIBRARY must be an absolute path."
[[ "$STEAMCMD_DIR" == /* ]] || die "FC_STEAMCMD_DIR must be an absolute path."

STEAM_COMMON_DIR="$STEAM_LIBRARY/steamapps/common"
LOG_DIR="$STEAM_LIBRARY/logs"
STEAMCMD="$STEAMCMD_DIR/steamcmd.sh"

# These directory names come from each Steam app's installdir metadata.
FC_DIR="$STEAM_COMMON_DIR/Fortress Connected"
TF2_DIR="$STEAM_COMMON_DIR/Team Fortress 2"
HL2_DIR="$STEAM_COMMON_DIR/Half-Life 2"
CSS_DIR="$STEAM_COMMON_DIR/Counter-Strike Source"
HL2DM_DIR="$STEAM_COMMON_DIR/Half-Life 2 Deathmatch"
EZ1_DIR="$STEAM_COMMON_DIR/Entropy Zero"
EZ2_DIR="$STEAM_COMMON_DIR/EntropyZero2"
L4D2_DIR="$STEAM_COMMON_DIR/Left 4 Dead 2"

info "Install locations"
say "  Steam library: $STEAM_LIBRARY"
say "  SteamCMD:      $STEAMCMD_DIR"
say "  FC directory:  $FC_DIR"
say ""

mkdir -p "$STEAM_COMMON_DIR" "$STEAMCMD_DIR" "$LOG_DIR"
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

# Some Source-engine runtimes look for steamclient.so at this location.
if [[ -f "$STEAMCMD_DIR/linux64/steamclient.so" ]]; then
    mkdir -p "$HOME_DIR/.steam/sdk64"
    ln -sfn "$STEAMCMD_DIR/linux64/steamclient.so" "$HOME_DIR/.steam/sdk64/steamclient.so"
fi

say ""
say "The installer will use your own Steam account."
say "The account must have access to Fortress Connected (AppID ${FC_APP_ID}) and own the paid game content you choose to install."
say "SteamCMD handles password and Steam Guard prompts; this script never asks for or stores your password."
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
say "  - Half-Life 2 (AppID ${HL2_APP_ID}; Episodes One and Two are included in the post-20th-anniversary release)"
say ""
say "Optional FC mount content. Choose what this machine needs:"
WANT_CSS=0
WANT_HL2DM=0
WANT_EZ1=0
WANT_EZ2=0
WANT_L4D2=0
ask "Install Counter-Strike: Source?" N && WANT_CSS=1
ask "Install Half-Life 2: Deathmatch?" N && WANT_HL2DM=1
ask "Install Entropy: Zero 1? (Steam currently supplies Windows content for this app)" N && WANT_EZ1=1
ask "Install Entropy: Zero 2?" N && WANT_EZ2=1
ask "Install Left 4 Dead 2? (requires ownership on this Steam account)" N && WANT_L4D2=1

say ""
say "The selected games will be installed into separate directories under:"
say "  $STEAM_COMMON_DIR"
say "This preserves the folder layout expected by FC's supplied mount definitions."
say ""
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

# Required apps fail the install immediately if SteamCMD fails.
run_steamcmd_app "$FC_APP_ID" "Fortress Connected" "$FC_DIR" linux || die "Fortress Connected installation failed. Check the SteamCMD log: $LOG_FILE"
run_steamcmd_app "$TF2_APP_ID" "Team Fortress 2" "$TF2_DIR" linux || die "Team Fortress 2 installation failed. Check the SteamCMD log: $LOG_FILE"
run_steamcmd_app "$HL2_APP_ID" "Half-Life 2" "$HL2_DIR" linux || die "Half-Life 2 installation failed. Check the SteamCMD log: $LOG_FILE"

# Optional apps warn and continue so one unavailable optional licence/depot
# does not discard already completed required downloads.
if (( WANT_CSS )); then
    run_steamcmd_app "$CSS_APP_ID" "Counter-Strike: Source" "$CSS_DIR" linux || warn "Counter-Strike: Source was not installed successfully."
fi
if (( WANT_HL2DM )); then
    run_steamcmd_app "$HL2DM_APP_ID" "Half-Life 2: Deathmatch" "$HL2DM_DIR" linux || warn "Half-Life 2: Deathmatch was not installed successfully."
fi
if (( WANT_EZ1 )); then
    run_steamcmd_app "$EZ1_APP_ID" "Entropy: Zero 1" "$EZ1_DIR" windows || warn "Entropy: Zero 1 was not installed successfully."
fi
if (( WANT_EZ2 )); then
    run_steamcmd_app "$EZ2_APP_ID" "Entropy: Zero 2" "$EZ2_DIR" linux || warn "Entropy: Zero 2 was not installed successfully."
fi
if (( WANT_L4D2 )); then
    run_steamcmd_app "$L4D2_APP_ID" "Left 4 Dead 2" "$L4D2_DIR" linux || warn "Left 4 Dead 2 was not installed successfully."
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
say "Selected game content is installed in separate directories under:"
say "  $STEAM_COMMON_DIR"
say "FC's own fc_tfsdk/content mount-definition files have been left intact."
say ""
say "IMPORTANT: this version does not register a systemd service or guess the dedicated-server launch command."
say "We still need to verify dedicated-mode startup against the installed FC build before automating headless startup."
say ""
say "You can rerun this script later to update installed apps or add optional game content."
say "============================================================"
