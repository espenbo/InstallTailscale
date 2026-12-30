#!/bin/sh
# Run from the repository root with busybox ash tests/busybox.sh.
# All writes, binaries and services are confined to a temporary fixture.
set -eu
bb=$(command -v busybox)
OPENSSL=$(command -v openssl)
export OPENSSL
root=$(mktemp -d /tmp/test-install-tailscale.XXXXXX)
trap 'rm -rf "$root"' EXIT
export root
mkdir -p "$root/bin" "$root/usr/bin" "$root/usr/sbin" "$root/home" \
  "$root/etc/init.d" "$root/etc/rc.d" "$root/old" "$root/stage"
for applet in $("$bb" --list); do
  ln -s "$bb" "$root/bin/$applet"
done
PATH="$root/bin:$root/usr/sbin:$root/usr/bin"
export PATH
ash -n InstallTailscale.sh
ash -n update_tailscale_certificates.sh
sed -e "s|/var/log/|$root/|g" -e "s|/var/lib/|$root/var/lib/|g" \
    -e "s|/var/run/|$root/var/run/|g" -e "s|/etc/|$root/etc/|g" update_tailscale_certificates.sh > "$root/cert.sh"
sed -e "s|/etc/rc.d|$root/etc/rc.d|g" -e "s|/etc/init.d|$root/etc/init.d|g" \
    -e "s|/etc/systemd/system|$root/etc/systemd/system|g" \
    -e "s|/usr/bin/|$root/usr/bin/|g" -e "s|/usr/sbin/|$root/usr/sbin/|g" \
    -e "s|/home/|$root/home/|g" -e "s|/var/lib/tailscale|$root/old|g" \
    -e "s|/tmp/tailscale-|$root/tailscale-|g" \
    -e "s|/etc/config-tools|$root/etc/config-tools|g" -e "s|/etc/os-release|$root/etc/os-release|g" \
    -e "s|/sys/class/dmi|$root/sys/class/dmi|g" \
    -e "s|/etc/apt/|$root/etc/apt/|g" -e "s|/usr/share/keyrings|$root/usr/share/keyrings|g" \
    -e '/^main "\$@"/d' InstallTailscale.sh > "$root/install.sh"
# BusyBox ash does not allow hyphens in function names.
cat > "$root/bin/dpkg-query" <<'CMD'
#!/bin/sh
[ -f "$root/deb" ] || exit 1
case "$2" in *Status*) echo 'install ok installed' ;; *) cat "$root/deb" ;; esac
CMD
printf '#!/bin/sh\necho "  Candidate: 1.2.3"\n' > "$root/bin/apt-cache"
cat > "$root/bin/apt-get" <<'CMD'
#!/bin/sh
echo "$*" >> "$root/apt.calls"
case "$*" in
  *' install tailscale')
    echo 1.2.3 > "$root/deb"
    cp "$root/tailscale_1.2.3_arm/tailscale" "$root/bin/tailscale"
    touch "$root/running" ;;
esac
CMD
chmod 755 "$root/bin/dpkg-query" "$root/bin/apt-cache" "$root/bin/apt-get"
cat >> "$root/install.sh" <<'SH'
requireRoot() { :; }
uname() { if [ "${1:-}" = -m ]; then echo "$arch"; else echo Linux; fi; }
uses_systemd() { [ "$mode" = systemd ]; }
tailscaledPid() { if [ -f "$root/running" ]; then echo 42; fi; }
sleep() { :; }
systemctl() {
  echo "$*" >> "$root/systemctl.calls"
  case "$1" in
    show) if [ -e "$root/etc/systemd/system/tailscaled.service" ]; then
            echo LoadState=loaded
          else echo LoadState=not-found; return 4; fi ;;
    daemon-reload) [ "$fault" != service ] ;;
    restart) [ "$fault" != restart ] && touch "$root/running" ;;
  esac
}
df() {
  echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
  if [ "$fault" = unmounted ]; then
    echo "/dev/fixture 500000 1000 499000 1% /"
  else
    echo "/dev/fixture 500000 1000 499000 1% $root/stage"
  fi
}
freeKbOf() {
  case "$fault" in
    space) echo 0 ;;
    headroom) echo 99000 ;;
    *) echo 499000 ;;
  esac
}
curl() {
  while [ "$#" -gt 1 ] && [ "$1" != -o ]; do shift; done
  case "$1" in
    https://*) echo '<li>arm: <a href="tailscale_1.2.3_arm.tgz">arm</a>' ;;
    -o)
      case "$3" in
        *.tgz) cp "$root/archive" "$2" ;;
        *.tgz.sha256)
          case "$fault" in
            missing) return 22 ;;
            malformed) echo broken > "$2" ;;
            mismatch) sha256sum </dev/null > "$2" ;;
            *) sha256sum < "$root/archive" > "$2" ;;
          esac ;;
        */debian/bookworm.noarmor.gpg) echo key > "$2" ;;
        */debian/bookworm.tailscale-keyring.list)
          [ "$fault" != badlist ] || { echo 'deb http://evil.example/ x main' > "$2"; return 0; }
          printf '# Tailscale\ndeb [signed-by=%s] https://pkgs.tailscale.com/stable/debian bookworm main\n' \
            "$root/usr/share/keyrings/tailscale-archive-keyring.gpg" > "$2" ;;
        *) return 1 ;;
      esac ;;
    *) return 1 ;;
  esac
}
if [ "$fault" = clock ]; then
  date() { echo 946684800; }
  trySyncClockViaNtp() { return 1; }
