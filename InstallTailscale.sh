#!/bin/sh
#
# InstallTailscale.sh - install or update Tailscale from pkgs.tailscale.com
#
# Supported paths:
#   amd64 Debian/Ubuntu (incl. WAGO Edge Computer) -> Tailscale's apt repository
#   other amd64 distros -> official per-distro commands, after confirmation
#   WAGO PLC and other supported CPUs -> static binaries + init.d or systemd
#
# Tailscale SSH is never used: it is switched off after every login.
#
# WAGO PLC - PFC/CC100/TP (detected automatically):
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
CLI_COMMAND=$APP_MAIN_NAME
APP_MAIN_NAME_DEMON=tailscaled
LOGFILE=""
OS1="platform"
OS_type="Arch"
OS_ID="__"
OS_NAME="__"
VERSION_ID="__"
VERSION_CODENAME="__"
# Needs room for: the downloaded tarball (~35MB) + the extracted binaries
# (~65MB) + a backup copy of each currently-installed binary (~65MB), all on
# the same extraction filesystem (backups live in a private subdirectory).
# 200MB gives comfortable headroom.
MIN_REQUIRED_SPACE_MB=200
EXTRACTION_DIR=""
DATA=""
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
IS_WAGO=false
ASSUME_YES=false
NON_INTERACTIVE=false
NO_RESTART=false
HOME_DIR_FORCED=false
SERVICE_CHANGED=false
STAGING=""
APT_KEYRING="/usr/share/keyrings/tailscale-archive-keyring.gpg"
APT_LIST="/etc/apt/sources.list.d/tailscale.list"
# Login options. The key is only ever passed on through a private file.
LOGIN_HOSTNAME=""
LOGIN_TAGS=""
AUTH_KEY_FILE=""
AUTH_KEY=""
AUTH_KEY_TMP=""
NTP_SERVERS="pool.ntp.org time.google.com time.cloudflare.com"

# Keep one run's status messages. Open a private file before publishing it
# so an old symlink is never followed. No log is created for --help.
openLog() {
  local dir tmp
  dir=$(CDPATH= cd -P "$(dirname "$0")" && pwd) || dir=""
  if [ -n "$dir" ] && [ ! -d "$dir/install-tailscale.log" ] &&
     tmp=$(mktemp "$dir/.install-tailscale.XXXXXX" 2>/dev/null); then
    LOGFILE="$dir/install-tailscale.log"
    exec 3>>"$tmp"
    if mv -f "$tmp" "$LOGFILE"; then return 0; fi
    rm -f "$tmp"
  fi
  LOGFILE=$(mktemp /tmp/install-tailscale.XXXXXX) || return 1
  exec 3>>"$LOGFILE"
}

prettyBox() {
  printf '[ %s ] %s\n' "$1" "$2" >&2
  if [ -n "$LOGFILE" ]; then
    printf '[ %s ] %s\n' "$1" "$2" >&3 || printf 'Could not write %s\n' "$LOGFILE" >&2
  fi
}

requireRoot() {
  if [ "$(id -u)" != 0 ]; then
    prettyBox FAILED "This script must be run as root."
    exit 1
  fi
}

uses_systemd() {
  [ "$(cat /proc/1/comm 2>/dev/null)" = systemd ]
}

isNumber() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

# Even a freshly copied file can have the same unset clock as the PLC.
# Keep a minimum epoch (2024-01-01 UTC) and allow one day of clock skew
# against a newer script. No date parsing or annual update is required.
clockLooksImplausible() {
  local now modified
  now=$(date +%s) || return 0
  isNumber "$now" || return 0
  [ "$now" -ge 1704067200 ] || return 0
  modified=$(date -r "$0" +%s 2>/dev/null) || return 1
  isNumber "$modified" && [ "$modified" -gt "$((now + 86400))" ]
}

# Tries each configured NTP server in turn until one succeeds in setting the
# clock. Each attempt is capped at 10s so an unreachable server (blocked UDP
# 123 on an industrial network, for example) doesn't hang the install.
trySyncClockViaNtp() {
  if ! command -v ntpclient >/dev/null 2>&1; then
    return 1
  fi

  command -v timeout >/dev/null 2>&1 || return 1
  local server
  for server in $NTP_SERVERS; do
    prettyBox CURRENT "Trying to sync clock via ntpclient against ${server}..."
    if timeout 10 ntpclient -s -c 1 -h "$server" >/dev/null 2>&1 && ! clockLooksImplausible; then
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
checkSystemClock() {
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
    prettyBox FAILED "ntpclient/timeout not available or all NTP servers unreachable."
  fi

  prettyBox FAILED "Cannot continue with an unreliable system clock (currently: $(date))."
  echo "Set it manually, e.g.: date -s \"YYYY-MM-DD HH:MM:SS\"" >&2
  echo "Then re-run this script." >&2
  return 1
}

# True on WAGO PLCs (PFC100/200/300, CC100, Touch Panel 600 ...), which are all
# ARM. A WAGO Edge Computer also says "wago" in /etc/os-release, but it is an
# ordinary amd64 Debian machine and must not get the PLC defaults.
# Requires detectarchitecture to have run.
detectWago() {
  case "$OS_type" in arm|arm64) ;; *) return 0 ;; esac
  if [ -d /etc/config-tools ] || [ -x /usr/bin/codesys3 ]; then
    IS_WAGO=true
  fi
}

# Only used to describe the machine in --check.
isWagoEdge() {
  [ "$OS_type" = amd64 ] &&
    grep -qi wago /etc/os-release /sys/class/dmi/id/sys_vendor 2>/dev/null
}

# Applies the WAGO defaults unless the user overrode them on the command line.
applyWagoDefaults() {
  $IS_WAGO || return 0
  $INSTALL_MODE_FORCED || INSTALL_MODE="home"
  prettyBox CURRENT "WAGO PLC detected. Installation mode: $INSTALL_MODE"
  # --no-logs-no-support is NOT a WAGO default: a tailnet that requires
  # logging stops the node right after it connects (Running -> Stopped,
  # "tailnet requires logging to be enabled"). Local logs live in /home.
}

# State directory for the selected mode.
stateDirForMode() {
  if [ "$1" = "home" ]; then
    echo "$HOME_STATE_DIR"
  else
    echo "$OLD_STATE_DIR"
  fi
}

# True if $1 is on a RAM-backed filesystem (tmpfs/ramfs/devtmpfs).
isRamFs() {
  local mnt type
  mnt="$(df -kP "$1" 2>/dev/null | awk 'NR==2{print $NF}')"
  type="$(awk -v m="$mnt" '$2==m{t=$3} END{print t}' /proc/mounts 2>/dev/null)"
  case "$type" in tmpfs|ramfs|devtmpfs|rootfs) return 0 ;; esac
  return 1
}

getInstalledVersion() {
  if [ -x "$TS_CLI" ]; then
    "$TS_CLI" version 2>/dev/null | head -n1
  elif command -v "$APP_MAIN_NAME" >/dev/null 2>&1; then
    "$APP_MAIN_NAME" version 2>/dev/null | head -n1
  fi
}

detectplatform() {
  OS1="$(uname | tr '[:upper:]' '[:lower:]')"
  if [ "$OS1" != linux ] && [ "$OS1" != darwin ]; then
    prettyBox FAILED "OS not supported"
    exit 2
  fi
}

