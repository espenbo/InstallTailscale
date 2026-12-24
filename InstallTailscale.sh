#!/bin/bash
#
# InstallTailscale.sh - install or update Tailscale from pkgs.tailscale.com
#
# Supported paths:
#   amd64            -> official per-distro install script (apt/yum/zypper/...)
#   arm / arm64 / 386 -> static binaries + init.d service (for distros without
#                        a package manager entry, e.g. embedded/WAGO targets)
#
# WAGO PFC/CC100/TP (detected automatically):
#   The root filesystem is tiny (~274MB on a PFC100 G2, ~60MB free from the
#   factory). In Dec 2026 a PFC100 hung completely - CODESYS KBus watchdog,
#   WBM, SSH and OPC UA all dead - because Tailscale filled "/": binaries 70MB
#   in /usr plus 28MB of tailscaled.log*.txt in /var/lib/tailscale, and
#   tailscaled then failed to rewrite /etc/resolv.conf and left it missing.
#   On WAGO targets this script therefore by default:
#     * installs the binaries in /home (--install-to-home),
#     * keeps state AND logs in /home (--statedir + TS_LOGS_DIR),
#     * runs tailscaled at lower CPU priority (nice 10),
#     * caps local log files at start-up,
#     * warns if /etc/resolv.conf is missing (Tailscale still manages DNS
#       by default; use --no-accept-dns to leave DNS to WBM),
#     * migrates an existing /var/lib/tailscale state into /home,
#     * refuses an in-place install that leaves the root fs with too little
#       free space.

set -u

URL="https://pkgs.tailscale.com/stable/"
APP_MAIN_NAME=tailscale
APP_MAIN_NAME_DEMON=tailscaled
LOGFILE="output.txt"
OS1="platform"
OS_type="Arch"
OS_ID="__"
OS_NAME="__"
VERSION_ID="__"
VERSION_CODENAME="__"
# Needs room for: the downloaded tarball (~35MB) + the extracted binaries
# (~65MB) + a backup copy of each currently-installed binary (~65MB), all on
# the same extraction filesystem (backups go in a sibling directory there).
# 200MB gives comfortable headroom.
MIN_REQUIRED_SPACE_MB=200
EXTRACTION_DIR=""
DATA=""
STATE_DIR="/var/lib/tailscale"
STATE_FILE="${STATE_DIR}/tailscaled.state"
INIT_SCRIPT="/etc/init.d/tailscale"
TS_CLI="/usr/sbin/${APP_MAIN_NAME}"
TS_DAEMON="/usr/bin/${APP_MAIN_NAME_DEMON}"
# "inplace": install to /usr/sbin and /usr/bin (default).
# "home":    install to HOME_INSTALL_DIR and symlink from /usr/sbin, /usr/bin
#            (--install-to-home), for root filesystems that are too small.
INSTALL_MODE="inplace"
INSTALL_MODE_FORCED=false
HOME_INSTALL_DIR="/home/tailscale-bin"
# State directory used in "home" mode. tailscaled's local log files
# (tailscaled.log1.txt/log2.txt, which grew to 28MB on a WAGO PFC) are
# written here too via TS_LOGS_DIR.
HOME_STATE_DIR="/home/tailscale-state"
OLD_STATE_DIR="/var/lib/tailscale"
# An in-place install must leave at least this much free on the target
# filesystem (both conditions), otherwise it is refused.
ROOT_MIN_FREE_AFTER_MB=50
ROOT_MIN_FREE_AFTER_PCT=20
# Local tailscaled log files larger than this are deleted by the init script
# before tailscaled starts.
MAX_LOGFILE_KB=5120
# Let Tailscale manage DNS (MagicDNS). --no-accept-dns leaves DNS to the
# system (on WAGO: WBM).
ACCEPT_DNS=true
# Extra tailscaled arguments written into the init script.
NO_LOGS_NO_SUPPORT=false
NO_LOGS_FORCED=false
IS_WAGO=false

# Rough floor for a "plausible" system clock. WAGO PFC targets can boot with
# an unset RTC (dead backup battery, never NTP-synced) at an arbitrary early
# date, which makes TLS certificate validation fail with a confusing curl
# error rather than an obvious clock error. Bump this forward occasionally
# so it doesn't itself become stale.
MIN_PLAUSIBLE_DATE="2026-12-01"
NTP_SERVERS=(pool.ntp.org time.google.com time.cloudflare.com)

echo "" > "$LOGFILE"

# Color variables
green='\e[32m'
red="\e[31m"
clear='\e[0m'
yellow='\e[33m'

function prettyBox () {
  case $1 in
    CURRENT) color=$yellow ;;
    COMPLETE) color=$green ;;
    FAILED) color=$red ;;
    *) color=$clear ;;
  esac
  echo -e "[ ${color}${1}${clear}  ] ${2}" >&2
}

function requireRoot () {
  if [[ "$(id -u)" -ne 0 ]]; then
    prettyBox FAILED "This script must be run as root."
    exit 1
  fi
}

# Function to check if the system uses systemd
function uses_systemd () {
  [[ $(ps --no-headers -o comm 1 2>/dev/null) == "systemd" ]]
}

# True if the system clock is earlier than MIN_PLAUSIBLE_DATE. If "date -d"
# isn't supported on this target, the check is skipped (returns false)
# rather than risking a false positive on an unfamiliar date implementation.
function clockLooksImplausible () {
  local min_epoch now_epoch
  min_epoch=$(date -d "$MIN_PLAUSIBLE_DATE" +%s 2>/dev/null) || return 1
  now_epoch=$(date +%s)
  [[ "$now_epoch" -lt "$min_epoch" ]]
}

# Tries each configured NTP server in turn until one succeeds in setting the
# clock. Each attempt is capped at 10s so an unreachable server (blocked UDP
# 123 on an industrial network, for example) doesn't hang the install.
function trySyncClockViaNtp () {
  if ! command -v ntpclient >/dev/null 2>&1; then
    return 1
  fi

  local server run_ntpclient
  if command -v timeout >/dev/null 2>&1; then
    run_ntpclient() { timeout 10 ntpclient -s -c 1 -h "$1" >/dev/null 2>&1; }
  else
    run_ntpclient() { ntpclient -s -c 1 -h "$1" >/dev/null 2>&1; }
  fi

  for server in "${NTP_SERVERS[@]}"; do
    prettyBox CURRENT "Trying to sync clock via ntpclient against ${server}..."
    if run_ntpclient "$server"; then
      # Best-effort: persist to the RTC so the fix survives a reboot even
      # without a running NTP daemon. Failure here is not fatal.
      command -v hwclock >/dev/null 2>&1 && hwclock -w >/dev/null 2>&1
      return 0
    fi
  done
  return 1
}

