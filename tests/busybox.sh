#!/bin/sh
# Run from the repository root with busybox ash tests/busybox.sh.
# All writes, binaries and services are confined to a temporary fixture.
set -eu
bb=$(command -v busybox)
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
    -e "s|/etc/|$root/etc/|g" update_tailscale_certificates.sh > "$root/cert.sh"
sed -e "s|/etc/rc.d|$root/etc/rc.d|g" -e "s|/etc/init.d|$root/etc/init.d|g" \
    -e "s|/etc/systemd/system|$root/etc/systemd/system|g" \
    -e "s|/usr/bin/|$root/usr/bin/|g" -e "s|/usr/sbin/|$root/usr/sbin/|g" \
    -e "s|/home/|$root/home/|g" -e "s|/var/lib/tailscale|$root/old|g" \
    -e "s|/tmp/tailscale-restart|$root/tailscale-restart|g" \
    -e '/^main "\$@"/d' InstallTailscale.sh > "$root/install.sh"
cat >> "$root/install.sh" <<'SH'
requireRoot() { :; }
detectWago() { IS_WAGO=true; }
detectarchitecture() { OS_type=arm; }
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
export mode=init fault=none TS_YES=0
mkdir tailscale_1.2.3_arm
cat > tailscale_1.2.3_arm/tailscale <<'CLI'
#!/bin/sh
echo "$*" >> "$root/calls"
case "$1" in
  status)
    if [ "${2:-}" = --json ]; then cat "$root/status.json"
    elif [ "$fault" = health ]; then
      echo 'peer-not-for-log'
      echo '# Health check:'
      echo '#     - enabling connmark rules: iptables failed'
      echo 'iptables: unknown option --nfmask'
      echo '#     - DNS configuration failed'
    elif [ "$fault" = loggedout ]; then echo 'Logged out.'; exit 1
    elif [ "$fault" = unresponsive ]; then exit 1
    else echo 'Connected'; fi ;;
  version|--version) echo 1.2.3 ;;
  ip) echo 100.64.0.1 ;;
  set) [ "$2" = --accept-dns=false ] ;;
  cert)
    echo certificate > "${2#--cert-file=}"
    echo key > "${3#--key-file=}" ;;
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
cat > status.json <<'JSON'
{
  "BackendState": "Running",
  "Self": {
    "DNSName": "my-plc.tailnet.ts.net."
  }
}
JSON
ash cert.sh --check-name | grep -q my-plc.tailnet.ts.net
mkdir -p etc/lighttpd
cat > etc/init.d/lighttpd <<'SERVICE'
#!/bin/sh
echo "$1" >> "$root/lighttpd.calls"
SERVICE
rm -f bin/openssl
cat > bin/openssl <<'OPENSSL'
#!/bin/sh
[ "$1" = x509 ] && [ "$2" = -checkend ] && [ "$3" = 604800 ]
OPENSSL
chmod 755 etc/init.d/lighttpd bin/openssl
ash cert.sh >/dev/null
ash cert.sh >/dev/null
[ -s etc/lighttpd/custom-cert.pem ]
[ "$(grep -c '^cert ' calls)" -eq 1 ]
[ "$(cat lighttpd.calls)" = reload ]
sed -i 's/my-plc/-invalid/' status.json
if ash cert.sh --check-name >/dev/null 2>&1; then exit 1; fi
echo "PASS certificate name, issuance and repeat check without Bash or jq"