detectarchitecture() {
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

# Prints the value of $1 in /etc/os-release.
osReleaseValue() {
  awk -F= -v key="$1" '$1==key {print $2; exit}' /etc/os-release 2>/dev/null | tr -d "\"'"
}

loadOsRelease() {
  if [ -r /etc/os-release ]; then
    OS_ID=$(osReleaseValue ID)
    OS_NAME=$(osReleaseValue PRETTY_NAME)
    VERSION_ID=$(osReleaseValue VERSION_ID)
    VERSION_CODENAME=$(osReleaseValue VERSION_CODENAME)
  fi
  [ -n "$VERSION_CODENAME" ] || VERSION_CODENAME="N/A"
}

showInstallSummary() {
  local installed_version
  installed_version="$(getInstalledVersion)"
  prettyBox CURRENT "Platform: $OS1 $OS_type, $OS_NAME ($OS_ID $VERSION_ID $VERSION_CODENAME)"
  prettyBox CURRENT "Installed version: ${installed_version:-not installed}. Source: $URL"
}

# Both files must come over verified HTTPS, including redirects.
fetch() {
  local rc
  curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 600 "$@" && return 0
  rc=$?
  case "$rc" in
    51|60) prettyBox FAILED "TLS certificate verification failed. Check the system clock and CA certificates." ;;
  esac
  return "$rc"
}

# --- Static-binary download helpers -----------------------------------

# Fetches the stable package index once and caches it in $DATA.
fetchStablePage() {
  if [ -n "$DATA" ]; then
    return 0
  fi
  DATA=$(fetch "$URL") || {
    prettyBox FAILED "Could not fetch ${URL}"
    return 1
  }
}

# Looks up the static tarball filename for a given arch label (386/amd64/arm/arm64/...)
# by matching the "<li>arch: <a href="...">" line on the stable static-binaries page.
findStaticBinaryFilename() {
  local arch_label="$1"
  fetchStablePage || return 1
  printf '%s\n' "$DATA" | sed -n "s#.*<li>${arch_label}: <a href=\"\([^\"]*\)\">.*#\1#p" | head -n1
}

# Extracts the version embedded in a tailscale_<version>_<arch>.tgz filename.
versionFromFilename() {
  local filename="$1"
  local arch_label="$2"
  printf '%s\n' "$filename" | sed -n "s/^tailscale_\([0-9][0-9.]*\)_${arch_label}\.tgz\$/\1/p"
}

# Sort the eligible filesystems, then use the first persistent, writable one.
# A private directory keeps the download, checksum and backups together.
prepare_extraction_target() {
  local mountpoint candidates
  candidates=$(df -kP | awk -v min="$((MIN_REQUIRED_SPACE_MB * 1024))" '
    NR>1 && $4 ~ /^[0-9]+$/ && $4+0 >= min && NF==6 && $6 ~ /^\// {print $4, $6}
  ' | sort -rn | cut -d ' ' -f 2)
  while IFS= read -r mountpoint; do
    [ -n "$mountpoint" ] || continue
    if $IS_WAGO && [ "$mountpoint" = / ] && [ "$INSTALL_MODE" = home ]; then
      continue
    fi
    isRamFs "$mountpoint" && continue
    EXTRACTION_DIR=$(mktemp -d "${mountpoint%/}/tailscale_extract.XXXXXX" 2>/dev/null) && return 0
  done <<EOF
$candidates
EOF
  prettyBox FAILED "No writable, persistent filesystem with ${MIN_REQUIRED_SPACE_MB}MB available"
  return 1
}

verifyDownloadChecksum() {
  local sumfile expected actual
  sumfile="$EXTRACTION_DIR/checksum"
  fetch -o "$sumfile" "$1.sha256" || return 1
  expected=$(awk 'NR==1 {print tolower($1)} NR>1 && NF {exit 1}' "$sumfile") || return 1
  [ "${#expected}" -eq 64 ] || return 1
  case "$expected" in *[!0-9a-f]*) return 1 ;; esac
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum < "$2") || return 1
    actual=${actual%% *}
  elif command -v openssl >/dev/null 2>&1; then
    actual=$(openssl dgst -sha256 < "$2") || return 1
    actual=${actual##* }
  else
    prettyBox FAILED "Install sha256sum or openssl to verify the archive."
    return 1
  fi
  [ "$actual" = "$expected" ] || return 1
  prettyBox COMPLETE "Verified SHA256 $actual"
}

# Downloads and extracts the static tarball, validates that both binaries
# execute, and echoes the path to the extracted directory on success.
# Existing installed binaries are left untouched until installBinaries
# is called - a failure here never affects a running installation.
downloadAndStageBinaries() {
  local full_url="$1"
  local archive_name extracted_dir archive_path

  archive_name="$(basename "$full_url")"

  if ! prepare_extraction_target; then
    prettyBox FAILED "Could not prepare a download/extraction directory"
    return 1
  fi

  archive_path="${EXTRACTION_DIR}/${archive_name}"
  prettyBox CURRENT "Downloading ${full_url}"
  if ! fetch -o "$archive_path" "$full_url"; then
    prettyBox FAILED "Download failed: ${full_url}"
    rm -rf "$EXTRACTION_DIR"
    return 1
  fi

  if ! verifyDownloadChecksum "$full_url" "$archive_path"; then
    prettyBox FAILED "SHA256 verification failed for $archive_name. Discarding download."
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
  if [ ! -x "${extracted_dir}/tailscale" ] || [ ! -x "${extracted_dir}/tailscaled" ]; then
    prettyBox FAILED "Downloaded archive did not contain both binaries"
    rm -rf "$EXTRACTION_DIR"
    return 1
  fi

  local downloaded_version
  if ! downloaded_version=$("${extracted_dir}/tailscale" version 2>/dev/null) ||
     [ "$(printf '%s\n' "$downloaded_version" | head -n 1)" != "$2" ] ||
     ! "${extracted_dir}/tailscaled" --version >/dev/null 2>&1; then
    prettyBox FAILED "Downloaded binaries failed validation for version $2"
    rm -rf "$EXTRACTION_DIR"
    return 1
  fi
  prettyBox COMPLETE "Downloaded and validated Tailscale $2"

  printf "%s\n" "$extracted_dir"
}

