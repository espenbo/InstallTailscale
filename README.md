# Install Tailscale

Script for automatically finding and installing the right Tailscale package for the current system, and safely updating it later.
It detects the platform, architecture and distro, installs Tailscale with the method that fits, and updates an existing installation when a newer version is available.

## WAGO controllers (PFC, CC100, Touch Panel)

**Use the defaults - they keep Tailscale off the small root filesystem.**

In December 2026 a WAGO PFC100 G2 hung completely: the CODESYS KBus watchdog tripped and WBM, SSH and OPC UA stopped responding until the power was cycled. The cause was a full root filesystem (`/` is only 274 MB). Tailscale had put 70 MB of binaries in `/usr` and 28 MB of `tailscaled.log*.txt` in `/var/lib/tailscale`. With no space left, tailscaled could not rewrite `/etc/resolv.conf` and left it missing, so DNS stopped working as well.

The script now detects WAGO controllers automatically (`/etc/config-tools`, `/etc/os-release` or `/usr/bin/codesys3`) and then by default:

- installs the binaries in `/home/tailscale-bin` and symlinks them from `/usr/sbin/tailscale` and `/usr/bin/tailscaled`
- keeps state **and** local log files in `/home/tailscale-state` (`--statedir`, `TS_LOGS_DIR`)
- migrates an existing `/var/lib/tailscale` state to `/home/tailscale-state` and deletes the old log files there
- runs tailscaled with `nice -n 10` when available and logs a warning if the applet is missing
- writes tailscaled's own output to `/home/tailscale-state/tailscaled.out` for troubleshooting
- writes an init script that waits for `/home` before starting and deletes local log files over 5 MB at start-up
- warns if `/etc/resolv.conf` is missing or empty

In home mode on WAGO, the binary and state directories must be on persistent storage outside the root filesystem. If the mount is missing, the installer stops. Check with `df -kP / /home` before maintenance.

Tailscale still manages DNS (MagicDNS) by default. Use `--no-accept-dns` to leave DNS to WBM.

Run it on the PLC:

```sh
/bin/sh /home/InstallTailscale.sh
```

Check afterwards:

```sh
/bin/sh /home/InstallTailscale.sh --check-health
df -h /                          # root filesystem should keep plenty of free space
tailscale status                 # node connected
ps | grep [t]ailscaled           # --statedir=/home/tailscale-state
ls -la /etc/rc.d/S99_tailscale   # autostart link -> /etc/init.d/tailscale
cat /etc/resolv.conf             # nameserver 100.100.100.100 when MagicDNS is on
```

The standalone health check reads the local daemon without installing software, changing firewall rules, restarting services or replacing the installer log. Exit code `0` means Tailscale reported no warnings, `3` means it reported warnings and `1` means the status check failed.

On a PFC300 running WAGO kernel `6.6.151-rt78-w05.17.02`, both `CONFIG_NETFILTER_XT_CONNMARK` and `CONFIG_NF_CONNTRACK_MARK` were disabled. Tailscale reported a CONNMARK warning even with an active direct connection. The installer reports this limitation and leaves the firewall configuration alone.

## Features

