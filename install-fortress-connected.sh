#!/usr/bin/env bash
# Fortress Connected Linux content installer
# Inspired by Balimbanana's SourceScripts/unix/syndsinstall.sh.
# Installs Fortress Connected and selected Source-game content using SteamCMD.
# Dedicated-server launch/service setup is intentionally omitted until the
# correct FC dedicated launch procedure has been verified.
# v0.1.5: refine HL2 asset-only depot installation; skip HL2 runtime depots and Workshop.
# HL2's app_update path is deliberately not used, avoiding account Workshop subscriptions.

set -Eeuo pipefail
umask 022

readonly SCRIPT_VERSION="0.1.5"
readonly FC_APP_ID="3561600"
readonly TF2_APP_ID="232250"
readonly TF2_CLIENT_APP_ID="440"
readonly HL2_APP_ID="220"
readonly CSS_APP_ID="240"
readonly HL2DM_APP_ID="320"
readonly EZ1_APP_ID="714070"
readonly EZ2_APP_ID="1583720"
readonly L4D2_APP_ID="550"
readonly STEAMCMD_URL="https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz"

# Use colour only when connected to a terminal and NO_COLOR is not set.
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    RED=$'\033[0;31m'
    BOLD_RED=$'\033[1;31m'
    RESET=$'\033[0m'
else
    RED=""
    BOLD_RED=""
    RESET=""
fi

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

# Temporary ingress shaper state. The IFB device is unique to this run and is
# removed, along with the ingress qdisc/filter, on normal exit or Ctrl+C.
SHAPER_IFACE=""
SHAPER_IFB=""
SHAPER_IFB_CREATED=0
SHAPER_IFB_QDISC_CREATED=0
SHAPER_INGRESS_QDISC_CREATED=0
SHAPER_FILTER_CREATED=0
ARCHIVE_FILE=""
HL2_STAGE_DIR=""
HL2_DEPOT_STAGING_DIRS=()
declare -A HL2_MANIFESTS=()

remove_download_shaper() {
    if [[ -n "$SHAPER_IFACE" && "$SHAPER_FILTER_CREATED" == "1" ]]; then
        as_root tc filter del dev "$SHAPER_IFACE" parent ffff: 2>/dev/null || true
        SHAPER_FILTER_CREATED=0
    fi
    if [[ -n "$SHAPER_IFACE" && "$SHAPER_INGRESS_QDISC_CREATED" == "1" ]]; then
        as_root tc qdisc del dev "$SHAPER_IFACE" ingress 2>/dev/null || true
        SHAPER_INGRESS_QDISC_CREATED=0
    fi
    if [[ -n "$SHAPER_IFB" && "$SHAPER_IFB_QDISC_CREATED" == "1" ]]; then
        as_root tc qdisc del dev "$SHAPER_IFB" root 2>/dev/null || true
        SHAPER_IFB_QDISC_CREATED=0
    fi
    if [[ -n "$SHAPER_IFB" && "$SHAPER_IFB_CREATED" == "1" ]]; then
        as_root ip link delete dev "$SHAPER_IFB" type ifb 2>/dev/null || true
        SHAPER_IFB_CREATED=0
    fi
    SHAPER_IFACE=""
    SHAPER_IFB=""
}