# Prints a file's size in bytes. Uses "wc -c" rather than "stat -c%s": several
# embedded BusyBox builds (confirmed on at least one WAGO PFC target) ship
# stat without format-string support, while wc -c is essentially universal.
fileSizeBytes() {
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
mountPointOf() {
  df -kP "$1" 2>/dev/null | awk 'NR==2{print $NF}'
}

# Prints free space in KB on the filesystem holding path $1 (0 if unknown).
freeKbOf() {
  local kb
  kb=$(df -kP "$1" 2>/dev/null | awk 'NR==2{print $4}')
  isNumber "$kb" || kb=0
  echo "$kb"
}

# Bytes -> KB with a 10% margin for filesystem block overhead, rounded up.
withMarginKb() {
  echo $(( ($1 * 11 / 10 / 1024) + 1 ))
}

# Size in bytes of an existing binary (following symlinks), or 0.
existingSizeBytes() {
  local size=0
  [ -f "$1" ] && size=$(fileSizeBytes "$1")
  isNumber "$size" || size=0
  echo "$size"
}

# Prints the PID of a running tailscaled, if any.
tailscaledPid() {
  pidof tailscaled 2>/dev/null | awk '{print $1}'
}

# If both installed binaries are already symlinks into the same directory
# (a previous --install-to-home install), prints that directory so updates
# keep using it without the flag having to be repeated.
existingHomeInstallDir() {
  local sbin_bin="$1" bin_bin="$2" d1 d2
  [ -L "$sbin_bin" ] && [ -L "$bin_bin" ] || return 1
  d1="$(dirname "$(readlink "$sbin_bin")")"
  d2="$(dirname "$(readlink "$bin_bin")")"
  [ "$d1" = "$d2" ] && validDirectory "$d1" || return 1
  printf "%s\n" "$d1"
}

# Checks that the filesystem(s) holding /usr/sbin and /usr/bin can each take
# a complete new copy of the binary next to the old one (summed when they
# share a filesystem). Nothing is changed by this function.
preflightInPlace() {
  local extracted_dir="$1" sbin_bin="$2" bin_bin="$3"
  local s1 s2 n1 n2 m1 m2 free need

  s1=$(existingSizeBytes "${extracted_dir}/tailscale")
  s2=$(existingSizeBytes "${extracted_dir}/tailscaled")
  n1=$(withMarginKb "$s1")
  n2=$(withMarginKb "$s2")
  m1=$(mountPointOf "$(dirname "$sbin_bin")")
  m2=$(mountPointOf "$(dirname "$bin_bin")")

  if [ "$m1" = "$m2" ]; then
    set -- "$(dirname "$sbin_bin")" "$((n1 + n2))"
  else
    set -- "$(dirname "$sbin_bin")" "$n1" "$(dirname "$bin_bin")" "$n2"
  fi

  local dir mnt ok=true total left min_left
  while [ "$#" -gt 0 ]; do
    dir=$1
    need=$2
    shift 2
    mnt=$(mountPointOf "$dir")
    free=$(freeKbOf "$dir")
    if [ "$free" -lt "$need" ]; then
      prettyBox FAILED "Not enough free space on ${mnt} for a safe install (have ${free}KB, need ~${need}KB)."
      ok=false
      continue
    fi
    # Also require headroom AFTER the install. The old binaries are replaced,
    # but tailscaled keeps a deleted binary allocated until it restarts, so
    # their space is not counted as freed. A root fs left nearly full is what
    # took a WAGO PFC down (logs, resolv.conf and the runtime all need room).
    total=$(df -kP "$dir" 2>/dev/null | awk 'NR==2{print $2}')
    isNumber "$total" && [ "$total" -gt 0 ] || return 1
    left=$(( free - need ))
    min_left=$(( ROOT_MIN_FREE_AFTER_MB * 1024 ))
    if [ "$((total * ROOT_MIN_FREE_AFTER_PCT / 100))" -gt "$min_left" ]; then
      min_left=$(( total * ROOT_MIN_FREE_AFTER_PCT / 100 ))
    fi
    if [ "$left" -lt "$min_left" ]; then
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

# Check both destinations even when no download is needed. If /home is
# missing on a WAGO, creating its subdirectories would fill the root fs.
checkHomeLayout() {
  local dir parent mount
  for dir in "$HOME_INSTALL_DIR" "$HOME_STATE_DIR"; do
    parent=$dir
    while [ ! -d "$parent" ]; do parent=$(dirname "$parent") || return 1; done
    mount=$(mountPointOf "$parent")
    if [ -z "$mount" ] || isRamFs "$parent" ||
       { $IS_WAGO && [ "$mount" = / ]; }; then
      prettyBox FAILED "Check the persistent mount for $dir before installing."
      return 1
    fi
  done
}

# Checks that $home_dir can hold the new binaries plus a backup of the old
# ones, and that symlinks can be created next to the installed binaries even
# on a full root fs. Nothing is changed except a test symlink that is
# removed again.
preflightHome() {
  local extracted_dir="$1" sbin_bin="$2" bin_bin="$3" home_dir="$4"
  local parent need free bytes probe d

  parent="$home_dir"
  while [ ! -d "$parent" ]; do parent="$(dirname "$parent")"; done

  bytes=$(( $(existingSizeBytes "${extracted_dir}/tailscale") + $(existingSizeBytes "${extracted_dir}/tailscaled") ))
  bytes=$(( bytes + $(existingSizeBytes "$sbin_bin") + $(existingSizeBytes "$bin_bin") ))
  need=$(withMarginKb "$bytes")
  free=$(freeKbOf "$parent")
  if [ "$free" -lt "$need" ]; then
    prettyBox FAILED "Not enough free space on $(mountPointOf "$parent") for ${home_dir} (have ${free}KB, need ~${need}KB). Nothing has been changed."
    return 1
  fi

  for d in "$(dirname "$sbin_bin")" "$(dirname "$bin_bin")"; do
    probe="${d}/.tailscale-link-test.$$"
    if ! ln -s "$home_dir/probe" "$probe" 2>/dev/null; then
      prettyBox FAILED "Cannot create a symlink in ${d} (filesystem full of inodes, or read-only). Nothing has been changed."
      return 1
    fi
    rm -f "$probe"
  done
  return 0
}

# --- Installation ---------------------------------------------------------

# Atomically replaces $2 with a copy of $1: stage as $2.new on the same
# filesystem, then rename. $2 stays intact until the rename succeeds.
atomicReplace() {
  local src="$1" dest="$2"
  if ! rm -f "${dest}.new" || ! cp "$src" "${dest}.new"; then
    rm -f "${dest}.new"
    return 1
  fi
  chmod 755 "${dest}.new" || return 1
  if ! mv -f "${dest}.new" "$dest"; then
    rm -f "${dest}.new"
    return 1
  fi
  return 0
}

# Atomically points symlink $2 at $1 (replacing a file or an older link).
atomicSymlink() {
  local target="$1" link="$2" tmp
  [ -L "$link" ] && [ "$(readlink "$link")" = "$target" ] && return 0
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
backupBinary() {
  local src="$1" bak="$2" pid
  if [ -x "$src" ] && [ -s "$src" ] && { "$src" --version >/dev/null 2>&1 || "$src" version >/dev/null 2>&1; }; then
    cp -pL "$src" "$bak" && return 0
    rm -f "$bak"
    return 1
  fi
  if [ "$(basename "$src")" = "tailscaled" ]; then
    pid="$(tailscaledPid)"
    if [ -n "$pid" ] && [ -r "/proc/${pid}/exe" ]; then
      prettyBox CURRENT "${src} is missing or broken on disk; backing up the running tailscaled from /proc/${pid}/exe"
      cp "/proc/${pid}/exe" "$bak" && chmod 755 "$bak" && return 0
      rm -f "$bak"
      return 1
    fi
  fi
  [ -e "$src" ] && prettyBox CURRENT "${src} exists but does not run; not backing it up"
  return 0
}

# Prints manual recovery instructions after a failed install.
printRecoveryHelp() {
  local backup_dir="$1" pid
  pid="$(tailscaledPid)"
  echo "" >&2
  prettyBox FAILED "Install failed. Backups of the previous binaries are kept in: ${backup_dir}"
  if [ -n "$pid" ]; then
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
installBinaries() {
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

  if [ "$mode" = "home" ]; then
    mkdir -p "$home_dir" || { prettyBox FAILED "Could not create ${home_dir}. Nothing has been changed."; return 1; }

    # Stage both, and prove they can execute from there (catches a noexec
    # mount), before anything visible changes.
    local f
    for f in "$APP_MAIN_NAME" "$APP_MAIN_NAME_DEMON"; do
      if ! rm -f "${home_dir}/${f}.new" || ! cp "${extracted_dir}/${f}" "${home_dir}/${f}.new"; then
        prettyBox FAILED "Could not copy ${f} to ${home_dir}. Nothing has been changed."
        rm -f "${home_dir}/${APP_MAIN_NAME}.new" "${home_dir}/${APP_MAIN_NAME_DEMON}.new"
        return 1
      fi
      chmod 755 "${home_dir}/${f}.new" || return 1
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
    if [ -f "$sbin_bak" ] && atomicReplace "$sbin_bak" "$sbin_bin"; then
      prettyBox COMPLETE "Restored previous ${sbin_bin}"
    else
      prettyBox FAILED "Could not restore ${sbin_bin}; the new CLI is left in place (it still works with the old daemon)."
    fi
    return 1
  fi

  prettyBox COMPLETE "Installed ${sbin_bin} and ${bin_bin}"
  return 0
}

askYes() {
  local answer
  $ASSUME_YES && return 0
  $NON_INTERACTIVE && return 1
  prettyBox CURRENT "$1 (y/N)"
  read -r answer || return 1
  case "$answer" in y|Y|yes|YES) return 0 ;; esac
  return 1
}

restartService() {
  if uses_systemd; then
    systemctl restart tailscaled
  else
    "$INIT_SCRIPT" stop && sleep 2 && "$INIT_SCRIPT" start
  fi
}

promptRestartTailscaled() {
  local pid log
  if ! askYes "Restart tailscaled now? This can interrupt the current SSH session."; then
    prettyBox CURRENT "Restart deferred. Restart tailscaled manually to load changes."
    return 0
  fi

  if askYes "Run the restart detached so it survives an SSH disconnect?"; then
    log=$(mktemp /tmp/tailscale-restart.XXXXXX) || return 1
    prettyBox CURRENT "Restarting in background. Output: $log"
    # BusyBox builds may lack nohup. Ignore SIGHUP and retain the child's
    # return code with wait, even if it exits before the parent calls wait.
    ( trap '' HUP; restartService ) >"$log" 2>&1 </dev/null &
    pid=$!
    if ! wait "$pid"; then
      prettyBox FAILED "Restart failed. See $log"
      return 1
    fi
    rm -f "$log"
  elif ! restartService; then
    prettyBox FAILED "Restart failed"
    return 1
  fi
  RESTARTED=true
  prettyBox COMPLETE "Restart command succeeded"
}

# Writes the init script for state directory $1. An existing script that
# differs is backed up and replaced: an old script would keep state and logs
# on the root filesystem, which is exactly the failure this guards against.
writeInitdScript() {
  local state_dir="$1"
  local extra_args=""
  local had_existing=false
  $NO_LOGS_NO_SUPPORT && extra_args="--no-logs-no-support"

  prettyBox CURRENT "Creating ${INIT_SCRIPT} init script (state and logs in ${state_dir})."

  local new_script
  new_script=$(mktemp "${INIT_SCRIPT}.XXXXXX") || return 1
  if ! cat > "$new_script" << '__INIT__'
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
    mkdir -p "$STATE_DIR" /var/run || return 1
    chmod 700 "$STATE_DIR" || return 1
    cap_logs

    # Run in its own session, detached from any SSH terminal it was started
    # from (BusyBox setsid execs in place here, so $! stays the daemon's PID).
    SETSID=""
    command -v setsid >/dev/null 2>&1 && SETSID="setsid"
    echo "=== $(date) start: $DAEMON --statedir=$STATE_DIR $EXTRA_ARGS" >> "$OUTLOG"

    # Some BusyBox builds ship without the nice applet.
    NICE=""
    if command -v nice >/dev/null 2>&1; then
        NICE="nice -n 10"
    else
        echo "Warning: nice unavailable, starting at normal priority" >> "$OUTLOG"
    fi
    # shellcheck disable=SC2086
    $SETSID $NICE "$DAEMON" --state="$STATE" --statedir="$STATE_DIR" $EXTRA_ARGS \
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
  then
    rm -f "$new_script"
    return 1
  fi

  # Fill in the placeholders (paths contain only / - _ . and letters).
  if ! sed -i -e "s#@STATE_DIR@#${state_dir}#" -e "s#@EXTRA_ARGS@#${extra_args}#" \
         -e "s#@MAX_LOGFILE_KB@#${MAX_LOGFILE_KB}#" "$new_script"; then
    rm -f "$new_script"
    return 1
  fi

  if [ -f "$INIT_SCRIPT" ]; then
    if cmp -s "$new_script" "$INIT_SCRIPT"; then
      prettyBox COMPLETE "${INIT_SCRIPT} is already up to date."
      rm -f "$new_script"
      ensureAutostart
      return $?
    fi
    prettyBox CURRENT "${INIT_SCRIPT} differs from the current version; backing it up to ${INIT_SCRIPT}.bak and replacing it."
    had_existing=true
  fi

  if ! sh -n "$new_script" 2>/dev/null; then
    prettyBox FAILED "Generated init script failed syntax check, nothing changed"
    rm -f "$new_script"
    return 1
  fi

  chmod 755 "$new_script" || return 1

  if $had_existing; then
    if ! cp -p "$INIT_SCRIPT" "${INIT_SCRIPT}.bak"; then
      prettyBox FAILED "Could not back up ${INIT_SCRIPT}, nothing changed"
      rm -f "$new_script"
      return 1
    fi
  fi

  if ! mv "$new_script" "$INIT_SCRIPT"; then
    prettyBox FAILED "Failed to install ${INIT_SCRIPT}, restoring previous version"
    if $had_existing && [ -f "${INIT_SCRIPT}.bak" ]; then
      mv "${INIT_SCRIPT}.bak" "$INIT_SCRIPT"
    fi
    rm -f "$new_script"
    return 1
  fi

  SERVICE_CHANGED=true
  prettyBox COMPLETE "Installed ${INIT_SCRIPT}"
  ensureAutostart
}

ensureAutostart() {
  if [ -d /etc/rc.d ] && [ ! -e /etc/rc.d/S99_tailscale ]; then
    ln -s "$INIT_SCRIPT" /etc/rc.d/S99_tailscale || return 1
  fi

  if [ -L /etc/rc.d/S99_tailscale ]; then
    prettyBox COMPLETE "Autostart enabled (/etc/rc.d/S99_tailscale)."
  elif command -v update-rc.d >/dev/null; then
    update-rc.d tailscale defaults || return 1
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
migrateStateDir() {
  local new_dir="$1"
  [ "$new_dir" = "$OLD_STATE_DIR" ] && return 0

  mkdir -p "$new_dir" || { prettyBox FAILED "Could not create ${new_dir}"; return 1; }
  chmod 700 "$new_dir" || return 1

  if [ -f "${OLD_STATE_DIR}/tailscaled.state" ] && [ ! -f "${new_dir}/tailscaled.state" ]; then
    prettyBox CURRENT "Moving Tailscale state from ${OLD_STATE_DIR} to ${new_dir}"
    local item
    for item in "${OLD_STATE_DIR}"/* ; do
      [ -e "$item" ] || continue
      case "$(basename "$item")" in
        tailscaled.log*.txt) continue ;;
      esac
      cp -a "$item" "${new_dir}/" || { prettyBox FAILED "Could not copy ${item} to ${new_dir}"; return 1; }
    done
    SERVICE_CHANGED=true
    prettyBox COMPLETE "State copied to ${new_dir} (old ${OLD_STATE_DIR}/tailscaled.state kept as backup)."
  fi

  if ls "${OLD_STATE_DIR}"/tailscaled.log*.txt >/dev/null 2>&1; then
    rm -f "${OLD_STATE_DIR}"/tailscaled.log*.txt || return 1
    prettyBox COMPLETE "Removed old log files from ${OLD_STATE_DIR}"
  fi
  return 0
}

# Create a base unit for fresh static installs. Keep vendor files intact.
# The override follows Tailscale's socket, PORT and FLAGS conventions.
writeSystemdDropIn() {
  local state_dir="$1" unit dir dropin temp extra="" load
  unit=/etc/systemd/system/tailscaled.service
  dir="$unit.d"
  dropin="$dir/10-install-tailscale.conf"
  mkdir -p "$dir" || return 1
  load=$(systemctl show -p LoadState tailscaled.service) || [ "$load" = LoadState=not-found ] || return 1
  case "$load" in
    LoadState=loaded) ;;
    LoadState=not-found)
      [ ! -e "$unit" ] && [ ! -L "$unit" ] || return 1
      temp=$(mktemp "$unit.XXXXXX") || return 1
      cat > "$temp" <<'UNIT' || return 1
[Unit]
Description=Tailscale node agent
After=network-pre.target

[Service]
Type=notify
Restart=on-failure
RuntimeDirectory=tailscale
ExecStart=/usr/bin/tailscaled

[Install]
WantedBy=multi-user.target
UNIT
      chmod 644 "$temp" && mv "$temp" "$unit" || return 1
      SERVICE_CHANGED=true
      ;;
    *) prettyBox FAILED "Unexpected tailscaled.service $load"; return 1 ;;
  esac

  $NO_LOGS_NO_SUPPORT && extra="--no-logs-no-support"
  temp=$(mktemp "$dir/.override.XXXXXX") || return 1
  cat > "$temp" <<UNIT || return 1
# Managed by InstallTailscale.sh
[Unit]
RequiresMountsFor=$state_dir $2

[Service]
Environment=TS_LOGS_DIR=$state_dir
Environment=PORT=41641
EnvironmentFile=-/etc/default/tailscaled
ExecStart=
ExecStart=$TS_DAEMON --state=$state_dir/tailscaled.state --statedir=$state_dir --socket=/run/tailscale/tailscaled.sock --port=\${PORT} $extra \$FLAGS
ExecStopPost=
ExecStopPost=$TS_DAEMON --cleanup
Nice=10
UNIT
  if cmp -s "$temp" "$dropin"; then
    rm -f "$temp"
  else
    if [ -f "$dropin" ]; then cp -p "$dropin" "$dropin.bak" || return 1; fi
    chmod 644 "$temp" && mv -f "$temp" "$dropin" || return 1
    SERVICE_CHANGED=true
  fi
  systemctl daemon-reload && systemctl enable tailscaled.service || return 1
  prettyBox COMPLETE "Configured tailscaled.service with state in $state_dir"
}

configureService() {
  local state_dir bin_dir
  state_dir=$(stateDirForMode "$INSTALL_MODE")
  bin_dir=$(dirname "$TS_DAEMON")
  [ "$INSTALL_MODE" = home ] && bin_dir=$HOME_INSTALL_DIR
  migrateStateDir "$state_dir" || return 1
  if uses_systemd; then
    writeSystemdDropIn "$state_dir" "$bin_dir" || return 1
  else
    writeInitdScript "$state_dir" || return 1
  fi
  prettyBox COMPLETE "Root filesystem now: $(df -kP / | awk 'NR==2{print $4" KB free ("$5" used)"}')"
}

# Resolve the layout before deciding whether an update is needed.
installStaticBinaries() {
  local arch_label="$1" filename target_version current_version linked_dir=""
  local extracted_dir preflight_ok=true
  filename=$(findStaticBinaryFilename "$arch_label") || return 1
  target_version=$(versionFromFilename "$filename" "$arch_label")
  if [ -z "$target_version" ]; then
    prettyBox FAILED "Invalid or missing static archive for $arch_label"
    return 1
  fi
  current_version=$(getInstalledVersion)
  prettyBox CURRENT "Available version: $target_version ($filename)"
  if linked_dir=$(existingHomeInstallDir "$TS_CLI" "$TS_DAEMON"); then
    if ! $HOME_DIR_FORCED && { ! $INSTALL_MODE_FORCED || [ "$INSTALL_MODE" = home ]; }; then
      INSTALL_MODE=home
      HOME_INSTALL_DIR="$linked_dir"
    fi
  fi
  if [ "$INSTALL_MODE" = home ]; then
    if [ "$HOME_INSTALL_DIR" = "$(dirname "$TS_CLI")" ] ||
       [ "$HOME_INSTALL_DIR" = "$(dirname "$TS_DAEMON")" ]; then
      prettyBox FAILED "Home install directory would create self-referencing links."
      return 1
    fi
    checkHomeLayout || return 1
  fi
  if [ "$current_version" = "$target_version" ] && [ -x "$TS_CLI" ] && [ -x "$TS_DAEMON" ] &&
     { { [ "$INSTALL_MODE" = home ] && [ "$linked_dir" = "$HOME_INSTALL_DIR" ]; } ||
       { [ "$INSTALL_MODE" = inplace ] && [ -z "$linked_dir" ]; }; }; then
    prettyBox COMPLETE "Tailscale is current. Checking service configuration."
    configureService
    return $?
  fi
  if [ -n "$current_version" ] && [ "$current_version" != "$target_version" ] &&
     ! askYes "Update Tailscale $current_version to $target_version?"; then
    prettyBox CURRENT "Update declined. Use --yes to approve an unattended update."
    return 1
  fi
  extracted_dir=$(downloadAndStageBinaries "$URL$filename" "$target_version") || return 1
  # The download runs in a subshell. Its global EXTRACTION_DIR is local to
  # that shell. Derive the parent from the path it actually returned.
  STAGING=$(dirname "$extracted_dir") || return 1
  case "$STAGING" in /*/tailscale_extract.??????|/tailscale_extract.??????) ;; *) return 1 ;; esac
  if [ "$INSTALL_MODE" = home ]; then
    preflightHome "$extracted_dir" "$TS_CLI" "$TS_DAEMON" "$HOME_INSTALL_DIR" || preflight_ok=false
  else
    preflightInPlace "$extracted_dir" "$TS_CLI" "$TS_DAEMON" || preflight_ok=false
  fi
  if ! $preflight_ok; then
    rm -rf "$STAGING"
    STAGING=""
    return 1
  fi
  installBinaries "$extracted_dir" "$STAGING/backup" "$INSTALL_MODE" "$HOME_INSTALL_DIR" || return 1
  "$TS_CLI" version >/dev/null 2>&1 && "$TS_DAEMON" --version >/dev/null 2>&1 || return 1
  SERVICE_CHANGED=true
  configureService
}

# --- Debian/Ubuntu: Tailscale's apt repository ---------------------------

# Prints "<id>/<codename>" as used on pkgs.tailscale.com. Fails if this is not
# Debian, Ubuntu or a derivative that declares one of them in ID_LIKE.
aptRepoPath() {
  local id="$OS_ID" codename="$VERSION_CODENAME"
  case "$id" in
    debian|ubuntu) ;;
    *)
      case " $(osReleaseValue ID_LIKE) " in
        *' ubuntu '*) id=ubuntu; codename=$(osReleaseValue UBUNTU_CODENAME) ;;
        *' debian '*) id=debian ;;
        *) return 1 ;;
      esac ;;
  esac
  printf '%s/%s\n' "$id" "$codename"
}