# Fails fast with a clear message if the clock is unreliable, rather than
# letting the real cause surface later as an opaque curl SSL error.
function checkSystemClock () {
  if ! clockLooksImplausible; then
    return 0
  fi

  prettyBox CURRENT "System clock looks wrong (currently: $(date)). This will break TLS certificate validation."

  if trySyncClockViaNtp; then
    if clockLooksImplausible; then
      prettyBox FAILED "NTP sync ran but clock still looks wrong (now: $(date))."
    else
      prettyBox COMPLETE "Clock synced via NTP: $(date)"
      return 0
    fi
  else
    prettyBox FAILED "ntpclient not available or all NTP servers unreachable."
  fi

  prettyBox FAILED "Cannot continue with an unreliable system clock (currently: $(date))."
  echo "Set it manually, e.g.: date -s \"YYYY-MM-DD HH:MM:SS\"" >&2
  echo "Then re-run this script." >&2
  return 1
}

# True on WAGO controllers (PFC100/200, CC100, Touch Panel 600 ...).
function detectWago () {
  if [[ -d /etc/config-tools ]] || grep -qi wago /etc/os-release 2>/dev/null \
     || [[ -x /usr/bin/codesys3 ]]; then
    IS_WAGO=true
  fi
}

# Applies the WAGO defaults unless the user overrode them on the command line.
function applyWagoDefaults () {
  $IS_WAGO || return 0
  prettyBox CURRENT "WAGO controller detected - using small-root-fs defaults (binaries, state and logs in /home)."
  $INSTALL_MODE_FORCED || INSTALL_MODE="home"
  # --no-logs-no-support is NOT a WAGO default: a tailnet that requires
  # logging stops the node right after it connects (Running -> Stopped,
  # "tailnet requires logging to be enabled"). Local logs live in /home.
}

# State directory for the selected mode.
function stateDirForMode () {
  if [[ "$1" == "home" ]]; then
    echo "$HOME_STATE_DIR"
  else
    echo "$OLD_STATE_DIR"
  fi
}

# True if $1 is on a RAM-backed filesystem (tmpfs/ramfs/devtmpfs).
function isRamFs () {
  local mnt type
  mnt="$(df -kP "$1" 2>/dev/null | awk 'NR==2{print $NF}')"
  type="$(awk -v m="$mnt" '$2==m{t=$3} END{print t}' /proc/mounts 2>/dev/null)"
  [[ "$type" == "tmpfs" || "$type" == "ramfs" || "$type" == "devtmpfs" ]]
}

function getInstalledVersion () {
  if command -v "$APP_MAIN_NAME" >/dev/null 2>&1; then
    "$APP_MAIN_NAME" version 2>/dev/null | head -n1
  fi
}

function detectplatform () {
  OS1="$(uname | tr '[:upper:]' '[:lower:]')"
  if ! [[ $OS1 == "linux" || $OS1 == "darwin" ]]; then
    prettyBox FAILED "OS not supported"
    exit 2
  fi
}

function detectarchitecture () {
  local raw
  raw="$(uname -m)"
  case "$raw" in
    x86_64|amd64)
      OS_type='amd64'
      ;;
    i?86|x86)
      OS_type='386'
      ;;
    aarch64|arm64)
      OS_type='arm64'
      ;;
    armv6l|armv7l|armv6|arm)
      OS_type='arm'
      ;;
    *)
      prettyBox FAILED "CPU architecture ${raw} not supported"
      exit 2
      ;;
  esac
}

function loadOsRelease () {
  if [[ -r /etc/os-release ]]; then
    OS_ID=$(awk -F= '/^ID=/{print $2}' /etc/os-release | tr -d '"')
    OS_NAME=$(awk -F= '/^PRETTY_NAME=/{print $2}' /etc/os-release | tr -d '"')
    VERSION_ID=$(awk -F= '/^VERSION_ID=/{print $2}' /etc/os-release | tr -d '"')
    VERSION_CODENAME=$(awk -F= '/^VERSION_CODENAME=/{print $2}' /etc/os-release | tr -d '"')
  fi
  [[ -z "$VERSION_CODENAME" ]] && VERSION_CODENAME="N/A"
}

function showInstallSummary () {
  local installed_version
  installed_version="$(getInstalledVersion)"
  echo -e "------------------------------------------------"
  echo -e "| Install Summary"
  echo -e "------------------------------------------------"
  echo -e "| Target Operating System:       ${green}${OS1}${clear}"
  echo -e "| Distribution Name:             ${green}${OS_NAME}${clear}"
  echo -e "| Distribution ID:                ${green}${OS_ID}${clear}"
  echo -e "| Distribution Version ID:       ${green}${VERSION_ID}${clear}"
  echo -e "| Distribution Version Codename: ${green}${VERSION_CODENAME}${clear}"
  echo -e "| Target Arch:                   ${green}${OS_type}${clear}"
  echo -e "| Currently installed version:   ${green}${installed_version:-not installed}${clear}"
  echo -e "| URL:                           ${URL}${clear}"
  echo -e "------------------------------------------------"
}

# --- Static-binary download helpers -----------------------------------

# Fetches the stable package index once and caches it in $DATA.
function fetchStablePage () {
  if [[ -n "$DATA" ]]; then
    return 0
  fi
  DATA=$(curl -fsS "$URL") || {
    prettyBox FAILED "Could not fetch ${URL}"
    return 1
  }
}

# Looks up the static tarball filename for a given arch label (386/amd64/arm/arm64/...)
# by matching the "<li>arch: <a href="...">" line on the stable static-binaries page.
function findStaticBinaryFilename () {
  local arch_label="$1"
  fetchStablePage || return 1
  echo "$DATA" | sed -n "s#.*<li>${arch_label}: <a href=\"\([^\"]*\)\">.*#\1#p" | head -n1
}

# Extracts the version embedded in a tailscale_<version>_<arch>.tgz filename.
function versionFromFilename () {
  local filename="$1"
  local arch_label="$2"
  echo "$filename" | sed -n "s/^tailscale_\(.*\)_${arch_label}\.tgz\$/\1/p"
}

# Find a mount point with enough free space for extraction
function find_available_mountpoint () {
  local min_space_kb=$((MIN_REQUIRED_SPACE_MB * 1024))
  local best_point=""
  local best_space_kb=0

  while read -r line; do
    local mount avail
    mount=$(awk '{print $NF}' <<< "$line")
    avail=$(awk '{print $(NF-2)}' <<< "$line")
    # Never stage ~200MB on a RAM disk: on a 512MB PLC that starves the
    # runtime of memory.
    if isRamFs "$mount"; then
      continue
    fi
    if [[ "$avail" =~ ^[0-9]+$ ]] && (( avail >= min_space_kb )) && (( avail > best_space_kb )); then
      best_space_kb=$avail
      best_point=$mount
    fi
  done < <(df -kP | tail -n +2)

  [[ -z "$best_point" ]] && return 1
  printf "%s\n" "$best_point"
}

# Prepare an extraction directory with enough free space.
function prepare_extraction_target () {
  local mountpoint
  if ! mountpoint=$(find_available_mountpoint); then
    prettyBox FAILED "No filesystem with enough space available"
    return 1
  fi

  EXTRACTION_DIR="$mountpoint/tailscale_extract.$$"
  rm -rf "$EXTRACTION_DIR"
  mkdir -p "$EXTRACTION_DIR"
  if [[ ! -w "$EXTRACTION_DIR" ]]; then
    prettyBox FAILED "Cannot write to $EXTRACTION_DIR"
    return 1
  fi
}