cleanup() {
    local exit_status=$?
    trap - EXIT INT TERM
    if [[ -n "$SHAPER_IFACE" || -n "$SHAPER_IFB" ]]; then
        say ""
        info "Removing the temporary download bandwidth limit"
        remove_download_shaper
    fi
    if [[ -n "$ARCHIVE_FILE" ]]; then
        rm -f "$ARCHIVE_FILE"
    fi
    if [[ -n "$HL2_STAGE_DIR" && -d "$HL2_STAGE_DIR" ]]; then
        rm -rf -- "$HL2_STAGE_DIR"
    fi
    local staged_dir
    for staged_dir in "${HL2_DEPOT_STAGING_DIRS[@]:-}"; do
        if [[ -n "$staged_dir" && -d "$staged_dir" ]]; then
            rm -rf -- "$staged_dir"
        fi
    done
    return "$exit_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
    # Each app therefore gets its own directory under steamapps/common.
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

# Parse SteamCMD's app_info_print output and extract public manifest IDs for
# the current HL2 app (220). This keeps depot IDs current without hard-coding
# time-sensitive manifest IDs or using obsolete episode AppIDs.
parse_hl2_manifest_output() {
    local input_file="$1"
    python3 - "$input_file" "$HL2_APP_ID" 221 380 389 420 <<'PYVDF'
import re
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text(errors="replace")
app_id = sys.argv[2]
required = sys.argv[3:]

# SteamCMD emits Valve KeyValues (VDF). Ignore console chatter and tokenize
# quoted strings plus braces, then locate the top-level app-ID object.
token_re = re.compile(r'"((?:\\.|[^"\\])*)"|([{}])|//[^\r\n]*')
tokens = []
for match in token_re.finditer(source):
    if match.group(1) is not None:
        value = match.group(1)
        value = value.replace(r'\"', '"').replace(r'\\', '\\')
        tokens.append(value)
    elif match.group(2) is not None:
        tokens.append(match.group(2))

def parse_object(index):
    result = {}
    while index < len(tokens):
        key = tokens[index]
        index += 1
        if key == '}':
            return result, index
        if index >= len(tokens):
            break
        if tokens[index] == '{':
            value, index = parse_object(index + 1)
        else:
            value = tokens[index]
            index += 1
        result[key] = value
    raise ValueError("unterminated or malformed KeyValues object")

app = None
for index in range(len(tokens) - 1):
    if tokens[index] == app_id and tokens[index + 1] == '{':
        app, _ = parse_object(index + 2)
        break
if not isinstance(app, dict):
    raise SystemExit(f"AppID {app_id} object was not found in SteamCMD app_info_print output")

depots = app.get('depots')
if not isinstance(depots, dict):
    raise SystemExit(f"AppID {app_id} output did not contain a depots section")

for depot_id in required:
    depot = depots.get(depot_id)
    manifests = depot.get('manifests', {}) if isinstance(depot, dict) else {}
    public = manifests.get('public', {}) if isinstance(manifests, dict) else {}
    gid = public.get('gid') if isinstance(public, dict) else None
    if not gid or not str(gid).isdigit():
        raise SystemExit(f"Public manifest ID for depot {depot_id} was not present in AppID {app_id} metadata")
    print(f"{depot_id}\t{gid}")
PYVDF
}

fetch_hl2_manifest_ids() {
    local attempt appinfo_log manifest_output
    local -a steam_args
    manifest_output="$HL2_STAGE_DIR/current-hl2-manifests.tsv"

    for attempt in 1 2 3; do
        appinfo_log="$LOG_DIR/hl2-appinfo-$(date +%Y%m%d-%H%M%S)-attempt${attempt}.log"
        steam_args=(+login "$STEAM_USERNAME")
        if (( attempt == 1 )); then
            steam_args+=(+app_info_update 1)
        fi
        steam_args+=(+app_info_print "$HL2_APP_ID" +quit)

        info "Retrieving current public depot manifests for Half-Life 2 (AppID ${HL2_APP_ID}; attempt ${attempt}/3)"
        (
            cd "$STEAMCMD_DIR"
            "$STEAMCMD" "${steam_args[@]}" </dev/tty
        ) 2>&1 | tee "$appinfo_log" | tee -a "$LOG_FILE" || true

        if parse_hl2_manifest_output "$appinfo_log" > "$manifest_output"; then
            HL2_MANIFESTS=()
            while IFS=$'\t' read -r depot_id manifest_id; do
                [[ -n "$depot_id" && -n "$manifest_id" ]] || continue
                HL2_MANIFESTS["$depot_id"]="$manifest_id"
            done < "$manifest_output"
            return 0
        fi

        if (( attempt < 3 )); then
            warn "SteamCMD did not return a complete app-info response. Retrying; this can happen on a fresh SteamCMD metadata cache."
            sleep 3
        fi
    done

    die "Could not retrieve current HL2 depot manifests. Review the hl2-appinfo log files in $LOG_DIR. No existing HL2 directory has been replaced."
}

verify_hl2_mount_content() {
    local content_root="$1"
    [[ -s "$content_root/hl2/hl2_misc_dir.vpk" ]] || die "HL2 base VPK was not found: $content_root/hl2/hl2_misc_dir.vpk"
    [[ -s "$content_root/lostcoast/lostcoast_pak_dir.vpk" ]] || die "Lost Coast VPK was not found: $content_root/lostcoast/lostcoast_pak_dir.vpk"
    [[ -s "$content_root/episodic/ep1_pak_dir.vpk" ]] || die "Episode One VPK was not found: $content_root/episodic/ep1_pak_dir.vpk"
    [[ -s "$content_root/ep2/ep2_pak_dir.vpk" ]] || die "Episode Two VPK was not found: $content_root/ep2/ep2_pak_dir.vpk"
}

install_hl2_depots() {
    local -a depot_ids=(221 380 389 420)
    local -a changed_ids=()
    local depot_id current_manifest previous_manifest expected_download depot_download_dir
    local work_dir files_new depot_name managed_state=1
    local build_dir state_new_dir manifest_file files_file

    # AppID 220's current content depots are used directly. Depot 221 includes
    # the mountable Lost Coast assets; 380 supplies Episode One maps; 389
    # supplies Episode One VPK/resource content; 420 supplies Episode Two.
    # Depot 224 is only the HL2 Linux client/runtime, which FC does not execute.
    # Depot 340 duplicates Lost Coast assets already present in 221 and adds
    # game binaries, so it is intentionally omitted.
    HL2_STAGE_DIR="$(mktemp -d "$STEAM_LIBRARY/.fc-hl2-stage.XXXXXX")"
    build_dir="$HL2_STAGE_DIR/build"
    state_new_dir="$HL2_STAGE_DIR/state"
    mkdir -p "$build_dir" "$state_new_dir"

    fetch_hl2_manifest_ids

    # An old app_update-based install may contain nested steamapps/workshop
    # subscriptions. It is not safe to merge that into the depot-only layout.
    if [[ -e "$HL2_DIR" && ! -f "$HL2_DIR/.fc-hl2-depot-managed" ]]; then
        warn "An existing Half-Life 2 directory was found that was not created by this depot-based installer: $HL2_DIR"
        warn "It may contain nested Steam Workshop subscriptions and app_update leftovers. The installer will not merge those files."
        if ask "Permanently delete the entire existing Half-Life 2 directory and replace it with depot-only content?" N; then
            rm -rf -- "$HL2_DIR"
            rm -rf -- "$HL2_STATE_DIR"
            say "Removed the old Half-Life 2 directory, including any nested Workshop content."
        else
            die "Half-Life 2 install cancelled. Remove the old directory or rerun and confirm the permanent replacement."
        fi
    fi

    # A managed install is incrementally updateable only when its per-depot
    # manifest and file list records are all present. Otherwise rebuild cleanly.
    if [[ -f "$HL2_DIR/.fc-hl2-depot-managed" && -d "$HL2_STATE_DIR" ]]; then
        for depot_id in "${depot_ids[@]}"; do
            [[ -f "$HL2_STATE_DIR/depot_${depot_id}.manifest" && -f "$HL2_STATE_DIR/depot_${depot_id}.files" ]] || managed_state=0
        done
    else
        managed_state=0
    fi

    if (( managed_state )); then
        cp -a "$HL2_DIR/." "$build_dir/"
        cp -a "$HL2_STATE_DIR/." "$state_new_dir/"
    else
        # There is no trustworthy record of files managed by our depot updater.
        # Do not carry unknown files or stale Workshop data into a clean build.
        if [[ -e "$HL2_DIR" ]]; then
            rm -rf -- "$HL2_DIR"
        fi
        rm -rf -- "$HL2_STATE_DIR"
    fi

    for depot_id in "${depot_ids[@]}"; do
        current_manifest="${HL2_MANIFESTS[$depot_id]:-}"
        [[ -n "$current_manifest" ]] || die "No current public manifest was retrieved for HL2 depot $depot_id."
        manifest_file="$state_new_dir/depot_${depot_id}.manifest"
        files_file="$state_new_dir/depot_${depot_id}.files"
        previous_manifest=""
        [[ -f "$manifest_file" ]] && previous_manifest="$(<"$manifest_file")"

        if [[ "$previous_manifest" != "$current_manifest" || ! -f "$files_file" ]]; then
            changed_ids+=("$depot_id")
        else
            info "HL2 depot $depot_id is already current (manifest $current_manifest)."
        fi
    done

    if (( ${#changed_ids[@]} == 0 )); then
        verify_hl2_mount_content "$HL2_DIR"
        say "All managed Half-Life 2 content depots are already up to date."
        rm -rf -- "$HL2_STAGE_DIR"
        HL2_STAGE_DIR=""
        return 0
    fi

    for depot_id in "${changed_ids[@]}"; do
        current_manifest="${HL2_MANIFESTS[$depot_id]}"
        case "$depot_id" in
            221) depot_name="Half-Life 2 base and Lost Coast assets" ;;
            380) depot_name="Episode One maps (platform binaries will be excluded)" ;;
            389) depot_name="Episode One VPK and resource assets" ;;
            420) depot_name="Episode Two VPK and map assets" ;;
        esac

        info "Downloading ${depot_name} (AppID ${HL2_APP_ID}, depot ${depot_id}, manifest ${current_manifest})"
        say "  This is a depot-only download. The installer does NOT run app_update 220 or request Workshop subscriptions."

        expected_download="$STEAMCMD_DIR/steamapps/content/app_${HL2_APP_ID}/depot_${depot_id}"
        rm -rf -- "$expected_download"
        if ! (
            cd "$STEAMCMD_DIR"
            "$STEAMCMD" +login "$STEAM_USERNAME" +download_depot "$HL2_APP_ID" "$depot_id" "$current_manifest" +quit </dev/tty
        ) 2>&1 | tee -a "$LOG_FILE"; then
            die "SteamCMD failed to download HL2 depot $depot_id. Check $LOG_FILE."
        fi

        depot_download_dir="$expected_download"
        if [[ ! -d "$depot_download_dir" ]]; then
            depot_download_dir="$(find "$STEAMCMD_DIR" "$HOME_DIR" -type d -path "*/steamapps/content/app_${HL2_APP_ID}/depot_${depot_id}" -print -quit 2>/dev/null || true)"
        fi
        [[ -n "$depot_download_dir" && -d "$depot_download_dir" ]] || die "SteamCMD reported a depot download but its staging directory could not be located (depot $depot_id)."
        HL2_DEPOT_STAGING_DIRS+=("$depot_download_dir")

        work_dir="$HL2_STAGE_DIR/depot_${depot_id}"
        mkdir -p "$work_dir"
        cp -a "$depot_download_dir/." "$work_dir/"

        # The server mounts HL2 content through FC's own engine. These are
        # HL2/Episode One client and game-code binaries, not mounted assets.
        find "$work_dir" -type f \( -iname '*.dll' -o -iname '*.dylib' -o -iname '*.so' -o -iname '*.exe' -o -iname '*.asi' \) -delete
        if [[ "$depot_id" == "380" ]]; then
            rm -rf -- "$work_dir/episodic/bin"
        fi
        find "$work_dir" -depth -type d -empty -delete

        files_new="$HL2_STAGE_DIR/depot_${depot_id}.files.new"
        ( cd "$work_dir" && find . -type f -printf '%P\n' | LC_ALL=C sort ) > "$files_new"
        [[ -s "$files_new" ]] || die "HL2 depot $depot_id produced no retained asset files after filtering."

        printf '%s\n' "$current_manifest" > "$manifest_file"
        cp "$files_new" "$files_file"

        # Remove only obsolete paths previously owned by this depot. If another
        # selected depot still owns the same relative path, retain it.
        python3 - "$build_dir" "$HL2_STATE_DIR" "$state_new_dir" "$depot_id" "${depot_ids[@]}" <<'PYCLEAN'
import os
import sys
from pathlib import Path

build = Path(sys.argv[1])
old_state = Path(sys.argv[2])
new_state = Path(sys.argv[3])
changed = sys.argv[4]
all_depots = sys.argv[5:]

old_file = old_state / f"depot_{changed}.files"
new_file = new_state / f"depot_{changed}.files"
if not old_file.exists():
    raise SystemExit(0)
old_paths = set(old_file.read_text(errors="replace").splitlines())
new_paths = set(new_file.read_text(errors="replace").splitlines())

owned_elsewhere = set()
for depot in all_depots:
    if depot == changed:
        continue
    other = new_state / f"depot_{depot}.files"
    if other.exists():
        owned_elsewhere.update(other.read_text(errors="replace").splitlines())

for relative in sorted(old_paths - new_paths):
    if not relative or relative.startswith('/') or '..' in Path(relative).parts:
        continue
    if relative in owned_elsewhere:
        continue
    target = build / relative
    try:
        target.unlink()
    except FileNotFoundError:
        pass
    parent = target.parent
    while parent != build and build in parent.parents:
        try:
            parent.rmdir()
        except OSError:
            break
        parent = parent.parent
PYCLEAN

        # SteamCMD's staging directory is no longer needed once the depot has
        # been copied and its manifest/file list recorded.
        rm -rf -- "$depot_download_dir"
    done

    # Overlay changed depots in a stable order. The selected depots have
    # distinct game roots (hl2, episodic, ep2); the explicit order is retained
    # for predictable behavior if Valve ever introduces shared paths.
    for depot_id in "${depot_ids[@]}"; do
        work_dir="$HL2_STAGE_DIR/depot_${depot_id}"
        if [[ -d "$work_dir" ]]; then
            cp -a "$work_dir/." "$build_dir/"
        fi
    done

    # Validate mountable content, not the presence of HL2 executables.
    verify_hl2_mount_content "$build_dir"

    printf 'Managed by Fortress Connected installer v%s\nAppID: %s\nDepots: %s\n' \
        "$SCRIPT_VERSION" "$HL2_APP_ID" "${depot_ids[*]}" > "$build_dir/.fc-hl2-depot-managed"

    # User explicitly requested no backup behavior. Build and validate first,
    # then replace the existing managed HL2 tree outright.
    rm -rf -- "$HL2_DIR"
    mv -- "$build_dir" "$HL2_DIR"
    rm -rf -- "$HL2_STATE_DIR"
    mv -- "$state_new_dir" "$HL2_STATE_DIR"

    info "Half-Life 2 mountable content is installed and verified"
    say "  Destination: $HL2_DIR"
    say "  Depot state: $HL2_STATE_DIR"
    say "  Installed depots (all under AppID ${HL2_APP_ID}): ${depot_ids[*]}"
    say "  Excluded: HL2 Linux client/runtime depot 224; no HL2 Workshop subscriptions were requested."

    rm -rf -- "$HL2_STAGE_DIR"
    HL2_STAGE_DIR=""
}