debPackageInstalled() {
  dpkg-query -W -f='${Status}' tailscale 2>/dev/null | grep -q 'ok installed'
}

# Prints how this machine is installed or updated: static, apt or distro.
# An existing static install keeps its method: the package puts tailscaled in
# /usr/sbin, and mixing the two leaves the service on the old binary.
installMethod() {
  if [ "$OS_type" != amd64 ] || $IS_WAGO || $INSTALL_MODE_FORCED ||
     existingHomeInstallDir "$TS_CLI" "$TS_DAEMON" >/dev/null; then
    echo static
  elif aptRepoPath >/dev/null; then
    if [ -x "$TS_DAEMON" ] && ! debPackageInstalled; then echo static; else echo apt; fi
  else
    echo distro
  fi
}

# Moves $1 to $2 unless $2 already has the same content. apt reads both files
# as the unprivileged _apt user, so they must be world-readable.
publishAptFile() {
  if cmp -s "$1" "$2"; then
    rm -f "$1"
    chmod 644 "$2"
  else
    chmod 644 "$1" && mv -f "$1" "$2"
  fi
}

# Downloads and checks both files before either is put in place.
setupAptRepo() {
  local repo="$1" key list entry
  mkdir -p "$(dirname "$APT_KEYRING")" "$(dirname "$APT_LIST")" || return 1
  key=$(mktemp "$(dirname "$APT_KEYRING")/.tailscale.XXXXXX") || return 1
  list=$(mktemp "$(dirname "$APT_LIST")/.tailscale.XXXXXX") || { rm -f "$key"; return 1; }
  entry="deb [signed-by=$APT_KEYRING] ${URL}${repo%/*} ${repo#*/} main"
  if ! fetch -o "$key" "${URL}${repo}.noarmor.gpg" ||
     ! fetch -o "$list" "${URL}${repo}.tailscale-keyring.list"; then
    prettyBox FAILED "Could not fetch the Tailscale apt repository for $repo. Nothing has been changed."
  elif [ ! -s "$key" ] || [ "$(grep -Ev '^[[:space:]]*(#|$)' "$list")" != "$entry" ]; then
    prettyBox FAILED "Unexpected content in the Tailscale apt repository files for $repo. Nothing has been changed."
  elif publishAptFile "$key" "$APT_KEYRING" && publishAptFile "$list" "$APT_LIST"; then
    prettyBox COMPLETE "Tailscale apt repository configured: $APT_LIST ($repo)"
    return 0
  fi
  rm -f "$key" "$list"
  return 1
}