- **Version-aware updates.** Compares the installed version with the latest available one and only updates when needed. When the version is already current, it still checks the init script and, on WAGO, moves an installation on the root filesystem to `/home`.
- **Two install paths.** WAGO, arm, arm64 and 386 use static binaries. Other amd64 hosts default to interactive distro commands from the stable package page. Explicit `--inplace` or `--install-to-home` selects static binaries on amd64 too. Use the same mode on subsequent runs.
- **SHA256 verification.** Every static archive must match the [official checksum](https://pkgs.tailscale.com/stable/) before extraction. Missing or invalid checksums abort the installation. Both downloads use verified HTTPS and trust the same server.
- **Systemd support.** Static installs create a base unit if needed and manage `/etc/systemd/system/tailscaled.service.d/10-install-tailscale.conf`. The override sets mount dependencies, state and log paths, priority and the daemon command. It uses `PORT` and `FLAGS` from `/etc/default/tailscaled`. Review local customizations to `ExecStart` and `ExecStopPost` before switching to static binaries.
- **Safe atomic upgrades.** Existing binaries are never removed before the new ones are downloaded, extracted and verified to run. They are only ever replaced by an atomic rename.
- **Space checks.** Static installs check available space before replacing binaries or migrating state. A running daemon may keep a deleted binary allocated until it exits.
- **Free space left after the install.** An in-place install is refused if it would leave less than 50 MB or 20 % free on the target filesystem.
- **Never staged on a RAM disk.** Downloads and extraction are never placed on tmpfs/ramfs, which would use the PLC's memory.
- **Install to `/home`.** With `--install-to-home [DIR]` (default on WAGO) the binaries go to DIR and `/usr/sbin/tailscale` and `/usr/bin/tailscaled` become symlinks. The script checks that DIR is persistent and not mounted `noexec` before switching. Later runs detect the symlinks and keep updating DIR.
- **Backups kept on failure.** The previous binaries are backed up (from `/proc/<pid>/exe` if the file on disk is broken). Backups and downloads are only deleted after a successful install; on failure their paths are printed with recovery hints.
- **Init script kept up to date.** An existing `/etc/init.d/tailscale` that differs from the current version is backed up to `.bak` and replaced. Autostart uses `/etc/rc.d/S99_tailscale` (WAGO) or `update-rc.d`.
- **Restart before login.** tailscaled is restarted first, optionally detached so the restart survives the SSH-over-Tailscale session it may interrupt. The script waits for the restart to finish, tells the states *running*, *logged out* and *stopped* apart, and offers `tailscale up` when the node is not connected.
- **BusyBox-compatible.** Avoids GNU-only flags (e.g. `wc -c` instead of `stat -c%s`, plain sed/awk instead of `grep -P`).
- **Clock check.** A date before 2024 UTC or more than a day before the script modification time triggers an NTP attempt. The fixed lower bound also catches a freshly copied script on a controller with an unset clock. TLS certificate validation remains enabled.
- **Log file.** The latest installer status messages go to `install-tailscale.log` next to the script. If that directory is read-only, the installer prints the path of a private log in `/tmp`.

## Usage

```sh
/bin/sh ./InstallTailscale.sh [options]
```

| Option | Effect |
|---|---|
| `--install-to-home [DIR]` | Install the binaries in DIR (default `/home/tailscale-bin`) and symlink them from `/usr`. State and logs go to the state directory. **Default on WAGO.** |
| `--inplace` | Install into `/usr/sbin` and `/usr/bin`, also on WAGO. Refused if it leaves less than 50 MB / 20 % free. |
| `--state-dir DIR` | Dedicated, absolute state and log directory in home mode (default `/home/tailscale-state`). The installer sets mode 0700. |
| `--yes`, `-y` | Approve updates and a detached restart when needed. Equivalent to `TS_YES=1`. Skips interactive login. |
| `--non-interactive` | Never read stdin. Without `--yes`, an available update requires approval and exits with an error. Restarts are deferred. |
| `--no-restart` | Leave the current service running or stopped. Defer login and DNS changes. |
| `--check-health` | Run the standalone health check. Use this option by itself. |
| `--no-accept-dns` | Do not let Tailscale manage `/etc/resolv.conf` (MagicDNS); leave DNS to the system (WBM on WAGO). |
| `--no-logs` | Pass `--no-logs-no-support` to tailscaled. Only if your tailnet does not require logging - otherwise the node connects and is stopped a second later. |
| `-h`, `--help` | Show the help text. |

Run as root. For unattended amd64 installs outside WAGO, explicitly select the static install mode. The installer requires interactive approval for distro shell commands. Use absolute paths without spaces or shell metacharacters for custom directories.

```sh
/bin/sh ./InstallTailscale.sh                           # auto-detect
/bin/sh ./InstallTailscale.sh --yes --no-restart        # WAGO maintenance window
/bin/sh ./InstallTailscale.sh --yes --install-to-home   # unattended static install
/bin/sh ./InstallTailscale.sh --install-to-home /home/ts  # custom binary directory
/bin/sh ./InstallTailscale.sh --no-accept-dns             # keep DNS from WBM
```

An unattended install never runs `tailscale up`. A responsive daemon may still need login. Check `tailscale status` and run `tailscale up` or `tailscale up --accept-dns=false` separately. After `--no-restart`, restart with `/etc/init.d/tailscale restart` or `systemctl restart tailscaled` when safe. A restart can disconnect SSH over Tailscale.

## Dependencies

- BusyBox `ash` as `/bin/sh` and common applets including `mktemp`, `cmp`, `pidof`, `sort` and `cut`
- `curl` with HTTPS and trusted CA certificates
- `sha256sum` or `openssl` for static downloads
- Optional `ntpclient` and `timeout` for bounded clock synchronization
- `tar` - extracting the archives
- `sed`, `awk` - parsing the download page
- `wc`, `df` - portable size and free-space checks
- Must be run as root; the script checks this itself.

## Script functions

| Function | Purpose |
|---|---|
| `requireRoot` | Exits if not run as root. |
| `prettyBox` | Writes status messages to stderr and the installer log. |
| `checkSystemClock` | Checks the clock and tries NTP if it looks wrong. |
| `detectWago`, `applyWagoDefaults` | Detect a WAGO controller and apply the WAGO defaults unless overridden. |
| `detectplatform`, `detectarchitecture`, `loadOsRelease` | Detect OS, CPU architecture and distro. |
| `installStaticBinaries` | Checks versions, stages and installs binaries, and configures the service. |
| `downloadAndStageBinaries`, `verifyDownloadChecksum` | Verify the archive before extraction and test both executables. |
| `preflightInPlace`, `preflightHome` | All space and filesystem checks, before anything is changed. |
| `installBinaries` | Backs up and installs the binaries (atomic rename, or into `/home` with symlinks). |
| `migrateStateDir` | Copies an old `/var/lib/tailscale` state to the new state directory and deletes old log files. |
| `writeInitdScript`, `ensureAutostart` | Writes or updates `/etc/init.d/tailscale` and enables it at boot. |
| `promptRestartTailscaled` | Restarts tailscaled, optionally detached, and waits for it. |
| `daemonState`, `waitForDaemon` | Report whether tailscaled is running, logged out, stopped or not answering. |
| `checkTailscaleHealth` | Report Tailscale health warnings in the terminal and installation log without listing peers. Warnings alone do not fail an installation. With `--no-restart`, the check inspects the daemon currently running. |
| `enforceDnsPolicy`, `checkResolver` | Apply the DNS preference via the CLI and warn about a missing resolver configuration. |
| `Install_From_Tailscale_Script` | Looks up and runs Tailscale's official per-distro install commands (amd64). |

## Configuration

Variables at the top of the script:

| Variable | Default | Meaning |
|---|---|---|
| `URL` | `https://pkgs.tailscale.com/stable/` | Download source. |
| `MIN_REQUIRED_SPACE_MB` | 200 | Free space needed on the filesystem used for download, extraction and backups. |
| `HOME_INSTALL_DIR` | `/home/tailscale-bin` | Binary directory in home mode. |
| `HOME_STATE_DIR` | `/home/tailscale-state` | State and log directory in home mode. |
| `ROOT_MIN_FREE_AFTER_MB` / `_PCT` | 50 / 20 | Minimum free space left after an in-place install. |
| `MAX_LOGFILE_KB` | 5120 | Local log files larger than this are deleted when tailscaled starts. |

## System requirements

- Linux or Darwin.
- amd64, 386, arm64 or arm (armv6l/armv7l).
- Root privileges.

## Local regression tests

Run `busybox ash tests/busybox.sh` from the repository root. The suite uses temporary files, a local test archive and simulated services. It runs without root or network access.

## Known issues

- If no filesystem has room for a safe install, the script stops with a clear error and changes nothing.
- The generated init script requires `pidof` and `kill -0`. BusyBox applets vary by firmware.
- **Do not use `--no-logs-no-support` on a tailnet that requires logging.** `tailscale up` returns without an error, the node reaches *Running* and is switched to *Stopped* a second later (`tailscale status`: "Tailscale is stopped"). `tailscale login` shows the real cause: "tailnet requires logging to be enabled". Earlier versions of this script set the flag on WAGO by default.
- A copied state was not always accepted after moving to `/home`: on one PFC100 the node came up logged out and had to be logged in again.

# update_tailscale_certificates.sh

`update_tailscale_certificates.sh` automates renewing and installing a Tailscale-issued HTTPS certificate for a WAGO PLC's `lighttpd` web management interface. It detects the device's Tailscale DNS name, renews the certificate only when it's actually close to expiry, and points `lighttpd` at it - restarting the web server only when something actually changed. **The previous version was verified end-to-end on a real PFC300** (WAGO 750-8302), including confirming in a browser that the correct certificate (not WAGO's factory default) is served.