fi
main "$@"
SH
cd "$root"
export mode=init fault=none TS_YES=0 arch=armv7l
mkdir etc/config-tools
echo false > runssh
mkdir tailscale_1.2.3_arm
cat > tailscale_1.2.3_arm/tailscale <<'CLI'
#!/bin/sh
echo "$*" >> "$root/calls"
[ -z "${TS_AUTHKEY:-}" ] || exit 9
case "$1" in
  status)
    if [ "${2:-}" = --json ]; then cat "$root/status.json"
    elif [ "$fault" = health ]; then
      echo 'peer-not-for-log'
      echo '# Health check:'
      echo '#     - enabling connmark rules: iptables failed'
      echo 'iptables: unknown option --nfmask'
      echo '#     - DNS configuration failed'
    elif [ "$fault" = loggedout ] && [ ! -e "$root/loggedin" ]; then echo 'Logged out.'; exit 1
    elif [ "$fault" = unresponsive ]; then exit 1
    else echo 'Connected'; fi ;;
  version|--version) echo 1.2.3 ;;
  ip) echo 100.64.0.1 ;;
  set)
    case "$2" in
      --ssh=false) [ "$fault" != sshfail ] && echo false > "$root/runssh" ;;
      --accept-dns=false|--hostname=*) ;;
      *) exit 1 ;;
    esac ;;
  debug) printf '{\n\t"RunSSH": %s,\n}\n' "$(cat "$root/runssh")" ;;
  up)
    file=${2#--auth-key=file:}
    [ "$(ls -l "$file" | cut -c 1-10)" = -rw------- ] || exit 1
    cat "$file" > "$root/key.seen"
    [ "$fault" != upfail ] && touch "$root/loggedin" ;;
  cert)
    [ "$4" = --min-validity=168h ] || exit 1
    cp "$root/issue.crt" "${2#--cert-file=}" || exit 1
    [ "$fault" != partial ] || exit 1
    cp "$root/issue.key" "${3#--key-file=}" ;;
  *) exit 1 ;;