aptGet() {
  # Keep local configuration files, and never let needrestart restart other
  # services (Ignition, for example) as a side effect.
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -y \
    -o DPkg::Lock::Timeout=120 \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@" </dev/null
}

installFromAptRepo() {
  local repo current="" candidate
  repo=$(aptRepoPath) || return 1
  case "${repo#*/}" in
    ''|*[!a-z]*)
      prettyBox FAILED "No usable codename in /etc/os-release. Use --inplace or --install-to-home for static binaries."
      return 1 ;;
  esac
  $NO_LOGS_NO_SUPPORT && prettyBox WARNING "--no-logs has no effect on the apt package. Set FLAGS in /etc/default/tailscaled instead."
  setupAptRepo "$repo" || return 1
  aptGet update || { prettyBox FAILED "apt-get update failed."; return 1; }
  candidate=$(LC_ALL=C apt-cache policy tailscale | awk '$1=="Candidate:" {print $2}')
  case "$candidate" in
    ''|'(none)') prettyBox FAILED "apt found no tailscale package for $repo."; return 1 ;;
  esac
  debPackageInstalled && current=$(dpkg-query -W -f='${Version}' tailscale)
  if [ "$current" = "$candidate" ]; then
    prettyBox COMPLETE "Tailscale is current ($current)."
    return 0
  fi
  if [ -n "$current" ] && ! askYes "Update Tailscale $current to $candidate? The package restarts tailscaled."; then
    prettyBox CURRENT "Update declined. Use --yes to approve an unattended update."
    return 1
  fi
  aptGet install tailscale || { prettyBox FAILED "apt-get install tailscale failed."; return 1; }
  "$CLI_COMMAND" version >/dev/null 2>&1 || return 1
  prettyBox COMPLETE "Installed the tailscale package $candidate"
}