select_download_limit() {
    local selection custom_limit

    say "Download bandwidth limit:"
    say "  1) No limit (default)"
    say "  2) 5 MB/s  (approximately 40 Mbps)"
    say "  3) 10 MB/s (approximately 80 Mbps)"
    say "  4) 20 MB/s (approximately 160 Mbps)"
    say "  5) Custom limit"
    say ""
    say "Limits are in decimal megabytes per second (MB/s), not megabits per second (Mbps)."
    say "For example, entering 20 for a custom limit means at most 20 megabytes per second,"
    say "which is approximately 160 megabits per second. You may use decimals, e.g. 2.5."
    say "The limit applies to ALL incoming traffic on the detected network interface,"
    say "not just SteamCMD (including SSH sessions, streaming, and other downloads)."
    say "It is temporary and will be removed when this installer exits or is interrupted."
    say ""
    read -r -p "Selection [1]: " selection </dev/tty || die "Could not read bandwidth selection."
    selection="${selection:-1}"

    case "$selection" in
        1) DOWNLOAD_LIMIT_MB="" ;;
        2) DOWNLOAD_LIMIT_MB="5" ;;
        3) DOWNLOAD_LIMIT_MB="10" ;;
        4) DOWNLOAD_LIMIT_MB="20" ;;
        5)
            read -r -p "Custom maximum download speed in MB/s (e.g. 20 = 20 MB/s): " custom_limit </dev/tty || die "Could not read custom bandwidth limit."
            [[ "$custom_limit" =~ ^[0-9]+([.][0-9]{1,3})?$ ]] || die "Enter a positive number in MB/s, such as 20 or 2.5. Do not include units."
            awk -v value="$custom_limit" 'BEGIN { if (value <= 0 || value > 1000) exit 1 }' || die "Custom limit must be greater than 0 and no more than 1000 MB/s."
            DOWNLOAD_LIMIT_MB="$custom_limit"
            ;;
        *) die "Invalid bandwidth selection: $selection" ;;
    esac
}