# Downloads and extracts the static tarball, validates that both binaries
# execute, and echoes the path to the extracted directory on success.
# Existing installed binaries are left untouched until installBinaries
# is called - a failure here never affects a running installation.
function downloadAndStageBinaries () {
  local full_url="$1"
  local archive_name extracted_dir archive_path

  archive_name="$(basename "$full_url")"

  if ! prepare_extraction_target; then
    prettyBox FAILED "Could not prepare a download/extraction directory"
    return 1
  fi

  archive_path="${EXTRACTION_DIR}/${archive_name}"
  prettyBox CURRENT "Downloading ${full_url}"
  if ! curl -fL -o "$archive_path" "$full_url"; then
    prettyBox FAILED "Download failed: ${full_url}"
    rm -rf "$EXTRACTION_DIR"
    return 1
  fi

  prettyBox CURRENT "Extracting ${archive_name}"
  if ! tar -xzf "$archive_path" -C "$EXTRACTION_DIR"; then
    prettyBox FAILED "Failed to extract ${archive_name}"
    rm -rf "$EXTRACTION_DIR"
    return 1
  fi

  extracted_dir="${EXTRACTION_DIR}/$(basename "$archive_name" .tgz)"
  if [[ ! -x "${extracted_dir}/tailscale" || ! -x "${extracted_dir}/tailscaled" ]]; then
    prettyBox FAILED "Downloaded archive did not contain both binaries"
    rm -rf "$EXTRACTION_DIR"
    return 1
  fi

  local downloaded_version
  downloaded_version="$("${extracted_dir}/tailscale" version 2>/dev/null | head -n1)"
  if [[ -z "$downloaded_version" ]]; then
    prettyBox FAILED "Downloaded tailscale binary did not run"
    rm -rf "$EXTRACTION_DIR"
    return 1
  fi
  prettyBox COMPLETE "Downloaded and validated Tailscale ${downloaded_version}"

  printf "%s\n" "$extracted_dir"
}

# Prints a file's size in bytes. Uses "wc -c" rather than "stat -c%s": several
# embedded BusyBox builds (confirmed on at least one WAGO PFC target) ship
# stat without format-string support, while wc -c is essentially universal.
function fileSizeBytes () {
  wc -c < "$1" 2>/dev/null | tr -d '[:space:]'
}

# --- Install planning ------------------------------------------------------
#
# History: an earlier version had a "reduced-safety mode" for full root
# filesystems that deleted the old binary first and assumed that freed its
# space. It does not when tailscaled is running: the process keeps its
# deleted binary allocated until it exits. On a 100% full WAGO root fs this
# left both binaries truncated, and the failure path then deleted the backups
# too. The rules now are:
#   * every space check happens BEFORE anything is touched, and a deleted
#     binary is never counted as freed space;
#   * binaries are only ever replaced by an atomic rename;
#   * backups are kept on failure and their location is printed;
#   * if the root fs is too small, abort, or (with --install-to-home) put the
#     binaries on a roomier filesystem and symlink them from /usr.

# Prints the mount point of the filesystem holding path $1.
function mountPointOf () {
  df -kP "$1" 2>/dev/null | awk 'NR==2{print $NF}'
}