# --- Other amd64 distros -------------------------------------------------

# Extracts the <pre> install commands for a given distro id (e.g. "debian-bookworm")
# from the stable page, which lists each distro under <details id="ID">...<pre>...</pre>.
findDistroInstallCommands() {
  local id="$1"
  fetchStablePage || return 1
  printf '%s\n' "$DATA" | awk -v id="$id" '
    $0 ~ ("<details id=\"" id "\"") { found=1 }
    found && /<pre>/ { inpre=1; next }
    found && /<\/pre>/ { exit }
    inpre { print }
  '
}

Install_From_Tailscale_Script() {
  local search_key="${OS_ID}-${VERSION_ID}"
  local search_codename="${OS_ID}-${VERSION_CODENAME}"
  local section

  prettyBox CURRENT "Looking up install commands for ${search_key} / ${search_codename}"

  section="$(findDistroInstallCommands "$search_key")"
  if [ -z "$section" ]; then
    section="$(findDistroInstallCommands "$search_codename")"
  fi

  if [ -z "$section" ]; then
    prettyBox FAILED "No installation method found for ${search_key} or ${search_codename} on ${URL}"
    exit 1
  fi

  prettyBox CURRENT "Install commands:"
  printf '%s\n' "$section"
  echo
  if askYes "Install Tailscale with the commands above?"; then
    printf '%s\n' "$section" | sh -e
  else
    echo "Install aborted."
    exit 1
  fi
}

# --- Main ----------------------------------------------------------------

usage() {
  cat << __USAGE__
Usage: $0 [--install-to-home [DIR]] [--inplace] [--state-dir DIR]
          [--hostname NAME] [--advertise-tags TAGS] [--auth-key-file FILE]
          [--no-accept-dns] [--no-logs] [--yes] [--no-restart]
          [--non-interactive] [-h|--help]
       $0 --check
       $0 --check-health

  --check                  Show what was detected (PLC/Edge/Debian), the install
                           method, free space on /, where /home is mounted, the
                           installed version and RunSSH. Changes nothing.
  --check-health           Only read Tailscale health, without installing. Also
                           warns if Tailscale SSH (RunSSH) is on.
                           Exit 0 for no warnings, 3 for warnings, 1 on error.
  -y, --yes                Approve updates and detached restart (or TS_YES=1).
                           Never starts an interactive login.
  --non-interactive        Never prompt. Updates require --yes.
  --no-restart             Do not start, restart or log in. Static installs
                           only: the apt package always restarts tailscaled.

  --hostname NAME          Tailscale machine name. Also applied if the node is
                           already logged in.
  --advertise-tags TAGS    Tags to request at login, e.g. tag:a,tag:b. Not
                           applied to a node that is already logged in.
  --auth-key-file FILE     Log in with the auth key in FILE, also unattended.
                           Alternatively set TS_AUTHKEY. The key itself is not
                           accepted as an argument, where ps would show it.

                           Tailscale SSH is always switched off after login.

  --install-to-home [DIR]  Install the binaries in DIR
                           (default ${HOME_INSTALL_DIR}) and symlink them from
                           /usr/sbin/tailscale and /usr/bin/tailscaled. State
                           and logs go to the state dir (default
                           ${HOME_STATE_DIR}). Default on WAGO PLCs.
                           Later updates detect the symlinks and keep using DIR.
  --inplace                Install into /usr/sbin and /usr/bin even on a WAGO PLC.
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

# Apply DNS preferences to the logged-in node through the CLI.
enforceDnsPolicy() {
  if ! $ACCEPT_DNS; then
    if "$CLI_COMMAND" set --accept-dns=false >/dev/null 2>&1; then
      prettyBox COMPLETE "Tailscale DNS management disabled (--accept-dns=false)."
    else
      prettyBox FAILED "Could not run 'tailscale set --accept-dns=false' (not logged in yet?). Use 'tailscale up --accept-dns=false'."
      return 1
    fi
  fi
}

# Prints the RunSSH preference: on, off or unknown.
runSshState() {
  case "$("$CLI_COMMAND" debug prefs 2>/dev/null)" in
    *'"RunSSH": true'*) echo on ;;
    *'"RunSSH": false'*) echo off ;;
    *) echo unknown ;;
  esac
}

# Tailscale SSH is never used. Ordinary SSH handles logins.
enforceSshPolicy() {
  if [ "$(runSshState)" = on ]; then
    prettyBox WARNING "Tailscale SSH was on. Turning it off - log in with ordinary SSH from now on."
  fi
  if "$CLI_COMMAND" set --ssh=false >/dev/null 2>&1 && [ "$(runSshState)" != on ]; then
    prettyBox COMPLETE "Tailscale SSH is off (--ssh=false)."
  else
    prettyBox FAILED "Could not run 'tailscale set --ssh=false'. Tailscale SSH may still be on."
    return 1
  fi
}

# Preferences for a node that has an identity (running or stopped).
applyNodePrefs() {
  enforceSshPolicy || return 1
  enforceDnsPolicy || return 1
  if [ -n "$LOGIN_HOSTNAME" ]; then
    "$CLI_COMMAND" set --hostname="$LOGIN_HOSTNAME" ||
      { prettyBox FAILED "Could not set the Tailscale hostname."; return 1; }
    prettyBox COMPLETE "Tailscale hostname: $LOGIN_HOSTNAME"
  fi
}