apply_download_shaper() {
    local rate_bits burst_bytes route_output existing_qdiscs

    [[ -n "$DOWNLOAD_LIMIT_MB" ]] || return 0
    command -v tc >/dev/null 2>&1 || { warn "The 'tc' utility is unavailable; install the iproute2 package to use bandwidth limiting."; return 1; }
    command -v ip >/dev/null 2>&1 || { warn "The 'ip' utility is unavailable; install the iproute2 package to use bandwidth limiting."; return 1; }
    command -v awk >/dev/null 2>&1 || { warn "awk is unavailable; cannot calculate the traffic-control rate."; return 1; }

    route_output="$(ip -4 route get 1.1.1.1 2>/dev/null || true)"
    SHAPER_IFACE="$(awk '{ for (i=1; i<=NF; i++) if ($i == "dev") { print $(i+1); exit } }' <<<"$route_output")"
    if [[ -z "$SHAPER_IFACE" ]]; then
        route_output="$(ip -6 route get 2606:4700:4700::1111 2>/dev/null || true)"
        SHAPER_IFACE="$(awk '{ for (i=1; i<=NF; i++) if ($i == "dev") { print $(i+1); exit } }' <<<"$route_output")"
    fi
    if [[ -z "$SHAPER_IFACE" ]]; then
        SHAPER_IFACE=""
        warn "Could not determine the default network interface; bandwidth limiting cannot be enabled."
        return 1
    fi

    existing_qdiscs="$(as_root tc qdisc show dev "$SHAPER_IFACE" 2>/dev/null || true)"
    if grep -Eq 'qdisc (ingress|clsact)' <<<"$existing_qdiscs"; then
        warn "Interface $SHAPER_IFACE already has an ingress/clsact qdisc."
        warn "To avoid disturbing existing traffic-control rules, this installer will not change it."
        SHAPER_IFACE=""
        return 1
    fi

    # Convert decimal MB/s to bits/s (1 MB/s = 8,000,000 bits/s).
    rate_bits="$(awk -v mb="$DOWNLOAD_LIMIT_MB" 'BEGIN { printf "%.0f", mb * 8000000 }')"
    # A 100 ms token bucket burst avoids under-running TBF on faster links.
    burst_bytes="$(awk -v rate="$rate_bits" 'BEGIN { b = rate / 80; if (b < 65536) b = 65536; printf "%.0f", b }')"
    SHAPER_IFB="fci${BASHPID}"
    if (( ${#SHAPER_IFB} > 15 )); then
        SHAPER_IFB="fci$((BASHPID % 1000000000))"
    fi

    info "Applying a temporary download cap of ${DOWNLOAD_LIMIT_MB} MB/s"
    say "  Network interface: $SHAPER_IFACE"
    say "  Traffic shaping:   ${rate_bits} bits/second (ingress via IFB)"
    say "  Token bucket burst: ${burst_bytes} bytes"

    if [[ ! -d /sys/module/ifb ]]; then
        if ! as_root modprobe ifb numifbs=1; then
            warn "The kernel IFB module could not be loaded."
            SHAPER_IFACE=""
            SHAPER_IFB=""
            return 1
        fi
    fi

    if ! as_root ip link add dev "$SHAPER_IFB" type ifb; then
        warn "Could not create temporary IFB interface $SHAPER_IFB."
        SHAPER_IFACE=""
        SHAPER_IFB=""
        return 1
    fi
    SHAPER_IFB_CREATED=1

    if ! as_root ip link set dev "$SHAPER_IFB" up; then
        warn "Could not bring up temporary IFB interface $SHAPER_IFB."
        return 1
    fi
    if ! as_root tc qdisc add dev "$SHAPER_IFB" root tbf rate "${rate_bits}bit" burst "$burst_bytes" latency 400ms; then
        warn "Could not configure the temporary traffic shaper."
        return 1
    fi
    SHAPER_IFB_QDISC_CREATED=1

    if ! as_root tc qdisc add dev "$SHAPER_IFACE" handle ffff: ingress; then
        warn "Could not attach an ingress qdisc to $SHAPER_IFACE."
        return 1
    fi
    SHAPER_INGRESS_QDISC_CREATED=1

    if ! as_root tc filter add dev "$SHAPER_IFACE" parent ffff: protocol all prio 10 matchall action mirred egress redirect dev "$SHAPER_IFB"; then
        warn "Could not redirect incoming traffic through the temporary shaper."
        return 1
    fi
    SHAPER_FILTER_CREATED=1

    say "Download bandwidth limit is active."
    return 0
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
    say ""
    if ! ask "Do you understand the risk and want to continue as root?" N; then
        say "Installation cancelled. No installation changes have been made."
        exit 0
    fi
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
            *) die "This installer currently supports Debian and Ubuntu (APT-based systems) only. Detected: ${PRETTY_NAME:-unknown}." ;;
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
FC_DIR="$STEAM_COMMON_DIR/Fortress Connected"
TF2_DIR="$STEAM_COMMON_DIR/Team Fortress 2"
TF2_INSTALL_CLEAN=0
if [[ ! -e "$TF2_DIR" ]]; then TF2_INSTALL_CLEAN=1; fi
HL2_DIR="$STEAM_COMMON_DIR/Half-Life 2"
HL2_STATE_DIR="$STEAM_LIBRARY/.fc-hl2-depot-state"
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

info "Installing SteamCMD runtime and traffic-control dependencies (APT)"
if ! dpkg --print-foreign-architectures | grep -qx i386; then
    as_root dpkg --add-architecture i386
fi
as_root apt-get update
as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl tar gzip iproute2 kmod python3 lib32gcc-s1 lib32stdc++6

select_download_limit
if [[ -n "$DOWNLOAD_LIMIT_MB" ]]; then
    if ! apply_download_shaper; then
        remove_download_shaper
        if ! ask "Bandwidth limiting could not be enabled. Continue WITHOUT a download limit?" N; then
            die "Cancelled because the requested bandwidth limit could not be applied."
        fi
    fi
fi

info "Downloading/updating SteamCMD"
if [[ ! -x "$STEAMCMD" ]]; then
    ARCHIVE_FILE="$(mktemp)"
    curl -fL --retry 3 --retry-delay 2 "$STEAMCMD_URL" -o "$ARCHIVE_FILE"
    tar -xzf "$ARCHIVE_FILE" -C "$STEAMCMD_DIR"
    rm -f "$ARCHIVE_FILE"
    ARCHIVE_FILE=""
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
say "SteamCMD may save its own authentication token locally so future logins can be easier. Protect the SteamCMD config directory."
say ""
read -r -p "Steam account username: " STEAM_USERNAME </dev/tty
[[ -n "$STEAM_USERNAME" ]] || die "A Steam username is required."
say ""
say "Choose how SteamCMD should handle files:"
say "  1) Install/repair (validate app_update-based apps; may replace locally modified files)"
say "  2) Update (skip validation for app_update-based apps; preserves local changes where possible)"
say "Half-Life 2 uses explicit depot manifests and its own per-depot update tracking either way."
read -r -p "Selection [1]: " install_mode </dev/tty
install_mode="${install_mode:-1}"
case "$install_mode" in
    1) VALIDATE=1 ;;
    2) VALIDATE=0 ;;
    *) die "Invalid selection: $install_mode" ;;
