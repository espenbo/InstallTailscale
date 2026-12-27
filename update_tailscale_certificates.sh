#!/bin/sh
# WAGO lighttpd certificate maintenance. Run as root with BusyBox ash.
# Daily cron: 0 5 * * * /bin/sh /usr/local/bin/update_tailscale_certificates.sh
set -eu
umask 077

case "$#:${1:-}" in
    0:|1:--check|1:--check-name) ;;
    *) echo "Usage: $0 [--check|--check-name]" >&2; exit 2 ;;
esac
MODE=${1:-update}
LOG_FILE=/var/log/tailscale_cert_update.log
LOCK=/var/run/tailscale-cert-update.lock
SERVICE=/etc/init.d/lighttpd
# WAGO rebuilds https-cert.pem from custom-cert.pem on each service start.
WEB_LINK=/etc/lighttpd/custom-cert.pem
HTTPS_ADDR=${TS_HTTPS_ADDR:-127.0.0.1:443}
RENEW_HOURS=168
RENEW_SECONDS=$((RENEW_HOURS * 3600))

log() {
    printf '%s\n' "$*" >&2
    [ "$MODE" = update ] || return 0
    # Limit the log on WAGO's small /var/log partition. Logging must never
    # prevent recovery of an earlier certificate.
    if [ -f "$LOG_FILE" ] && [ "$(wc -c < "$LOG_FILE")" -ge 65536 ]; then
        printf '' > "$LOG_FILE" || return 0
    fi
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE" || return 0
}

fail() {
    log "ERROR: $*"
    exit 1
}