---

### Key Features

#### 1. **Dynamic DNS Name Detection**

- Retrieves the device's own DNS name from `tailscale status --json`.
- Strips the trailing period Tailscale's DNS names carry, for compatibility with `tailscale cert`.

#### 2. **Certificate Management**

- Renews via `tailscale cert` only when the certificate has less than 7 days of validity left.
- Combines the `.crt` and `.key` into a `.pem` file, rebuilt only when the source files are newer than it (or it's missing) - not on every run.

#### 3. **Web Server Integration**

- Points `/etc/lighttpd/custom-cert.pem` at the PEM file - **not** `https-cert.pem` directly. WAGO's own `/etc/init.d/lighttpd` unconditionally re-symlinks `https-cert.pem` to `custom-cert.pem` (if present) or the factory `default-cert.pem` on every start/reload, so writing to `https-cert.pem` directly gets silently clobbered the moment lighttpd restarts. This was found by testing on a live PFC300: the script reported success, but the browser kept showing WAGO's factory certificate until the target was corrected to `custom-cert.pem`, which is WAGO's actual "bring your own certificate" hook and survives restarts.
- Only reloads/restarts `lighttpd` when the certificate content or the `custom-cert.pem` symlink target actually changed - a routine cron run that finds nothing to renew doesn't restart the web server.

#### Bugs found and fixed during testing on real hardware

- **Missing PEM staleness check**: a renewed `.crt`/`.key` never got recombined into the PEM lighttpd actually reads, once the PEM existed once.
- **Wrong lighttpd target** (`https-cert.pem` instead of `custom-cert.pem`) - see above.
- **`mv` under `set -e`**: backing up an existing cert file with `mv` aborted the whole script if nothing existed yet at the target (e.g. first run on a device with no prior custom cert). Now guarded with an existence check.
- **openssl stdout leak**: `openssl x509 -checkend ... -noout` prints its own "Certificate will/will not expire" line even with `-noout` (that flag only suppresses the certificate dump). Left unredirected, that text got captured into the same variable as the script's own `echo "valid"`, so the equality check never matched and the script always believed renewal was needed, regardless of actual expiry.
- **Unconditional lighttpd restart**: previously reloaded/restarted lighttpd on every run, even when nothing changed. Now gated behind an actual content or symlink-target change.

---

### How to Set It Up

Save the script as `/usr/local/bin/update_tailscale_certificates.sh` and check the local node name before enabling cron.

```sh
/bin/sh /usr/local/bin/update_tailscale_certificates.sh --check-name
```

Use the following entry in the root crontab. The daily check at 05:00 allows retries during the seven-day renewal window. The script writes its own status log.

```cron
0 5 * * * /bin/sh /usr/local/bin/update_tailscale_certificates.sh
```

Check the status log after the first run.

```sh
tail -f /var/log/tailscale_cert_update.log
```

---

# update_tailscale_certificates_and_opcua.sh

**Status: experimental / unverified - do not deploy via cron as-is.** This script extends the same certificate logic to also push the Tailscale certificate into the CODESYS OPC UA server's PKI store (`/home/codesys_root/.pki/own/{cert,key}`), converted to DER, and restarts the CODESYS runtime. The `lighttpd` half shares every fix listed above for `update_tailscale_certificates.sh` and is equally trustworthy. **The OPC UA half is not confirmed to work, and the available evidence suggests it likely doesn't**, at least not without further work:

- WAGO support has stated the CODESYS OPC UA Server (as opposed to the WAGO OPC UA Server / e!COCKPIT-based firmware) does not support the GDS certificate-push mechanism ([WAGO community, "OPC UA Certificates"](https://www.wago.community/t/opc-ua-certificates/1614/6)).
- A community user reported getting a "Bad" certificate error using this *exact* approach - an OpenSSL-generated certificate converted to DER - even after explicitly trusting it in UaExpert ([WAGO community, "Tech Note: 3S Runtime with OPC UA Server", post #9](https://www.wago.community/t/tech-note-3s-runtime-with-opc-ua-server/305/9)).
- OPC UA servers validate that the certificate's `SubjectAltName` includes a URI matching the server's `ApplicationUri` ([WAGO community, "PFC100 OPC UA - CA Certificate handling"](https://www.wago.community/t/pfc100-opc-ua-ca-certificate-handling/816/6)). A Tailscale/Let's Encrypt certificate only ever carries a DNS SAN, never a URI SAN - this isn't fixable by changing the file format or location, it's a different kind of certificate than what OPC UA expects.
- CODESYS may regenerate its own self-signed identity certificate on runtime restart regardless of what other files are present in the PKI directory, so it's unclear whether a dropped-in file would even be picked up.
- Live-tested on a PFC300 with a real, running OPC UA server (confirmed reachable and browsable via UaExpert on `opc.tcp://<host>:4840`): the server could not establish *any* Sign/Encrypt session using its own pre-existing default certificate (`ApplicationUri` reported empty, `BadServiceUnsupported` returned on session creation) - a problem that exists independently of anything this script does, and that would need to be resolved first before this script's approach could even be meaningfully tested.

#### Bugs found and fixed (independent of the OPC UA question above)

Same lighttpd-related fixes as `update_tailscale_certificates.sh` (wrong symlink target, `mv` under `set -e`, openssl stdout leak, unconditional reload), plus:

- **DER conversion**: the original did `cp -f` from the PEM-encoded `.crt`/`.key` straight to `.der`-named files - that changes the filename, not the encoding. A file full of `-----BEGIN CERTIFICATE-----` text named `.der` is not valid DER and fails to parse as one (verified locally: `openssl x509 -inform DER` rejects it). Fixed with proper `openssl x509 -outform DER` / `openssl pkey -outform DER` conversion.
- **Wrong restart command**: `systemctl restart codesys.service` - there is no such systemd unit on WAGO PTXdist controllers (confirmed on a real PFC300; the runtime is managed by `/etc/init.d/runtime`, an init.d script implementing only `start`/`stop`, no `restart`). This silently no-op'd every time. Fixed to call `stop` then `start` explicitly. Note this genuinely stops the running PLC control program for several seconds (graceful stop, then SIGKILL after a 10s timeout) - not a lightweight service bounce.
- **Unconditional OPC UA update and runtime restart**: previously rewrote the OPC UA certificate files and restarted the CODESYS runtime (stopping live control logic) on every single run, even when nothing had changed. Now gated behind the same "did the certificate actually change" check as the lighttpd half.

Treat this script as a documented starting point for OPC UA certificate provisioning, not a working solution, until someone actually verifies an OPC UA client can connect using the resulting certificate on a device where secured OPC UA connections are already confirmed to work at all.