esac

say ""
say "Fortress Connected (AppID ${FC_APP_ID}) will be installed."
say "Team Fortress 2 will use the dedicated-server content package (AppID ${TF2_APP_ID}), not the full client package (AppID ${TF2_CLIENT_APP_ID})."
say "Half-Life 2 uses explicit AppID 220 depot downloads; it never runs app_update 220 or requests HL2 Workshop subscriptions."
say "Other apps installed with app_update (FC, TF2, and optional games) are not covered by this HL2-specific Workshop protection."
say ""
say "${BOLD_RED}Fortress Connected requires Half-Life 2 and Team Fortress 2 to be installed.${RESET}"
say "${RED}Fortress Connected cannot run without BOTH of these games installed.${RESET}"
say "You may skip either download now and install the missing game later by rerunning this installer."
say ""
WANT_HL2=0
WANT_TF2=0
if ask "Do you want to install Half-Life 2 now?" Y; then WANT_HL2=1; fi
say "TF2 content source: dedicated-server package AppID ${TF2_APP_ID}."
if ask "Do you want to install Team Fortress 2 now?" Y; then WANT_TF2=1; fi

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
say "  Required for FC to run: Fortress Connected, Half-Life 2, Team Fortress 2"
(( WANT_HL2 )) && say "  Selected: Half-Life 2"
(( WANT_TF2 )) && say "  Selected: Team Fortress 2"
(( WANT_CSS )) && say "  Optional: Counter-Strike: Source"
(( WANT_HL2DM )) && say "  Optional: Half-Life 2: Deathmatch"
(( WANT_EZ1 )) && say "  Optional: Entropy: Zero 1 (Windows data files)"
(( WANT_EZ2 )) && say "  Optional: Entropy: Zero 2"
(( WANT_L4D2 )) && say "  Optional: Left 4 Dead 2"
if (( ! WANT_HL2 || ! WANT_TF2 )); then
    say ""
    say "${BOLD_RED}IMPORTANT: Fortress Connected CANNOT RUN until BOTH Half-Life 2 and Team Fortress 2 are installed.${RESET}"
    say "${RED}Any required game skipped now must be installed later before you can run FC.${RESET}"