# Reads the auth key from --auth-key-file, else from TS_AUTHKEY (moved to
# AUTH_KEY in main). Never prints it.
loadAuthKey() {
  if [ -n "$AUTH_KEY_FILE" ]; then
    if [ ! -f "$AUTH_KEY_FILE" ] || [ ! -r "$AUTH_KEY_FILE" ]; then
      prettyBox FAILED "Cannot read the file given with --auth-key-file."
      return 1
    fi
    # Some BusyBox builds lack tr character classes such as [:space:].
    AUTH_KEY=$(tr -d ' \t\r\n' < "$AUTH_KEY_FILE") || return 1
  elif [ -z "$AUTH_KEY" ]; then
    return 0
  fi
  case "$AUTH_KEY" in
    *[!a-zA-Z0-9_?=\&-]*) ;;
    tskey-?*) return 0 ;;
  esac
  prettyBox FAILED "The auth key is empty or malformed (expected tskey-...)."
  return 1
}

# Logs in with the chosen options. The key goes through a private file, so
# it is not visible in the process list.
loginNode() {
  local rc=0
  set -- --ssh=false
  $ACCEPT_DNS || set -- "$@" --accept-dns=false
  [ -z "$LOGIN_HOSTNAME" ] || set -- "$@" --hostname="$LOGIN_HOSTNAME"
  [ -z "$LOGIN_TAGS" ] || set -- "$@" --advertise-tags="$LOGIN_TAGS"
  if [ -n "$AUTH_KEY" ]; then
    trap 'rm -f "$AUTH_KEY_TMP"' EXIT
    trap 'exit 1' HUP INT TERM
    # mktemp creates the file with mode 0600.
    AUTH_KEY_TMP=$(mktemp /tmp/tailscale-authkey.XXXXXX) || return 1
    printf '%s\n' "$AUTH_KEY" > "$AUTH_KEY_TMP" || return 1
    "$CLI_COMMAND" up --auth-key="file:$AUTH_KEY_TMP" --timeout=60s "$@" || rc=$?
    rm -f "$AUTH_KEY_TMP"
    trap - EXIT HUP INT TERM
  else
    "$CLI_COMMAND" up "$@" || rc=$?
  fi
  [ "$rc" -eq 0 ] || prettyBox FAILED "tailscale up failed (exit $rc)."
  return "$rc"
}

checkResolver() {
  if [ ! -s /etc/resolv.conf ]; then
    prettyBox CURRENT "WARNING: /etc/resolv.conf is missing or empty - DNS may not work."
    if $IS_WAGO; then
      echo "Fix: re-submit the DNS servers in WBM (Networking > TCP/IP > DNS Server)," >&2
      echo "or: printf 'nameserver <gateway>\\nnameserver 8.8.8.8\\n' > /etc/resolv.conf" >&2
    fi
  fi
}