esac
CLI
cp tailscale_1.2.3_arm/tailscale tailscale_1.2.3_arm/tailscaled
chmod 755 tailscale_1.2.3_arm/*
tar czf archive tailscale_1.2.3_arm
echo state > old/tailscaled.state
echo log > old/tailscaled.log1.txt

run() { ash "$root/install.sh" "$@" </dev/null >out 2>&1 || { cat out; exit 1; }; }
reject() {
  if ash "$root/install.sh" "$@" </dev/null >out 2>&1; then
    cat out
    echo "Unexpected success ($fault)" >&2
    exit 1
  fi
}
run --help
reject --state-dir ../unsafe
reject --install-to-home /
reject --state-dir '/home/with space'
[ ! -f install-tailscale.log ]
for fault in clock unmounted mismatch missing malformed; do
  reject --yes --no-restart
  [ ! -e calls ] && [ ! -e usr/sbin/tailscale ] || exit 1
  [ -z "$(ls -A stage)" ]
done
echo "PASS options, unset clock, missing mount and SHA256 failures"
fault=headroom
reject --inplace --yes --no-restart
grep -q 'would leave only' install-tailscale.log
fault=space
reject --yes --no-restart
[ -s old/tailscaled.log1.txt ]
[ ! -e home/tailscale-state ]
[ -z "$(ls -A stage)" ]
echo "PASS preflight before migration"
fault=none
run --yes --no-restart --no-accept-dns
[ -L usr/sbin/tailscale ]
[ -L usr/bin/tailscaled ]
[ -L etc/rc.d/S99_tailscale ]
[ ! -e old/tailscaled.log1.txt ]
cmp home/tailscale-state/tailscaled.state old/tailscaled.state
[ -z "$(ls -A stage)" ]
ash -n etc/init.d/tailscale
grep -q 'Verified SHA256' install-tailscale.log
if grep -q -- --no-accept-dns etc/init.d/tailscale; then exit 1; fi
echo "PASS BusyBox static install, state, init.d, log and cleanup"
run --inplace --yes --no-restart
[ ! -L usr/sbin/tailscale ]
[ ! -L usr/bin/tailscaled ]
[ -s etc/init.d/tailscale.bak ]
run --no-restart --install-to-home "$root/home/custom"
[ "$(readlink usr/sbin/tailscale)" = "$root/home/custom/tailscale" ]
sed -i 's/echo 1.2.3/echo 1.2.30/' home/custom/tailscale
reject --non-interactive --no-restart
fault=service
mode=systemd
reject --yes --no-restart
grep -q 'echo 1\.2\.30 ' stage/*/backup/tailscale.bak
grep -q 'echo 1\.2\.3 ' home/custom/tailscale
[ ! -e running ]
echo "PASS relocation, version check, service failure and retained backup"
fault=restart
reject --yes
grep -q 'Restart failed' install-tailscale.log
fault=none
TS_YES=1
run --no-accept-dns
[ -e running ]
grep -q 'set --accept-dns=false' calls
unit=etc/systemd/system/tailscaled.service
[ -s "$unit" ]
grep -q 'RequiresMountsFor=.*home/custom' "$unit.d/"*.conf
grep -q '[$]FLAGS' "$unit.d/"*.conf
[ "$(grep -c '^restart' systemctl.calls)" -eq 2 ]
run --check-health
grep -q 'no health warnings' out
fault=health
cp install-tailscale.log before
rc=0
ash install.sh --check-health >out 2>&1 || rc=$?
[ "$rc" -eq 3 ]
cmp before install-tailscale.log
grep -q 'WARNING.*CONNMARK' out
grep -q 'WARNING.*DNS configuration failed' out
run --no-restart
grep -q 'WARNING.*CONNMARK' install-tailscale.log
if grep -q 'peer-not-for-log' install-tailscale.log; then exit 1; fi
run --yes
grep -q 'WARNING.*DNS configuration failed' install-tailscale.log
echo "PASS health warnings on successful status, read-only check and log filtering"
fault=loggedout
run --yes
if grep -q '^up' calls; then exit 1; fi
[ "$(grep -c '^restart' systemctl.calls)" -eq 2 ]
fault=unresponsive
rc=0
ash install.sh --check-health >out 2>&1 || rc=$?
[ "$rc" -eq 1 ]
grep -q 'Cannot read Tailscale health' out
reject --yes
echo "PASS systemd, restart failure, DNS, login and daemon timeout"
# Tailscale SSH: reported by the health check, switched off by an install.
fault=none
echo true > runssh
rc=0
ash install.sh --check-health >out 2>&1 || rc=$?
[ "$rc" -eq 3 ]
grep -q 'WARNING.*RunSSH' out
[ "$(cat runssh)" = true ]
run --yes
[ "$(cat runssh)" = false ]
fault=sshfail
reject --yes
echo "PASS Tailscale SSH warning and enforcement"

# Login options. The key must never appear in arguments, output or logs.
fault=loggedout
reject --yes --hostname bad_name
reject --yes --advertise-tags a,tag:b
reject --yes --auth-key-file missing
reject --yes --auth-key=tskey-auth-secret
if grep -q secret out; then exit 1; fi
printf 'tskey-auth-secret1\r\n' > keyfile
: > calls
run --yes --hostname plc-1 --advertise-tags tag:a,tag:b --auth-key-file keyfile
[ "$(cat key.seen)" = tskey-auth-secret1 ]
grep -q '^up --auth-key=file:.* --ssh=false --hostname=plc-1 --advertise-tags=tag:a,tag:b$' calls
rm loggedin
TS_AUTHKEY=tskey-auth-secret2 run --yes
[ "$(cat key.seen)" = tskey-auth-secret2 ]
if grep -q secret calls out install-tailscale.log; then exit 1; fi
if ls tailscale-authkey.* 2>/dev/null; then exit 1; fi
: > calls
run --yes --hostname plc-2 --advertise-tags tag:a
grep -q '^set --hostname=plc-2' calls
if grep -q '^up' calls; then exit 1; fi
grep -q 'WARNING.*already logged in' out
rm loggedin
echo "PASS hostname, tags and auth key without exposure"