fi
say ""
if ask "Continue with the Steam downloads?" Y; then
    :
else
    die "Cancelled by user before downloading game content."
fi

LOG_FILE="$LOG_DIR/steamcmd-install-$(date +%Y%m%d-%H%M%S).log"

# The previous installer used AppID 440 (full TF2 client). Do not retain a
# second copy or create backups: if an unmarked TF2 directory exists, ask before
# permanently deleting it so the dedicated-server package can be installed cleanly.
if (( WANT_TF2 )) && [[ -d "$TF2_DIR" && ! -f "$TF2_DIR/.fc-tf2-content-appid" ]]; then
    say ""
    warn "An existing, unmarked Team Fortress 2 directory was found: $TF2_DIR"
    warn "It may contain the full TF2 client (AppID ${TF2_CLIENT_APP_ID}), not the dedicated-server package."
    if ask "Permanently delete this entire directory and install TF2 dedicated-server content (AppID ${TF2_APP_ID})?" N; then
        rm -rf -- "$TF2_DIR"
        TF2_INSTALL_CLEAN=1
        say "Old Team Fortress 2 directory permanently removed."
    else
        die "TF2 installation cancelled. The old directory will not be mixed with dedicated-server content."
    fi
fi

run_steamcmd_app "$FC_APP_ID" "Fortress Connected" "$FC_DIR" linux || die "Fortress Connected installation failed. Check the SteamCMD log: $LOG_FILE"
if (( WANT_HL2 )); then
    install_hl2_depots