# Paths are embedded in init.d and systemd files. Reject shell syntax,
# relative paths, traversal, and the filesystem root.
validDirectory() {
  case "$1" in
    *[!a-zA-Z0-9_./-]*|*/../*|*/..|*/./*|*/.|*//*|/) return 1 ;;
    /*) return 0 ;;
    *) return 1 ;;
  esac
}

validHostname() {
  [ "${#1}" -le 63 ] || return 1
  case "$1" in ''|-*|*-|*[!a-zA-Z0-9-]*) return 1 ;; esac
}

# Comma-separated tag:name list.
validTags() {
  local rest="$1," tag
  while [ -n "$rest" ]; do
    tag=${rest%%,*}
    rest=${rest#*,}
    case "$tag" in tag:[a-zA-Z]*) ;; *) return 1 ;; esac
    case "${tag#tag:}" in *[!a-zA-Z0-9-]*) return 1 ;; esac
  done
}

parseOptions() {
  [ "${TS_YES:-0}" = 1 ] && ASSUME_YES=true
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --install-to-home)
        INSTALL_MODE=home
        INSTALL_MODE_FORCED=true
        case "${2:-}" in
          /*) validDirectory "$2" || return 2
              HOME_INSTALL_DIR=${2%/}
              HOME_DIR_FORCED=true
              shift ;;
        esac ;;
      --inplace) INSTALL_MODE=inplace; INSTALL_MODE_FORCED=true ;;
      --state-dir)
        validDirectory "${2:-}" || return 2
        HOME_STATE_DIR=${2%/}
        shift ;;
      --hostname)
        validHostname "${2:-}" || { prettyBox FAILED "--hostname needs a name with letters, digits and hyphens."; return 2; }
        LOGIN_HOSTNAME=$2
        shift ;;
      --advertise-tags)
        validTags "${2:-}" || { prettyBox FAILED "--advertise-tags needs a list like tag:a,tag:b."; return 2; }
        LOGIN_TAGS=$2
        shift ;;
      --auth-key-file)
        [ -n "${2:-}" ] || { prettyBox FAILED "--auth-key-file needs a file name."; return 2; }
        AUTH_KEY_FILE=$2
        shift ;;
      --check|--check-health) prettyBox FAILED "Use $1 by itself."; return 2 ;;
      --no-accept-dns) ACCEPT_DNS=false ;;
      --no-logs|--no-logs-no-support) NO_LOGS_NO_SUPPORT=true ;;
      --with-logs) NO_LOGS_NO_SUPPORT=false ;;
      -y|--yes) ASSUME_YES=true ;;
      --no-restart) NO_RESTART=true ;;
      --non-interactive) NON_INTERACTIVE=true ;;
      -h|--help) usage; exit 0 ;;
      *) prettyBox FAILED "Unknown option: ${1%%=*}"; return 2 ;;
    esac
    shift
  done
  $ASSUME_YES && NON_INTERACTIVE=true
  return 0
}

# Prints the daemon's state: running, loggedout, stopped or noanswer.
# "tailscale status" exits non-zero when logged out or stopped, but the
# daemon still answers - only a connection error means it is not there.
daemonState() {
  local out
  [ -n "$(tailscaledPid)" ] || { echo noanswer; return; }
  if out="$("$CLI_COMMAND" status 2>&1)"; then
    echo running
  elif printf '%s\n' "$out" | grep -Eqi 'logged out|NeedsLogin'; then
    echo loggedout
  elif printf '%s\n' "$out" | grep -qi 'stopped'; then
    echo stopped
  else
    echo noanswer
  fi
}

# A successful status command can still report health problems. Only log
# health items, never the peer table, login URLs or unrelated status output.
checkTailscaleHealth() {
  local output issues issue rc=0
  if ! output=$("$CLI_COMMAND" status --peers=false 2>&1); then
    prettyBox WARNING "Cannot read Tailscale health. Check 'tailscale status' and login."
    return 1
  fi
  issues=$(printf '%s\n' "$output" | awk '
    /^# Health check:/ {health=1; next}
    health && /^#[[:space:]]+-[[:space:]]+/ {
      sub(/^#[[:space:]]+-[[:space:]]+/, "")
      print
    }
  ') || return 1
  if [ -z "$issues" ]; then
    prettyBox COMPLETE "Tailscale reported no health warnings."
  else
    rc=3
  fi
  while IFS= read -r issue; do
    [ -n "$issue" ] || continue
    if printf '%s\n' "$issue" | grep -qi connmark; then
      prettyBox WARNING "Tailscale could not configure CONNMARK rules. Check kernel support (CONFIG_NETFILTER_XT_CONNMARK and CONFIG_NF_CONNTRACK_MARK)."
    else
      prettyBox WARNING "Tailscale health: $issue"
    fi
  done <<EOF
$issues
EOF
  case "$(runSshState)" in
    off) ;;
    on) prettyBox WARNING "Tailscale SSH is on (RunSSH). Turn it off with 'tailscale set --ssh=false'."
        rc=3 ;;
    *) prettyBox WARNING "Could not read RunSSH. Check that Tailscale SSH is off."
       rc=3 ;;
  esac
  return "$rc"
}

# Waits up to 30 s for tailscaled to answer on its local socket.
waitForDaemon() {
  local i=0
  while [ "$i" -lt 30 ]; do
    i=$((i + 1))
    [ "$(daemonState)" != "noanswer" ] && return 0
    sleep 1
  done
  return 1
}

checkDaemon() {
  local state
  if ! waitForDaemon; then
    prettyBox FAILED "tailscaled is not responding. Check the service before logging in."
    return 1
  fi
  state=$(daemonState)
  case "$state" in
    running)
      prettyBox COMPLETE "Tailscale is logged in: $("$CLI_COMMAND" ip -4 2>/dev/null | head -n1)"
      ;;
    loggedout)
      prettyBox CURRENT "Tailscale is logged out."
      if [ -n "$AUTH_KEY" ] || { ! $NON_INTERACTIVE && askYes "Run tailscale up now?"; }; then
        loginNode || return 1
        prettyBox COMPLETE "Logged in: $("$CLI_COMMAND" ip -4 2>/dev/null | head -n1)"
      else
        prettyBox CURRENT "Login is still required. Use --auth-key-file, or run: tailscale up --ssh=false (for system DNS add --accept-dns=false)."
        return 0
      fi ;;
    stopped)
      prettyBox CURRENT "Tailscale is logged in, but stopped."
      # Set preferences first. A bare "up" then keeps all other settings.
      applyNodePrefs || return 1
      if ! $NON_INTERACTIVE && askYes "Run tailscale up now?"; then
        "$CLI_COMMAND" up || return 1
      else
        prettyBox CURRENT "Run tailscale up to connect."
        return 0
      fi ;;
    *) return 1 ;;
  esac
  if [ "$state" != loggedout ] && [ -n "$LOGIN_TAGS$AUTH_KEY" ]; then
    prettyBox WARNING "The node was already logged in. Auth key and tags were not used; change tags in the admin console."
  fi
  applyNodePrefs || return 1
  checkTailscaleHealth || [ "$?" -eq 3 ]
}

runInstall() {
  local method
  method=$(installMethod)
  case "$method" in
    apt)
      if $NO_RESTART; then
        prettyBox FAILED "The apt package always restarts tailscaled. With --no-restart, choose --inplace or --install-to-home (static binaries)."
        return 1
      fi
      installFromAptRepo || return 1 ;;
    distro)
      # Never approve shell commands scraped from HTML automatically.
      if $NON_INTERACTIVE || $NO_RESTART; then
        prettyBox FAILED "For unattended installs on this distro choose --inplace or --install-to-home explicitly (static binaries)."
        return 1
      fi
      Install_From_Tailscale_Script || return 1
      SERVICE_CHANGED=true ;;
    *)
      installStaticBinaries "$OS_type" || return 1
      CLI_COMMAND="$TS_CLI" ;;
  esac

  if $NO_RESTART; then
    prettyBox CURRENT "Service and login deferred (--no-restart)."
    # Inspect the current daemon only. It may still run the previous version.
    if [ -n "$(tailscaledPid)" ]; then checkTailscaleHealth || :; fi
    return 0
  fi
  if [ "$method" = apt ] && [ -n "$(tailscaledPid)" ]; then
    : # The package has already started or restarted the service.
  elif $SERVICE_CHANGED || [ -z "$(tailscaledPid)" ] || ! $NON_INTERACTIVE; then
    promptRestartTailscaled || return 1
  fi
  if ! $RESTARTED && [ -z "$(tailscaledPid)" ]; then
    prettyBox CURRENT "Service is stopped. Start tailscaled before logging in."
    return 0
  fi
  checkDaemon
}

# Prints an overview for --check. Read-only: no log, no root required.
checkSystem() {
  local kind method current home_dir version fs
  if $IS_WAGO; then kind="WAGO PLC"
  elif isWagoEdge; then kind="WAGO Edge Computer (handled as ordinary Debian)"
  else
    case "$(aptRepoPath)" in
      debian/*) kind=Debian ;;
      ubuntu/*) kind=Ubuntu ;;
      *) kind="Other Linux" ;;
    esac
  fi

  home_dir=$(existingHomeInstallDir "$TS_CLI" "$TS_DAEMON") || home_dir=""
  if [ -n "$home_dir" ]; then current="static binaries in $home_dir"
  elif debPackageInstalled; then current="apt package"
  elif [ -x "$TS_DAEMON" ] && [ -x "$TS_CLI" ]; then current="static binaries in /usr"
  elif command -v "$CLI_COMMAND" >/dev/null 2>&1; then current="other ($(command -v "$CLI_COMMAND"))"
  else current="not installed"
  fi

  method=$(installMethod)
  case "$method" in
    apt) method="apt repository ($(aptRepoPath))" ;;
    distro) method="distro commands from $URL (asks first)" ;;
    *) if [ -n "$home_dir" ] || [ "$INSTALL_MODE" = home ]; then
         method="static binaries in ${home_dir:-$HOME_INSTALL_DIR}"
       else
         method="static binaries in /usr"
       fi ;;
  esac

  version=$(getInstalledVersion)
  printf 'Detected:        %s\n' "$kind"
  printf 'System:          %s, %s (%s)\n' "$OS_NAME" "$OS_type" "$(uname -m)"
  printf 'Installed as:    %s\n' "$current"
  printf 'Install method:  %s\n' "$method"
  printf 'Free on /:       %s\n' "$(df -kP / | awk 'NR==2 {printf "%d MB of %d MB (%s used)", $4/1024, $2/1024, $5}')"
  if [ ! -d /home ]; then
    printf '/home:           missing\n'
  elif [ "$(mountPointOf /home)" = / ]; then
    printf '/home:           on the root filesystem (no separate mount)\n'
  else
    fs=$(df -kP /home | awk 'NR==2 {printf "%s mounted on %s, %d MB free", $1, $NF, $4/1024}')
    if isRamFs /home; then fs="$fs - RAM DISK, not persistent"; fi
    printf '/home:           %s\n' "$fs"
  fi
  printf 'Version:         %s\n' "${version:-not installed}"
  if [ -n "$version" ]; then
    case "$(runSshState)" in
      on) printf 'RunSSH:          ON - turn it off with: tailscale set --ssh=false\n' ;;
      off) printf 'RunSSH:          off\n' ;;
      *) printf 'RunSSH:          unknown (tailscaled not answering, or root required)\n' ;;
    esac
  else
    printf 'RunSSH:          not installed\n'
  fi
}

main() {
  RESTARTED=false
  # Take the key out of the environment so no child process inherits it.
  AUTH_KEY=${TS_AUTHKEY:-}
  unset TS_AUTHKEY
  if [ "$#" -eq 1 ] && [ "$1" = --check ]; then
    [ ! -x "$TS_CLI" ] || CLI_COMMAND="$TS_CLI"
    detectplatform
    detectarchitecture
    loadOsRelease
    detectWago
    applyWagoDefaults 2>/dev/null
    checkSystem
    return 0
  fi
  if [ "$#" -eq 1 ] && [ "$1" = --check-health ]; then
    [ ! -x "$TS_CLI" ] || CLI_COMMAND="$TS_CLI"
    checkTailscaleHealth
    return $?
  fi
  parseOptions "$@" || { usage >&2; return 2; }
  requireRoot
  loadAuthKey || return 1
  openLog || return 1
  prettyBox CURRENT "Installer log: $LOGFILE"
  detectplatform
  detectarchitecture
  loadOsRelease
  detectWago
  applyWagoDefaults
  checkSystemClock || return 1
  showInstallSummary
  if ! runInstall; then
    prettyBox FAILED "Installation or service check failed."
    if [ -n "$STAGING" ]; then printRecoveryHelp "$STAGING/backup"; fi
    return 1
  fi
  if [ -n "$STAGING" ]; then rm -rf "$STAGING" || return 1; fi
  checkResolver
  prettyBox COMPLETE "Installation finished."
}

main "$@"