# Only read the local node. Never guess by matching hostnames against peers.
status=$(tailscale status --json) || fail "Cannot read the local Tailscale status"
if command -v jq >/dev/null 2>&1; then
    name=$(printf '%s\n' "$status" | jq -er '
        select(.BackendState == "Running") | .Self.DNSName |
        select(type == "string" and (test("[^a-zA-Z0-9.-]") | not))')
else
    # Restricted fallback for the indented Tailscale CLI output on WAGO.
    name=$(printf '%s\n' "$status" | awk -F '"' '
        /^[[:space:]]+"BackendState": "Running",?$/ {running++}
        /^[[:space:]]+"Self": [{]$/ {inside=1; blocks++}
        /^[[:space:]]+[}],?$/ {inside=0}
        inside && /^[[:space:]]+"DNSName": "[a-zA-Z0-9.-]+",?$/ {dns=$4; count++}
        END {if (running!=1 || blocks!=1 || count!=1) exit 1; print dns}')
fi || {
    echo "Cannot determine local Tailscale name. Check login and JSON format." >&2
    exit 1
}
unset status
NAME=${name%.}
label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
case "$NAME" in
    *[!a-z0-9.-]*) echo "Invalid local Tailscale DNS name" >&2; exit 1 ;;
esac
if ! printf '%s\n' "$NAME" | grep -Eq "^${label}[.]${label}[.]ts[.]net$"; then
    echo "Invalid local Tailscale DNS name" >&2
    exit 1
fi

printf 'Detected Tailscale DNS name: %s\n' "$NAME"
[ "$MODE" != --check-name ] || exit 0
for tool in openssl timeout cmp; do
    command -v "$tool" >/dev/null || fail "Missing required command $tool"
done

# Keep deployment files separate from tailscaled's own certs/ cache.
STATE_DIR=${TS_STATE_DIR:-}
if [ -z "$STATE_DIR" ]; then
    pid=$(pidof tailscaled 2>/dev/null | awk '{print $1}')
    if [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ]; then
        STATE_DIR=$(tr '\000' '\n' < "/proc/$pid/cmdline" | sed -n 's/^--statedir=//p' | head -n 1)
    fi
    if [ -z "$STATE_DIR" ]; then
        STATE_DIR=/var/lib/tailscale
        if [ -d /home/tailscale-state ]; then STATE_DIR=/home/tailscale-state; fi
    fi
fi
case "$STATE_DIR" in
    /home/*)
        mount=$(df -kP "$STATE_DIR" | awk 'NR==2 {print $NF}')
        [ -n "$mount" ] && [ "$mount" != / ] || fail "Check the mount for $STATE_DIR" ;;
    /*) ;;
    *) fail "TS_STATE_DIR must be an absolute path" ;;
esac
[ -d "$STATE_DIR" ] || fail "Missing state directory $STATE_DIR"
STORE=$STATE_DIR/lighttpd
CURRENT=$STORE/current
PREVIOUS=$STORE/previous
CRT=$NAME.crt
KEY=$NAME.key
PEM=$NAME.pem
CRT_LINK=/etc/certificates/$CRT
PEM_LINK=/etc/certificates/keys/$PEM

# Compare public keys in the same encoding for both EC and RSA. Treat the
# local leaf as the trust anchor for the date, server purpose and name checks.
validPair() {
    local cert key public private_public
    cert=$1/$CRT
    key=$1/$KEY
    [ -s "$cert" ] && [ -s "$key" ] || return 1
    openssl verify -partial_chain -trusted "$cert" -verify_hostname "$NAME" \
        -purpose sslserver "$cert" >/dev/null 2>&1 || return 1
    public=$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null) || return 1
    private_public=$(openssl pkey -in "$key" -passin pass: -pubout 2>/dev/null) || return 1
    [ -n "$public" ] && [ "$public" = "$private_public" ]
}

fresh() {
    openssl x509 -in "$1/$CRT" -checkend "$RENEW_SECONDS" -noout >/dev/null 2>&1
}

pemMatches() {
    [ -s "$1/$PEM" ] && cat "$1/$CRT" "$1/$KEY" | cmp -s - "$1/$PEM"
}

fingerprint() {
    openssl x509 -noout -fingerprint -sha256 "$@" 2>/dev/null
}

# Use SNI even for the loopback connection. Match the exact leaf certificate.
servedFingerprint() {
    timeout 5 openssl s_client -connect "$HTTPS_ADDR" -servername "$NAME" \
        </dev/null 2>/dev/null | fingerprint
}

waitForCertificate() {
    local expected attempt actual
    expected=$1
    attempt=0
    while [ "$attempt" -lt 5 ]; do
        actual=$(servedFingerprint) || actual=""
        [ -n "$actual" ] && [ "$actual" = "$expected" ] && return 0
        attempt=$((attempt + 1))
        [ "$attempt" -ge 5 ] || sleep 1
    done
    return 1
}

pointsTo() {
    [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ]
}

# A check must not acquire a lock, issue a certificate, log to disk or
# touch the service. Also support checking a pre-migration installation.
if [ "$MODE" = --check ]; then
    dir=$CURRENT
    if [ ! -L "$CURRENT" ]; then
        dir=/var/lib/tailscale/certs
        log "Checking the legacy certificate location."
    fi
    validPair "$dir" || fail "Missing, expired, mismatched or invalid certificate/key in $dir"
    openssl x509 -in "$dir/$CRT" -noout -enddate -fingerprint -sha256
    pemMatches "$dir" || fail "Combined PEM is missing or stale"
    pointsTo "$WEB_LINK" "$dir/$PEM" || fail "Unexpected $WEB_LINK target"
    pointsTo "$CRT_LINK" "$dir/$CRT" && pointsTo "$PEM_LINK" "$dir/$PEM" ||
        fail "Certificate links under /etc/certificates need repair"
    expected=$(fingerprint -in "$dir/$CRT")
    actual=$(servedFingerprint) || fail "Cannot read a certificate from $HTTPS_ADDR"
    [ "$expected" = "$actual" ] || fail "HTTPS serves a different certificate"
    if ! fresh "$dir"; then log "Renewal due within seven days."; exit 3; fi
    log "Certificate, key, links and live HTTPS certificate match."
    exit 0
fi

# Publish links with a rename in the destination directory. -T is essential
# for current and previous, which themselves point to directories.
replaceLink() {
    local src dst tmp
    src=$1
    dst=$2
    pointsTo "$dst" "$src" && return 0
    tmp=$(mktemp -d "$(dirname "$dst")/.ts-link.XXXXXX") || return 1
    if ! ln -s "$src" "$tmp/link" || ! mv -fT "$tmp/link" "$dst"; then
        rm -rf "$tmp"
        return 1
    fi
    rmdir "$tmp"
}

reloadServer() {
    "$SERVICE" reload && return 0
    log "Reload failed. Trying a restart."
    "$SERVICE" restart
}

# Save the original targets, including missing links and regular files.
# All snapshots live in a private run directory until commit or recovery.
saveLink() {
    if [ -L "$1" ]; then
        readlink "$1" > "$LOCK/$2.link"
    elif [ -f "$1" ]; then
        cp -p "$1" "$LOCK/$2.file"
    elif [ -e "$1" ]; then
        fail "Unexpected directory or special file at $1"
    fi
}

restoreLink() {
    local tmp
    if [ -f "$LOCK/$2.link" ]; then
        replaceLink "$(cat "$LOCK/$2.link")" "$1"
    elif [ -f "$LOCK/$2.file" ]; then
        tmp=$(mktemp "$1.XXXXXX") || return 1
        cp -p "$LOCK/$2.file" "$tmp" && mv -fT "$tmp" "$1"
    else
        rm -f "$1"
    fi
}

rollback() {
    local failed=false
    log "Restoring the previous certificate configuration."
    restoreLink "$CURRENT" current || failed=true
    restoreLink "$WEB_LINK" web || failed=true
    restoreLink "$CRT_LINK" crt || failed=true
    restoreLink "$PEM_LINK" pem || failed=true
    restoreLink "$PREVIOUS" previous || failed=true
    if $RELOAD_ATTEMPTED; then
        reloadServer || failed=true
        if [ -n "$OLD_FINGERPRINT" ]; then
            waitForCertificate "$OLD_FINGERPRINT" || failed=true
        fi
    fi
    ! $failed
}

finish() {
    local rc=$?
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if $PUBLISHING && ! rollback; then
        log "ERROR: Automatic recovery failed. Check lighttpd and the snapshots in $LOCK before retrying."
        exit 1
    fi
    if [ -n "$STAGED" ] && ! pointsTo "$CURRENT" "$STAGED"; then
        rm -rf "$STAGED"
    fi
    rm -rf "$LOCK"
    if [ "$rc" -ne 0 ]; then log "Certificate update failed."; fi
    exit "$rc"
}

PUBLISHING=false
RELOAD_ATTEMPTED=false
STAGED=""
OLD_FINGERPRINT=""
mkdir "$LOCK" || fail "Another update or an incomplete recovery exists at $LOCK"
trap finish EXIT
trap 'exit 1' HUP INT TERM
[ -x "$SERVICE" ] || fail "Cannot run $SERVICE"
# Older mv implementations follow a directory symlink instead of replacing
# it. Check the actual applet before requesting or publishing any files.
mkdir "$LOCK/test"
ln -s test "$LOCK/a"
ln -s test "$LOCK/b"
mv -fT "$LOCK/a" "$LOCK/b" || fail "This update needs mv with -T support"
mkdir -p "$STORE"
chmod 700 "$STORE"
mkdir -p /etc/certificates/keys

old=""
older=""
if [ -L "$CURRENT" ]; then old=$(readlink "$CURRENT"); fi
if [ -L "$PREVIOUS" ]; then older=$(readlink "$PREVIOUS"); fi
source_dir=$CURRENT
if [ -z "$old" ]; then
    # Reuse a valid legacy export without altering either Tailscale cache.
    source_dir=/var/lib/tailscale/certs
    if ! validPair "$source_dir" || ! fresh "$source_dir"; then
        source_dir=$STATE_DIR/certs
    fi
fi

if ! validPair "$source_dir" || ! fresh "$source_dir"; then
    log "Requesting a valid certificate and matching key for $NAME."
    STAGED=$(mktemp -d "$STORE/set.XXXXXX")
    tailscale cert --cert-file="$STAGED/$CRT" --key-file="$STAGED/$KEY" \
        --min-validity="${RENEW_HOURS}h" "$NAME" || fail "tailscale cert failed"
elif [ -z "$old" ] || ! pemMatches "$CURRENT"; then
    log "Preparing the existing certificate and key for lighttpd."
    STAGED=$(mktemp -d "$STORE/set.XXXXXX")
    cp "$source_dir/$CRT" "$STAGED/$CRT"
    cp "$source_dir/$KEY" "$STAGED/$KEY"
fi

candidate=$CURRENT
if [ -n "$STAGED" ]; then
    validPair "$STAGED" && fresh "$STAGED" || fail "Rejected invalid, mismatched or short-lived certificate"
    cat "$STAGED/$CRT" "$STAGED/$KEY" > "$STAGED/$PEM"
    chmod 600 "$STAGED/$KEY" "$STAGED/$PEM"
    candidate=$STAGED
fi
expected=$(fingerprint -in "$candidate/$CRT")
if [ -z "$STAGED" ] && pointsTo "$WEB_LINK" "$CURRENT/$PEM" &&
   pointsTo "$CRT_LINK" "$CURRENT/$CRT" && pointsTo "$PEM_LINK" "$CURRENT/$PEM"; then
    actual=$(servedFingerprint) || fail "Cannot read a certificate from $HTTPS_ADDR"
    [ "$actual" = "$expected" ] || fail "HTTPS serves a different certificate. Check lighttpd."
    log "Certificate for $NAME is current and verified over HTTPS."
    exit 0
fi

saveLink "$CURRENT" current
saveLink "$PREVIOUS" previous
saveLink "$CRT_LINK" crt
saveLink "$PEM_LINK" pem
saveLink "$WEB_LINK" web
if [ -f "$LOCK/web.file" ]; then
    cp -p "$LOCK/web.file" "$STORE/custom-cert.pem.bak"
fi
OLD_FINGERPRINT=$(servedFingerprint) || OLD_FINGERPRINT=""
reload=false
if [ -n "$STAGED" ] || ! pointsTo "$WEB_LINK" "$CURRENT/$PEM"; then
    reload=true
fi
PUBLISHING=true
if [ -n "$STAGED" ]; then
    replaceLink "$STAGED" "$CURRENT"
fi
replaceLink "$CURRENT/$CRT" "$CRT_LINK"
replaceLink "$CURRENT/$PEM" "$PEM_LINK"
replaceLink "$CURRENT/$PEM" "$WEB_LINK"
if $reload; then
    RELOAD_ATTEMPTED=true
    reloadServer || fail "Unable to reload or restart lighttpd"
fi
waitForCertificate "$expected" || fail "HTTPS verification failed at $HTTPS_ADDR"
if [ -n "$STAGED" ] && [ -n "$old" ]; then
    replaceLink "$old" "$PREVIOUS"
fi
PUBLISHING=false
STAGED=""
# Retain one prior generation. Only prune a directory created by this script.
if [ -n "$old" ] && [ "$old" != "$older" ] && [ "${older%/*}" = "$STORE" ] &&
   pointsTo "$PREVIOUS" "$old" && ! pointsTo "$CURRENT" "$older"; then
    case "${older##*/}" in set.??????) rm -rf "$older" ;; esac
fi
log "Verified the deployed certificate for $NAME at $HTTPS_ADDR."