fi
if (( WANT_TF2 )); then
    run_steamcmd_app "$TF2_APP_ID" "Team Fortress 2 dedicated-server content" "$TF2_DIR" linux || die "Team Fortress 2 dedicated-server content installation failed. Check the SteamCMD log: $LOG_FILE"
    if [[ -d "$TF2_DIR/tf" ]]; then
        if (( TF2_INSTALL_CLEAN )); then
            printf '%s\n' "$TF2_APP_ID" > "$TF2_DIR/.fc-tf2-content-appid"
        fi
        say "Verified TF2 content directory: $TF2_DIR/tf"
    else
        warn "The dedicated-server package did not produce the expected tf/ directory: $TF2_DIR/tf"
        die "Team Fortress 2 content was not verified."
    fi
fi

# Optional apps warn and continue so one unavailable optional licence/depot
# does not discard already completed downloads.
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
    cp "$CFG_DIR/server_example.cfg" "$CFG_DIR/server.cfg"
    say "Created server.cfg from FC's supplied server_example.cfg."
elif [[ -f "$CFG_DIR/server.cfg" ]]; then
    say "Existing server.cfg preserved."
else
    warn "FC's server_example.cfg was not found; no server.cfg was created."
fi
if [[ -f "$CFG_DIR/mapcycle_default.txt" && ! -e "$CFG_DIR/mapcycle.txt" ]]; then
    cp "$CFG_DIR/mapcycle_default.txt" "$CFG_DIR/mapcycle.txt"
    say "Created mapcycle.txt from FC's supplied default."