# Prints free space in KB on the filesystem holding path $1 (0 if unknown).
function freeKbOf () {
  local kb
  kb=$(df -kP "$1" 2>/dev/null | awk 'NR==2{print $4}')
  [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
  echo "$kb"
}

# Bytes -> KB with a 10% margin for filesystem block overhead, rounded up.
function withMarginKb () {
  echo $(( ($1 * 11 / 10 / 1024) + 1 ))
}

# Size in bytes of an existing binary (following symlinks), or 0.
function existingSizeBytes () {
  local size=0
  [[ -f "$1" ]] && size=$(fileSizeBytes "$1")
  [[ "$size" =~ ^[0-9]+$ ]] || size=0
  echo "$size"
}

# Prints the PID of a running tailscaled, if any.
function tailscaledPid () {
  pidof tailscaled 2>/dev/null | awk '{print $1}'
}

# If both installed binaries are already symlinks into the same directory
# (a previous --install-to-home install), prints that directory so updates
# keep using it without the flag having to be repeated.
function existingHomeInstallDir () {
  local sbin_bin="$1" bin_bin="$2" d1 d2
  [[ -L "$sbin_bin" && -L "$bin_bin" ]] || return 1
  d1="$(dirname "$(readlink "$sbin_bin")")"
  d2="$(dirname "$(readlink "$bin_bin")")"
  [[ "$d1" == "$d2" && "$d1" == /* ]] || return 1
  printf "%s\n" "$d1"
}

# Checks that the filesystem(s) holding /usr/sbin and /usr/bin can each take
# a complete new copy of the binary next to the old one (summed when they
# share a filesystem). Nothing is changed by this function.
function preflightInPlace () {
  local extracted_dir="$1" sbin_bin="$2" bin_bin="$3"
  local s1 s2 n1 n2 m1 m2 free need

  s1=$(existingSizeBytes "${extracted_dir}/tailscale")
  s2=$(existingSizeBytes "${extracted_dir}/tailscaled")
  n1=$(withMarginKb "$s1")
  n2=$(withMarginKb "$s2")
  m1=$(mountPointOf "$(dirname "$sbin_bin")")
  m2=$(mountPointOf "$(dirname "$bin_bin")")

  local -a checks
  if [[ "$m1" == "$m2" ]]; then
    checks=("$(dirname "$sbin_bin")|$m1|$((n1 + n2))")
  else
    checks=("$(dirname "$sbin_bin")|$m1|$n1" "$(dirname "$bin_bin")|$m2|$n2")
  fi

  local entry dir mnt ok=true total left min_left
  for entry in "${checks[@]}"; do
    IFS='|' read -r dir mnt need <<< "$entry"
    free=$(freeKbOf "$dir")
    if (( free < need )); then
      prettyBox FAILED "Not enough free space on ${mnt} for a safe install (have ${free}KB, need ~${need}KB)."
      ok=false
      continue
    fi
    # Also require headroom AFTER the install. The old binaries are replaced,
    # but tailscaled keeps a deleted binary allocated until it restarts, so
    # their space is not counted as freed. A root fs left nearly full is what
    # took a WAGO PFC down (logs, resolv.conf and the runtime all need room).
    total=$(df -kP "$dir" 2>/dev/null | awk 'NR==2{print $2}')
    [[ "$total" =~ ^[0-9]+$ ]] || total=0
    left=$(( free - need ))
    min_left=$(( ROOT_MIN_FREE_AFTER_MB * 1024 ))
    if (( total * ROOT_MIN_FREE_AFTER_PCT / 100 > min_left )); then
      min_left=$(( total * ROOT_MIN_FREE_AFTER_PCT / 100 ))
    fi
    if (( left < min_left )); then
      prettyBox FAILED "Installing on ${mnt} would leave only ${left}KB free (minimum ${min_left}KB = ${ROOT_MIN_FREE_AFTER_MB}MB and ${ROOT_MIN_FREE_AFTER_PCT}% of ${total}KB)."
      ok=false
    fi
  done

  if ! $ok; then
    prettyBox FAILED "Nothing has been changed. The running Tailscale is untouched."
    echo "Options:" >&2
    echo "  * Free up space on the root filesystem and run the script again, or" >&2
    echo "  * run again with --install-to-home to put the binaries in ${HOME_INSTALL_DIR}" >&2
    echo "    (free there: $(freeKbOf "$(dirname "$HOME_INSTALL_DIR")")KB) and symlink them from /usr/sbin and /usr/bin." >&2
    return 1
  fi
  return 0
}

# Checks that $home_dir can hold the new binaries plus a backup of the old
# ones, and that symlinks can be created next to the installed binaries even
# on a full root fs. Nothing is changed except a test symlink that is
# removed again.
function preflightHome () {
  local extracted_dir="$1" sbin_bin="$2" bin_bin="$3" home_dir="$4"
  local parent need free bytes probe d

  parent="$home_dir"
  while [[ ! -d "$parent" ]]; do parent="$(dirname "$parent")"; done

  if isRamFs "$parent"; then
    prettyBox FAILED "${home_dir} is on a RAM filesystem (lost at reboot, uses PLC memory). Choose a persistent directory. Nothing has been changed."
    return 1
  fi

  bytes=$(( $(existingSizeBytes "${extracted_dir}/tailscale") + $(existingSizeBytes "${extracted_dir}/tailscaled") ))
  bytes=$(( bytes + $(existingSizeBytes "$sbin_bin") + $(existingSizeBytes "$bin_bin") ))
  need=$(withMarginKb "$bytes")
  free=$(freeKbOf "$parent")
  if (( free < need )); then
    prettyBox FAILED "Not enough free space on $(mountPointOf "$parent") for ${home_dir} (have ${free}KB, need ~${need}KB). Nothing has been changed."
    return 1
  fi

  for d in "$(dirname "$sbin_bin")" "$(dirname "$bin_bin")"; do
    probe="${d}/.tailscale-link-test.$$"
    if ! ln -s "$home_dir/probe" "$probe" 2>/dev/null; then
      prettyBox FAILED "Cannot create a symlink in ${d} (filesystem full of inodes, or read-only). Nothing has been changed."
      rm -f "$probe"
      return 1
    fi
    rm -f "$probe"
  done
  return 0
}

# --- Installation ---------------------------------------------------------

# Atomically replaces $2 with a copy of $1: stage as $2.new on the same
# filesystem, then rename. $2 stays intact until the rename succeeds.
function atomicReplace () {
  local src="$1" dest="$2"
  if ! cp "$src" "${dest}.new"; then
    rm -f "${dest}.new"
    return 1
  fi
  chmod 755 "${dest}.new"
  chown root:root "${dest}.new" 2>/dev/null
  if ! mv -f "${dest}.new" "$dest"; then
    rm -f "${dest}.new"
    return 1
  fi
  return 0
}

# Atomically points symlink $2 at $1 (replacing a file or an older link).
function atomicSymlink () {
  local target="$1" link="$2" tmp
  [[ -L "$link" && "$(readlink "$link")" == "$target" ]] && return 0
  tmp="${link}.lnk.$$"
  rm -f "$tmp"
  if ! ln -s "$target" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! mv -f "$tmp" "$link"; then
    rm -f "$tmp"
    return 1
  fi
  return 0
}

# Copies the currently installed binary $1 (following symlinks) to $2. For
# tailscaled, falls back to the running process image (/proc/<pid>/exe) if
# the file on disk is missing or broken. Returns 0 if there was nothing to
# back up.
function backupBinary () {
  local src="$1" bak="$2" pid
  if [[ -x "$src" && -s "$src" ]] && { "$src" --version >/dev/null 2>&1 || "$src" version >/dev/null 2>&1; }; then
    cp -pL "$src" "$bak" && return 0
    rm -f "$bak"
    return 1
  fi
  if [[ "$(basename "$src")" == "tailscaled" ]]; then
    pid="$(tailscaledPid)"
    if [[ -n "$pid" && -r "/proc/${pid}/exe" ]]; then
      prettyBox CURRENT "${src} is missing or broken on disk; backing up the running tailscaled from /proc/${pid}/exe"
      cp "/proc/${pid}/exe" "$bak" && chmod 755 "$bak" && return 0
      rm -f "$bak"
      return 1
    fi
  fi
  [[ -e "$src" ]] && prettyBox CURRENT "${src} exists but does not run; not backing it up"
  return 0
}

# Prints manual recovery instructions after a failed install.
function printRecoveryHelp () {
  local backup_dir="$1" pid
  pid="$(tailscaledPid)"
  echo "" >&2
  prettyBox FAILED "Install failed. Backups of the previous binaries are kept in: ${backup_dir}"
  if [[ -n "$pid" ]]; then
    echo "tailscaled (PID ${pid}) is still running from memory. Do NOT reboot or stop it" >&2
    echo "until working binaries are in place, or remote access over Tailscale is lost." >&2
    echo "The running daemon can always be saved with: cp /proc/${pid}/exe /home/tailscaled.saved" >&2
  fi
  echo "Check with: ls -lL /usr/sbin/tailscale /usr/bin/tailscaled; tailscale version" >&2
}

# Backs up whatever is currently installed into $backup_dir, then installs
# the validated binaries from $extracted_dir.
#   mode "inplace": atomic rename into /usr/sbin and /usr/bin.
#   mode "home":    atomic rename into $home_dir, then symlink from /usr.
# All space checks have already passed (preflight*). Returns 1 on failure,
# leaving the backups in place.
function installBinaries () {
  local extracted_dir="$1" backup_dir="$2" mode="$3" home_dir="$4"
  local sbin_bin="$TS_CLI"
  local bin_bin="$TS_DAEMON"
  local sbin_bak="${backup_dir}/${APP_MAIN_NAME}.bak"
  local bin_bak="${backup_dir}/${APP_MAIN_NAME_DEMON}.bak"

  mkdir -p "$backup_dir" || { prettyBox FAILED "Could not create ${backup_dir}"; return 1; }
  if ! backupBinary "$sbin_bin" "$sbin_bak" || ! backupBinary "$bin_bin" "$bin_bak"; then
    prettyBox FAILED "Could not back up the current binaries to ${backup_dir}. Nothing has been changed."
    return 1
  fi

  if [[ "$mode" == "home" ]]; then
    mkdir -p "$home_dir" || { prettyBox FAILED "Could not create ${home_dir}. Nothing has been changed."; return 1; }

    # Stage both, and prove they can execute from there (catches a noexec
    # mount), before anything visible changes.
    local f
    for f in "$APP_MAIN_NAME" "$APP_MAIN_NAME_DEMON"; do
      if ! cp "${extracted_dir}/${f}" "${home_dir}/${f}.new"; then
        prettyBox FAILED "Could not copy ${f} to ${home_dir}. Nothing has been changed."
        rm -f "${home_dir}/${APP_MAIN_NAME}.new" "${home_dir}/${APP_MAIN_NAME_DEMON}.new"
        return 1
      fi
      chmod 755 "${home_dir}/${f}.new"
      chown root:root "${home_dir}/${f}.new" 2>/dev/null
    done
    if ! "${home_dir}/${APP_MAIN_NAME}.new" version >/dev/null 2>&1 || \
       ! "${home_dir}/${APP_MAIN_NAME_DEMON}.new" --version >/dev/null 2>&1; then
      prettyBox FAILED "Binaries do not run from ${home_dir} (is it mounted noexec?). Nothing has been changed."
      rm -f "${home_dir}/${APP_MAIN_NAME}.new" "${home_dir}/${APP_MAIN_NAME_DEMON}.new"
      return 1
    fi
    for f in "$APP_MAIN_NAME" "$APP_MAIN_NAME_DEMON"; do
      if ! mv -f "${home_dir}/${f}.new" "${home_dir}/${f}"; then
        prettyBox FAILED "Could not move ${f}.new into place in ${home_dir}"
        return 1
      fi
    done

    if ! atomicSymlink "${home_dir}/${APP_MAIN_NAME}" "$sbin_bin"; then
      prettyBox FAILED "Could not link ${sbin_bin} -> ${home_dir}/${APP_MAIN_NAME}. The old ${sbin_bin} is untouched."
      return 1
    fi
    if ! atomicSymlink "${home_dir}/${APP_MAIN_NAME_DEMON}" "$bin_bin"; then
      prettyBox FAILED "Could not link ${bin_bin} -> ${home_dir}/${APP_MAIN_NAME_DEMON}. The old ${bin_bin} is untouched; ${sbin_bin} already points to the new CLI."
      return 1
    fi
    prettyBox COMPLETE "Installed into ${home_dir} and linked from ${sbin_bin} and ${bin_bin}"
    echo "Note: ${home_dir} must be mounted before tailscaled starts at boot." >&2
    return 0
  fi

  if ! atomicReplace "${extracted_dir}/${APP_MAIN_NAME}" "$sbin_bin"; then
    prettyBox FAILED "Installing ${sbin_bin} failed. Nothing has been changed."
    return 1
  fi
  if ! atomicReplace "${extracted_dir}/${APP_MAIN_NAME_DEMON}" "$bin_bin"; then
    prettyBox FAILED "Installing ${bin_bin} failed. ${bin_bin} is untouched; restoring the previous ${sbin_bin}"
    if [[ -f "$sbin_bak" ]] && atomicReplace "$sbin_bak" "$sbin_bin"; then
      prettyBox COMPLETE "Restored previous ${sbin_bin}"
    else
      prettyBox FAILED "Could not restore ${sbin_bin}; the new CLI is left in place (it still works with the old daemon)."
    fi
    return 1
  fi

  prettyBox COMPLETE "Installed ${sbin_bin} and ${bin_bin}"
  return 0
}

function promptRestartTailscaled () {
  prettyBox CURRENT "Do you want to restart the tailscaled service now? (y/N)"
  read -r response
  if ! [[ "$response" =~ ^[Yy]$ ]]; then
    prettyBox CURRENT "Manual restart required to load the new tailscaled binary."
    if uses_systemd; then
      echo "Run: systemctl restart tailscaled"
    else
      echo "Run: ${INIT_SCRIPT} stop && ${INIT_SCRIPT} start"
    fi
    echo "Then verify with: tailscale status"
    return
  fi

  prettyBox CURRENT "If this session is connected over Tailscale, the restart may drop it."
  prettyBox CURRENT "Run the restart detached so it survives an SSH disconnect? (y/N)"
  read -r detach_response

  local restart_cmd
  if uses_systemd; then
    restart_cmd="systemctl restart tailscaled"
  else
    # Use explicit stop+start rather than a "restart" verb: the init script
    # actually on disk may predate ours and only implement start/stop/status.
    restart_cmd="${INIT_SCRIPT} stop; sleep 2; ${INIT_SCRIPT} start"
  fi

  if [[ "$detach_response" =~ ^[Yy]$ ]]; then
    rm -f /tmp/tailscale-restart.log
    nohup bash -c "$restart_cmd; echo RESTART-DONE" >/tmp/tailscale-restart.log 2>&1 </dev/null &
    disown
    prettyBox COMPLETE "Restart triggered in the background. Check /tmp/tailscale-restart.log and 'tailscale status' after reconnecting."
    # Wait for the background restart to finish (stop can take 10 s), so the
    # checks below do not look at a daemon that is about to be stopped.
    local i
    for i in $(seq 1 30); do
      grep -q "RESTART-DONE" /tmp/tailscale-restart.log 2>/dev/null && break
      sleep 1
    done
  else
    bash -c "$restart_cmd" | tee -a "$LOGFILE"
  fi
}

# Writes the init script for state directory $1. An existing script that
# differs is backed up and replaced: an old script would keep state and logs
# on the root filesystem, which is exactly the failure this guards against.
function writeInitdScript () {
  local state_dir="$1"
  local extra_args=""
  local had_existing=false
  $NO_LOGS_NO_SUPPORT && extra_args="--no-logs-no-support"

  prettyBox CURRENT "Creating ${INIT_SCRIPT} init script (state and logs in ${state_dir})."

  local new_script="${INIT_SCRIPT}.new"
  cat > "$new_script" << '__INIT__'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          tailscale
# Required-Start:    $network $local_fs $remote_fs
# Required-Stop:     $network $local_fs $remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Tailscale VPN daemon
### END INIT INFO

DAEMON="/usr/bin/tailscaled"
STATE_DIR="@STATE_DIR@"
STATE="${STATE_DIR}/tailscaled.state"
PIDFILE="/var/run/tailscaled.pid"
EXTRA_ARGS="@EXTRA_ARGS@"
MAX_LOGFILE_KB="@MAX_LOGFILE_KB@"
# Local log files go to the state directory, not /var/lib/tailscale on the
# (small) root filesystem.
TS_LOGS_DIR="$STATE_DIR"
export TS_LOGS_DIR
# tailscaled's own output (errors, state changes). Kept for troubleshooting
# instead of being thrown away; size-capped by cap_logs at every start.
OUTLOG="${STATE_DIR}/tailscaled.out"

# The binaries and state may live on /home, which must be mounted first.
wait_for_files()
{
    COUNT=0
    while [ ! -x "$DAEMON" ] || [ ! -d "$(dirname "$STATE_DIR")" ]; do
        COUNT=$((COUNT + 1))
        if [ "$COUNT" -ge 30 ]; then
            echo "ERROR: $DAEMON or $(dirname "$STATE_DIR") not available after 30 s"
            return 1
        fi
        sleep 1
    done
    return 0
}

# Deletes oversized local log files so they can never fill a filesystem.
cap_logs()
{
    for f in "$STATE_DIR"/tailscaled.log*.txt "$OUTLOG"; do
        [ -f "$f" ] || continue
        SIZE_KB=$(( $(wc -c < "$f") / 1024 ))
        if [ "$SIZE_KB" -gt "$MAX_LOGFILE_KB" ]; then
            echo "Removing oversized log $f (${SIZE_KB} KB)"
            rm -f "$f"
        fi
    done
}

get_pid()
{
    if [ -r "$PIDFILE" ]; then
        PID="$(cat "$PIDFILE" 2>/dev/null)"

        if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
            echo "$PID"
            return 0
        fi

        rm -f "$PIDFILE"
    fi

    PID="$(pidof tailscaled 2>/dev/null | awk '{print $1}')"

    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
        echo "$PID"
        return 0
    fi

    return 1
}

start()
{
    PID="$(get_pid)"

    if [ -n "$PID" ]; then
        echo "tailscaled is already running (PID $PID)"
        echo "$PID" > "$PIDFILE"
        return 0
    fi

    echo "Starting tailscaled..."

    wait_for_files || return 1
    mkdir -p "$STATE_DIR"
    mkdir -p /var/run
    cap_logs

    # Run in its own session, detached from any SSH terminal it was started
    # from (BusyBox setsid execs in place here, so $! stays the daemon's PID).
    SETSID=""
    command -v setsid >/dev/null 2>&1 && SETSID="setsid"
    echo "=== $(date) start: $DAEMON --statedir=$STATE_DIR $EXTRA_ARGS" >> "$OUTLOG"

    # Lower CPU priority: on single-core PLCs the control runtime comes first.
    # shellcheck disable=SC2086
    $SETSID nice -n 10 "$DAEMON" --state="$STATE" --statedir="$STATE_DIR" $EXTRA_ARGS \
        </dev/null >>"$OUTLOG" 2>&1 &

    PID=$!
    echo "$PID" > "$PIDFILE"

    sleep 2

    if kill -0 "$PID" 2>/dev/null; then
        echo "tailscaled started (PID $PID)"
        return 0
    fi

    # If setsid had to fork, $! was the short-lived parent: look it up.
    PID="$(pidof tailscaled 2>/dev/null | awk '{print $1}')"
    if [ -n "$PID" ]; then
        echo "$PID" > "$PIDFILE"
        echo "tailscaled started (PID $PID)"
        return 0
    fi

    echo "ERROR: tailscaled failed to start - see $OUTLOG"
    tail -n 20 "$OUTLOG" 2>/dev/null
    rm -f "$PIDFILE"
    return 1
}

stop()
{
    PID="$(get_pid)"

    if [ -z "$PID" ]; then
        echo "tailscaled is not running"
        rm -f "$PIDFILE"
        return 0
    fi

    echo "Stopping tailscaled (PID $PID)..."

    kill "$PID" 2>/dev/null || {
        echo "ERROR: failed to send SIGTERM to PID $PID"
        return 1
    }

    COUNT=0

    while kill -0 "$PID" 2>/dev/null; do
        COUNT=$((COUNT + 1))

        if [ "$COUNT" -ge 10 ]; then
            echo "ERROR: tailscaled did not stop after 10 seconds"
            return 1
        fi

        sleep 1
    done

    rm -f "$PIDFILE"

    echo "tailscaled stopped"
    return 0
}

status()
{
    PID="$(get_pid)"

    if [ -n "$PID" ]; then
        echo "tailscaled is running (PID $PID)"
        echo "$PID" > "$PIDFILE"
        return 0
    fi

    echo "tailscaled is not running"
    rm -f "$PIDFILE"
    return 3
}

restart()
{
    stop || return 1
    sleep 2
    start
}

case "$1" in
    start)
        start
        ;;
    stop)
        stop
        ;;
    restart)
        restart
        ;;
    status)
        status
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}"
        exit 1
        ;;
esac

exit $?
__INIT__

  # Fill in the placeholders (paths contain only / - _ . and letters).
  sed -i -e "s#@STATE_DIR@#${state_dir}#" -e "s#@EXTRA_ARGS@#${extra_args}#" \
         -e "s#@MAX_LOGFILE_KB@#${MAX_LOGFILE_KB}#" "$new_script"

  if [[ -f "$INIT_SCRIPT" ]]; then
    if cmp -s "$new_script" "$INIT_SCRIPT"; then
      prettyBox COMPLETE "${INIT_SCRIPT} is already up to date."
      rm -f "$new_script"
      ensureAutostart
      return 0
    fi
    prettyBox CURRENT "${INIT_SCRIPT} differs from the current version; backing it up to ${INIT_SCRIPT}.bak and replacing it."
    had_existing=true
  fi

  if ! sh -n "$new_script" 2>/dev/null; then
    prettyBox FAILED "Generated init script failed syntax check, nothing changed"
    rm -f "$new_script"
    return 1
  fi

  chown root:root "$new_script"
  chmod 755 "$new_script"

  if $had_existing; then
    if ! cp -p "$INIT_SCRIPT" "${INIT_SCRIPT}.bak"; then
      prettyBox FAILED "Could not back up ${INIT_SCRIPT}, nothing changed"
      rm -f "$new_script"
      return 1
    fi
  fi

  if ! mv "$new_script" "$INIT_SCRIPT"; then
    prettyBox FAILED "Failed to install ${INIT_SCRIPT}, restoring previous version"
    if $had_existing && [[ -f "${INIT_SCRIPT}.bak" ]]; then
      mv "${INIT_SCRIPT}.bak" "$INIT_SCRIPT"
    fi
    rm -f "$new_script"
    return 1
  fi

  prettyBox COMPLETE "Installed ${INIT_SCRIPT}"
  ensureAutostart
}

function ensureAutostart () {
  if [[ -d /etc/rc.d && ! -e /etc/rc.d/S99_tailscale ]]; then
    ln -s "$INIT_SCRIPT" /etc/rc.d/S99_tailscale 2>/dev/null
  fi

  if [[ -L /etc/rc.d/S99_tailscale ]]; then
    prettyBox COMPLETE "Autostart enabled (/etc/rc.d/S99_tailscale)."
  elif command -v update-rc.d >/dev/null; then
    update-rc.d tailscale defaults
    prettyBox COMPLETE "Tailscale init script created and enabled with update-rc.d."
  else
    prettyBox CURRENT "No /etc/rc.d and no update-rc.d - enable ${INIT_SCRIPT} at boot manually."
  fi
}

# Copies an existing state from OLD_STATE_DIR to $1 (without log files) so the
# node keeps its identity and does not have to be re-authorised, and deletes
# the old log files to free the root filesystem. The old state file itself is
# left in place as a backup (a few KB). Safe to run while tailscaled is
# running: the daemon only switches to the new directory when restarted.
function migrateStateDir () {
  local new_dir="$1"
  [[ "$new_dir" == "$OLD_STATE_DIR" ]] && return 0

  mkdir -p "$new_dir" || { prettyBox FAILED "Could not create ${new_dir}"; return 1; }
  chmod 700 "$new_dir"

  if [[ -f "${OLD_STATE_DIR}/tailscaled.state" && ! -f "${new_dir}/tailscaled.state" ]]; then
    prettyBox CURRENT "Moving Tailscale state from ${OLD_STATE_DIR} to ${new_dir}"
    local item
    for item in "${OLD_STATE_DIR}"/* ; do
      [[ -e "$item" ]] || continue
      case "$(basename "$item")" in
        tailscaled.log*.txt) continue ;;
      esac
      cp -a "$item" "${new_dir}/" || { prettyBox FAILED "Could not copy ${item} to ${new_dir}"; return 1; }
    done
    prettyBox COMPLETE "State copied to ${new_dir} (old ${OLD_STATE_DIR}/tailscaled.state kept as backup)."
  fi

  if ls "${OLD_STATE_DIR}"/tailscaled.log*.txt >/dev/null 2>&1; then
    rm -f "${OLD_STATE_DIR}"/tailscaled.log*.txt
    prettyBox COMPLETE "Removed old log files from ${OLD_STATE_DIR}"
  fi
  return 0
}

# Writes the init script and migrates state for $1 (install mode).
function configureService () {
  local mode="$1" state_dir
  state_dir="$(stateDirForMode "$mode")"
  migrateStateDir "$state_dir" || return 1
  if ! uses_systemd; then
    writeInitdScript "$state_dir" || return 1
  elif [[ "$state_dir" != "$OLD_STATE_DIR" ]]; then
    prettyBox CURRENT "systemd system: set --statedir=${state_dir} and TS_LOGS_DIR=${state_dir} in the tailscaled unit yourself."
  fi
  echo "Root filesystem now: $(df -h / | awk 'NR==2{print $4" free ("$5" used)"}')" >&2
}

# --- Per-architecture install paths ------------------------------------

# Handles the static-binary install/update path shared by arm, arm64 and 386.
function installStaticBinaries () {
  local arch_label="$1"
  local filename target_version current_version full_url extracted_dir

  filename="$(findStaticBinaryFilename "$arch_label")"
  if [[ -z "$filename" ]]; then
    prettyBox FAILED "No static binary found on ${URL} for arch '${arch_label}'"
    exit 1
  fi

  target_version="$(versionFromFilename "$filename" "$arch_label")"
  current_version="$(getInstalledVersion)"
  full_url="${URL}${filename}"

  echo "Installed version: ${current_version:-not installed}"
  echo "Available version:  ${target_version:-unknown} (${filename})"

  local up_to_date=false
  [[ -n "$current_version" && "$current_version" == "$target_version" ]] && up_to_date=true

  if $up_to_date; then
    local cur_dir
    if [[ "$INSTALL_MODE" == "home" ]] && ! cur_dir="$(existingHomeInstallDir "$TS_CLI" "$TS_DAEMON")"; then
      prettyBox CURRENT "Tailscale ${current_version} is up to date but installed on the root filesystem; relocating to ${HOME_INSTALL_DIR}."
    else
      prettyBox COMPLETE "Tailscale ${current_version} is already up to date. Checking service configuration only."
      local cfg_mode="inplace"
      cur_dir="$(existingHomeInstallDir "$TS_CLI" "$TS_DAEMON")" && cfg_mode="home"
      configureService "$cfg_mode"
      return $?
    fi
  fi

  if [[ -n "$current_version" ]] && ! $up_to_date; then
    prettyBox CURRENT "Update tailscale ${current_version} -> ${target_version}? (y/N)"
    read -r response
    if ! [[ "$response" =~ ^[Yy]$ ]]; then
      prettyBox CURRENT "Update aborted."
      return 0
    fi
  fi

  extracted_dir="$(downloadAndStageBinaries "$full_url")" || exit 1

  # downloadAndStageBinaries runs in a subshell (it's captured via $()), so
  # its EXTRACTION_DIR assignment never reaches this shell - derive the same
  # path from extracted_dir instead of relying on the global.
  local extraction_root
  extraction_root="$(dirname "$extracted_dir")"

  local sbin_bin="$TS_CLI"
  local bin_bin="$TS_DAEMON"
  local mode="$INSTALL_MODE" home_dir="$HOME_INSTALL_DIR" linked_dir
  if [[ "$mode" == "inplace" ]] && linked_dir="$(existingHomeInstallDir "$sbin_bin" "$bin_bin")"; then
    prettyBox CURRENT "Existing install is symlinked into ${linked_dir}; updating it there."
    mode="home"
    home_dir="$linked_dir"
  fi

  # All space checks happen here, before anything is touched.
  local preflight_ok=true
  if [[ "$mode" == "home" ]]; then
    preflightHome "$extracted_dir" "$sbin_bin" "$bin_bin" "$home_dir" || preflight_ok=false
  else
    preflightInPlace "$extracted_dir" "$sbin_bin" "$bin_bin" || preflight_ok=false
  fi
  if ! $preflight_ok; then
    rm -rf "$extraction_root"
    exit 1
  fi

  # Backups live next to (not inside) the extraction directory and are only
  # deleted after a successful install.
  local backup_dir
  backup_dir="$(dirname "$extraction_root")/tailscale_backup.$(date +%Y%m%d-%H%M%S)"

  if ! installBinaries "$extracted_dir" "$backup_dir" "$mode" "$home_dir"; then
    printRecoveryHelp "$backup_dir"
    echo "The downloaded and verified new binaries are kept in: ${extracted_dir}" >&2
    exit 1
  fi

  rm -rf "$extraction_root" "$backup_dir"

  configureService "$mode"
}

# --- amd64 / package-manager install path -------------------------------

# Extracts the <pre> install commands for a given distro id (e.g. "debian-bookworm")
# from the stable page, which lists each distro under <details id="ID">...<pre>...</pre>.
function findDistroInstallCommands () {
  local id="$1"
  fetchStablePage || return 1
  echo "$DATA" | awk -v id="$id" '
    $0 ~ ("<details id=\"" id "\"") { found=1 }
    found && /<pre>/ { inpre=1; next }
    found && /<\/pre>/ { exit }
    inpre { print }
  '
}

function Install_From_Tailscale_Script () {
  local search_key="${OS_ID}-${VERSION_ID}"
  local search_codename="${OS_ID}-${VERSION_CODENAME}"
  local section

  prettyBox CURRENT "Looking up install commands for ${search_key} / ${search_codename}"

  section="$(findDistroInstallCommands "$search_key")"
  if [[ -z "$section" ]]; then
    section="$(findDistroInstallCommands "$search_codename")"
  fi

  if [[ -z "$section" ]]; then
    prettyBox FAILED "No installation method found for ${search_key} or ${search_codename} on ${URL}"
    exit 1
  fi

  prettyBox CURRENT "Install commands:"
  echo "$section"
  echo
  read -p "Install Tailscale with the commands above? (y/N) " response
  if [[ "$response" =~ ^[Yy]$ ]]; then
    echo "Installing Tailscale for ${OS_ID} ${VERSION_ID:-$VERSION_CODENAME}..."
    echo "$section" | bash
  else
    echo "Install aborted."
    exit 1
  fi
}

# --- Main ----------------------------------------------------------------

function usage () {
  cat << __USAGE__
Usage: $0 [--install-to-home [DIR]] [--inplace] [--state-dir DIR]
          [--no-accept-dns] [--no-logs] [-h|--help]

  --install-to-home [DIR]  (arm/arm64/386) Install the binaries in DIR
                           (default ${HOME_INSTALL_DIR}) and symlink them from
                           /usr/sbin/tailscale and /usr/bin/tailscaled. State
                           and logs go to the state dir (default
                           ${HOME_STATE_DIR}). Default on WAGO controllers.
                           Later updates detect the symlinks and keep using DIR.
  --inplace                Install into /usr/sbin and /usr/bin even on WAGO.
                           Refused if it leaves less than ${ROOT_MIN_FREE_AFTER_MB}MB /
                           ${ROOT_MIN_FREE_AFTER_PCT}% free on the root filesystem.
  --state-dir DIR          State and log directory in home mode.
  --no-accept-dns          Do not let Tailscale manage /etc/resolv.conf
                           (MagicDNS); leave DNS to the system (WBM on WAGO).
  --no-logs                Pass --no-logs-no-support to tailscaled. Only if
                           the tailnet does not require logging - otherwise
                           the node is stopped right after connecting.
  -h, --help               Show this help.
__USAGE__
}

# With --no-accept-dns: turns off Tailscale DNS management on an already
# logged-in node. Always: warns if /etc/resolv.conf has gone missing (seen on
# a WAGO PFC when tailscaled could not rewrite it on a full root fs).
function enforceDnsPolicy () {
  if ! $ACCEPT_DNS && [[ -n "$(tailscaledPid)" ]] && command -v "$APP_MAIN_NAME" >/dev/null 2>&1; then
    if "$APP_MAIN_NAME" set --accept-dns=false >/dev/null 2>&1; then
      prettyBox COMPLETE "Tailscale DNS management disabled (--accept-dns=false)."
    else
      prettyBox CURRENT "Could not run 'tailscale set --accept-dns=false' (not logged in yet?). Use 'tailscale up --accept-dns=false'."
    fi
  fi
  if [[ ! -s /etc/resolv.conf ]]; then
    prettyBox FAILED "/etc/resolv.conf is missing or empty - DNS will not work."
    if $IS_WAGO; then
      echo "Fix: re-submit the DNS servers in WBM (Networking > TCP/IP > DNS Server)," >&2
      echo "or: printf 'nameserver <gateway>\\nnameserver 8.8.8.8\\n' > /etc/resolv.conf" >&2
    fi
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install-to-home)
      INSTALL_MODE="home"
      INSTALL_MODE_FORCED=true
      if [[ -n "${2:-}" && "${2:0:1}" == "/" ]]; then
        HOME_INSTALL_DIR="${2%/}"
        shift
      fi
      ;;
    --inplace)
      INSTALL_MODE="inplace"
      INSTALL_MODE_FORCED=true
      ;;
    --state-dir)
      if [[ -z "${2:-}" || "${2:0:1}" != "/" ]]; then
        prettyBox FAILED "--state-dir needs an absolute path"
        exit 2
      fi
      HOME_STATE_DIR="${2%/}"
      shift
      ;;
    --no-accept-dns)
      ACCEPT_DNS=false
      ;;
    --no-logs)
      NO_LOGS_NO_SUPPORT=true
      NO_LOGS_FORCED=true
      ;;
    --with-logs)
      # Kept for compatibility; logging is on by default now.
      NO_LOGS_NO_SUPPORT=false
      NO_LOGS_FORCED=true
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      prettyBox FAILED "Unknown option: $1"
      usage >&2
      exit 2
      ;;
  esac
  shift
done

requireRoot

detectWago
applyWagoDefaults 2>&1 | tee -a "$LOGFILE"
# applyWagoDefaults ran in a pipe subshell for logging; apply again here so
# the variable changes take effect in this shell (it only sets variables).
applyWagoDefaults 2>/dev/null

checkSystemClock 2>&1 | tee -a "$LOGFILE"
clock_status=${PIPESTATUS[0]}
if [[ "$clock_status" -ne 0 ]]; then
  exit "$clock_status"
fi

prettyBox CURRENT "Detecting platform..."
detectplatform

prettyBox CURRENT "Detecting architecture..."
detectarchitecture

prettyBox CURRENT "Reading /etc/os-release..."
loadOsRelease

showInstallSummary 2>&1 | tee -a "$LOGFILE"

case "$OS_type" in
  arm)
    installStaticBinaries "arm" 2>&1 | tee -a "$LOGFILE"
    install_status=${PIPESTATUS[0]}
    ;;
  arm64)
    installStaticBinaries "arm64" 2>&1 | tee -a "$LOGFILE"
    install_status=${PIPESTATUS[0]}
    ;;
  386)
    installStaticBinaries "386" 2>&1 | tee -a "$LOGFILE"
    install_status=${PIPESTATUS[0]}
    ;;
  amd64)
    Install_From_Tailscale_Script 2>&1 | tee -a "$LOGFILE"
    install_status=${PIPESTATUS[0]}
    ;;
  *)
    prettyBox FAILED "CPU architecture ${OS_type} not supported"
    exit 2
    ;;
esac

# installStaticBinaries / Install_From_Tailscale_Script run on the left side
# of a pipe above, so a plain "exit" inside them only ends that subshell -
# without this check the script would fall through to the prompts below
# even after a failed install.
if [[ "${install_status:-0}" -ne 0 ]]; then
  exit "$install_status"
fi

# Restart first so the new binary and init script are in use, then log in.
# (Asking for login first failed on a fresh install: tailscaled was not
# running yet - "failed to connect to local tailscaled".)
promptRestartTailscaled

# Prints the daemon's state: running, loggedout, stopped or noanswer.
# "tailscale status" exits non-zero when logged out or stopped, but the
# daemon still answers - only a connection error means it is not there.
function daemonState () {
  local out
  [[ -n "$(tailscaledPid)" ]] || { echo noanswer; return; }
  if out="$("$APP_MAIN_NAME" status 2>&1)"; then
    echo running
  elif grep -qi "logged out\|NeedsLogin" <<< "$out"; then
    echo loggedout
  elif grep -qi "stopped" <<< "$out"; then
    echo stopped
  else
    echo noanswer
  fi
}

# Waits up to 30 s for tailscaled to answer on its local socket.
function waitForDaemon () {
  local i
  for i in $(seq 1 30); do
    [[ "$(daemonState)" != "noanswer" ]] && return 0
    sleep 1
  done
  return 1
}

if command -v "${APP_MAIN_NAME}" >/dev/null; then
  if [[ -z "$(tailscaledPid)" ]] && [[ -x "$INIT_SCRIPT" ]] && ! uses_systemd; then
    prettyBox CURRENT "tailscaled is not running - starting it."
    "$INIT_SCRIPT" start | tee -a "$LOGFILE"
  fi
  if ! waitForDaemon; then
    prettyBox FAILED "tailscaled does not answer. Start it with: ${INIT_SCRIPT} start, then run: tailscale up"
  elif [[ "$(daemonState)" != "running" ]]; then
    prettyBox CURRENT "Tailscale is $(daemonState) (not connected). Run 'tailscale up' now? (y/N)"
    read -r response
    if [[ "$response" =~ ^[Yy]$ ]]; then
      if $ACCEPT_DNS; then
        tailscale up | tee -a "$LOGFILE"
      else
        tailscale up --accept-dns=false | tee -a "$LOGFILE"
      fi
    fi
  else
    prettyBox COMPLETE "Tailscale is logged in: $("$APP_MAIN_NAME" ip -4 2>/dev/null | head -n1)"
  fi
fi

enforceDnsPolicy 2>&1 | tee -a "$LOGFILE"