# Detection and the read-only overview.
snapshot() { find . -type f ! -name out ! -name calls ! -name before ! -name after -exec ls -l {} + ; }
fault=none
cat > etc/os-release <<'OS'
PRETTY_NAME="WAGO firmware"
ID=wago
OS
snapshot > before
run --check
snapshot > after
cmp before after
grep -q 'Detected: *WAGO PLC' out
grep -q 'RunSSH: *off' out
grep -q "Installed as: *static binaries in $root/home" out
rm etc/config-tools -r
run --check
grep -q 'Detected: *Other Linux' out
mkdir etc/config-tools
cat > etc/os-release <<'OS'
PRETTY_NAME="Debian GNU/Linux 12 (bookworm) WAGO"
ID=debian
VERSION_ID="12"
VERSION_CODENAME=bookworm
OS
arch=x86_64
run --check
grep -q 'Detected: *WAGO Edge' out
grep -q 'Install method: *static binaries in .*/home' out
mkdir hidden
mv usr/sbin/tailscale usr/bin/tailscaled hidden/
run --check
grep -q 'Install method: *apt repository (debian/bookworm)' out
grep -q 'Version: *not installed' out
reject --check --yes
echo "PASS PLC, Edge and existing install detection"

# apt repository on Debian, without prompts.
rm -f running
TS_YES=0
reject --yes --no-restart
fault=badlist
reject --yes
[ ! -e etc/apt/sources.list.d/tailscale.list ]
[ ! -e usr/share/keyrings/tailscale-archive-keyring.gpg ]
[ ! -e apt.calls ]
fault=none
: > systemctl.calls
run --non-interactive
[ "$(cat usr/share/keyrings/tailscale-archive-keyring.gpg)" = key ]
[ "$(ls -l etc/apt/sources.list.d/tailscale.list | cut -c 1-10)" = -rw-r--r-- ]
[ "$(ls -A etc/apt/sources.list.d)" = tailscale.list ]
grep -q ' install tailscale$' apt.calls
[ ! -s systemctl.calls ]
[ ! -e usr/bin/tailscaled ]
: > apt.calls
run --yes
if grep -q install apt.calls; then exit 1; fi
echo 1.2.2 > deb
reject --non-interactive
if grep -q install apt.calls; then exit 1; fi
run --yes
grep -q ' install tailscale$' apt.calls
rm deb bin/tailscale
mv hidden/* usr/sbin/
mv usr/sbin/tailscaled usr/bin/
echo "PASS apt repository, validation and unattended update"
cat > status.json <<'JSON'
{
  "BackendState": "Running",
  "Self": {
    "DNSName": "my-plc.tailnet.ts.net."
  }
}
JSON
ash cert.sh --check-name | grep -q my-plc.tailnet.ts.net
export TS_STATE_DIR="$root/home/tailscale-state"
mkdir -p etc/lighttpd var/run
cat > etc/init.d/lighttpd <<'SERVICE'
#!/bin/sh
echo "$1" >> "$root/lighttpd.calls"
n=$(wc -l < "$root/lighttpd.calls")
case "$fault:$n" in
    restart:1|down:1|down:2) exit 1 ;;
    stale:1) exit 0 ;;
esac
if [ -f "$root/etc/lighttpd/custom-cert.pem" ]; then
    "$OPENSSL" x509 -in "$root/etc/lighttpd/custom-cert.pem" -out "$root/served"
else
    rm -f "$root/served"
fi
SERVICE
# Use real OpenSSL for key, certificate and fingerprint checks. Only the
# network handshake is simulated, independently from the active symlink.
rm -f bin/openssl bin/sleep
cat > bin/openssl <<'OPENSSL'
#!/bin/sh
if [ "$1" = s_client ]; then
    [ "$3" = 127.0.0.1:443 ] && [ "$5" = my-plc.tailnet.ts.net ] || exit 1
    cat "$root/served"
else
    exec "$OPENSSL" "$@"
fi
OPENSSL
printf '#!/bin/sh\nexit 0\n' > bin/sleep
chmod 755 etc/init.d/lighttpd bin/openssl bin/sleep

name=my-plc.tailnet.ts.net
store="$TS_STATE_DIR/lighttpd"
current="$store/current"
web=etc/lighttpd/custom-cert.pem
log=tailscale_cert_update.log
issue() {
    "$OPENSSL" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -nodes -days "$1" -subj "/CN=$2" -addext "subjectAltName=DNS:$2" \
        -keyout issue.key -out issue.crt 2>/dev/null
}
cert() { ash cert.sh "$@" >out 2>&1 || { cat out; exit 1; }; }
certFail() {
    rc=0
    ash cert.sh "$@" >out 2>&1 || rc=$?
    if [ "$rc" != 1 ]; then cat out; echo "Expected failure: $fault"; exit 1; fi
}
fault=none
issue 60 "$name"
certFail --check
[ ! -d "$store" ]
[ ! -e "$log" ]
cert
[ -s "$web" ]
[ "$(grep -c '^cert ' calls)" -eq 1 ]
[ "$(cat lighttpd.calls)" = reload ]
cp "$log" log.before
cert --check
cmp log.before "$log"
cert
[ "$(cat lighttpd.calls)" = reload ]
[ "$(grep -c '^cert ' calls)" -eq 1 ]
echo "PASS first deployment, read-only check and unchanged daily run"

old=$(readlink "$current")
rm "$current/$name.key"
certFail --check
fault=partial
certFail
[ "$(readlink "$current")" = "$old" ]
fault=none
issue 60 "$name"
cp issue.key saved.key
cp "$old/$name.pem" issue.key
certFail
mv saved.key issue.key
issue 60 wrong.tailnet.ts.net
certFail
issue 2 "$name"
certFail
[ "$(readlink "$current")" = "$old" ]
[ "$(cat lighttpd.calls)" = reload ]
issue 60 "$name"
cert
[ "$(readlink "$store/previous")" = "$old" ]
cert --check
echo "PASS missing key, partial issuance, wrong key, wrong DNS name and short lifetime"

# Replace the current files with a matching, near-expiry test pair.
issue 2 "$name"
cp issue.key "$current/$name.key"
cp issue.crt "$current/$name.crt"
cat issue.crt issue.key > "$current/$name.pem"
cp issue.crt served
rc=0
ash cert.sh --check >out 2>&1 || rc=$?
[ "$rc" = 3 ]
old=$(readlink "$current")
issue 60 "$name"
for fault in stale down; do
    : > lighttpd.calls
    certFail
    [ "$(readlink "$current")" = "$old" ]
    cmp served "$old/$name.crt"
    [ ! -d var/run/tailscale-cert-update.lock ]
    grep -q 'Restoring' out
done
fault=restart
: > lighttpd.calls
cert
grep -q restart lighttpd.calls
cert --check
[ "$(readlink "$store/previous")" = "$old" ]
[ "$(find "$store" -type d -name 'set.*' | wc -l)" -eq 2 ]
echo "PASS due status, failed restart, stale TLS rollback and successful restart fallback"

fault=none
: > lighttpd.calls
dd if=/dev/zero of="$log" bs=1024 count=65 2>/dev/null
ln -sf "$root/missing" "etc/certificates/$name.crt"
cert
cert --check
[ ! -s lighttpd.calls ]
[ "$(wc -c < "$log")" -lt 65536 ]
echo "PASS link repair and bounded log"

# A first migration can replace a regular WAGO custom certificate. Simulate
# an unsuccessful reload and check that both the file and links are restored.
export TS_STATE_DIR="$root/home/other-state"
mkdir -p "$TS_STATE_DIR" var/lib/tailscale/certs
legacy=var/lib/tailscale/certs
cp "$current/$name.crt" "$legacy/$name.crt"
cp "$current/$name.key" "$legacy/$name.key"
cp "$current/$name.pem" "$legacy/$name.pem"
rm "$web"
cp "$legacy/$name.pem" "$web"
cp calls calls.before
: > lighttpd.calls
fault=down
certFail
[ ! -L "$web" ]
cmp "$web" "$legacy/$name.pem"
assert_link=$(readlink "etc/certificates/$name.crt")
[ "$assert_link" = "$current/$name.crt" ]
[ ! -e "$TS_STATE_DIR/lighttpd/current" ]
fault=none
cert
cert --check
cmp "$legacy/$name.pem" "$TS_STATE_DIR/lighttpd/custom-cert.pem.bak"
[ "$(grep -c '^cert ' calls)" -eq "$(grep -c '^cert ' calls.before)" ]
mkdir var/run/tailscale-cert-update.lock
certFail
[ -d var/run/tailscale-cert-update.lock ]
echo "PASS legacy import, original file recovery, permanent backup and concurrent run guard"
sed -i 's/my-plc/-invalid/' status.json
if ash cert.sh --check-name >/dev/null 2>&1; then exit 1; fi
echo "PASS certificate name check without Bash or jq"