fi
if [[ -f "$CFG_DIR/motd_default.txt" && ! -e "$CFG_DIR/motd.txt" ]]; then
    cp "$CFG_DIR/motd_default.txt" "$CFG_DIR/motd.txt"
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
if [[ ! -s "$HL2_DIR/hl2/hl2_misc_dir.vpk" || ! -d "$TF2_DIR/tf" ]]; then
    say "${BOLD_RED}FC CONTENT WARNING: Fortress Connected cannot run until both Half-Life 2 and Team Fortress 2 are installed.${RESET}"
    [[ -s "$HL2_DIR/hl2/hl2_misc_dir.vpk" ]] || say "  Missing Half-Life 2 base VPK content: $HL2_DIR"
    [[ -d "$TF2_DIR/tf" ]] || say "  Missing Team Fortress 2 content: $TF2_DIR"
    say "Rerun this installer and answer Y to the missing game's installation prompt when ready."
else
    say "Required HL2 mountable VPK content and TF2 content directory were found."
fi
say ""
say "Selected game content is installed in separate directories under:"
say "  $STEAM_COMMON_DIR"
say "FC's own fc_tfsdk/content mount-definition files have been left intact."
say "HL2 was installed/updated from explicit AppID 220 depots only; no HL2 Workshop subscriptions were imported."
say "FC, TF2, and optional games still use app_update; this HL2-specific method does not disable Workshop behavior for those other apps."
say ""
say "IMPORTANT: this version does not register a systemd service or guess the dedicated-server launch command."
say "We still need to verify dedicated-mode startup against the installed FC build before automating headless startup."
say ""
say "You can rerun this script later to update installed apps or add optional game content."
say "============================================================"
