# Install Tailscale

Script for automatically finding and installing the right Tailscale package for the current system, and safely updating it later.
It detects the platform, architecture and distro, installs Tailscale with the method that fits, and updates an existing installation when a newer version is available.

Start with a read-only overview of the machine:

```sh
/bin/sh ./InstallTailscale.sh --check
```

| Machine | Detected by | Method |
|---|---|---|
| WAGO PLC (PFC, CC100, Touch Panel) | ARM CPU and `/etc/config-tools` or `/usr/bin/codesys3` | Static binaries in `/home` |
| WAGO Edge Computer | Handled as ordinary Debian | Tailscale's apt repository |
| amd64 Debian, Ubuntu and derivatives | `ID` or `ID_LIKE` in `/etc/os-release` | Tailscale's apt repository |
| Other amd64 distros | | Official distro commands, after confirmation |
| Other arm, arm64 and 386 machines | | Static binaries in `/usr` |

An existing static installation keeps its method, so the script never mixes it with the apt package.

## WAGO PLCs (PFC, CC100, Touch Panel)

**Use the defaults - they keep Tailscale off the small root filesystem.**

In December 2026 a WAGO PFC100 G2 hung completely: the CODESYS KBus watchdog tripped and WBM, SSH and OPC UA stopped responding until the power was cycled. The cause was a full root filesystem (`/` is only 274 MB). Tailscale had put 70 MB of binaries in `/usr` and 28 MB of `tailscaled.log*.txt` in `/var/lib/tailscale`. With no space left, tailscaled could not rewrite `/etc/resolv.conf` and left it missing, so DNS stopped working as well.

The script detects WAGO PLCs automatically (ARM CPU and `/etc/config-tools` or `/usr/bin/codesys3`) and then by default:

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

The standalone health check reads the local daemon without installing software, changing firewall rules, restarting services or replacing the installer log. It also warns if Tailscale SSH (`RunSSH`) is on or cannot be read. Exit code `0` means no warnings, `3` means there were warnings and `1` means the status check failed.

### PFC300 field test · 27 December 2026

The controller ran PTXdist 2024.12.0 on ARM64 with WAGO kernel `6.6.151-rt78-w05.17.02` and Tailscale 1.106.6.

- The first `--no-restart` run backed up and updated the init script. The second run left it unchanged. Both confirmed the autostart link.
- A manual `/etc/init.d/tailscale restart` preserved the login. The new daemon used `/home/tailscale-state` on the separate `/home` filesystem.
- `--check-health` reported the CONNMARK warning even with a direct connection. The kernel configuration showed both `CONFIG_NETFILTER_XT_CONNMARK` and `CONFIG_NF_CONNTRACK_MARK` disabled. The installer left the firewall configuration alone.

Tailscale was already current, so this test did not exercise archive verification, binary replacement or startup after a controller reboot.

## Features

- **Version-aware updates.** Compares the installed version with the latest available one and only updates when needed. When the version is already current, it still checks the init script and, on WAGO, moves an installation on the root filesystem to `/home`.
- **Install paths.** See the table at the top. Explicit `--inplace` or `--install-to-home` selects static binaries on amd64 too. Use the same mode on subsequent runs.
- **apt repository on Debian and Ubuntu.** The script downloads `<codename>.noarmor.gpg` to `/usr/share/keyrings/tailscale-archive-keyring.gpg` and `<codename>.tailscale-keyring.list` to `/etc/apt/sources.list.d/tailscale.list`, checks both before putting them in place, and runs `apt-get install tailscale`. It runs without prompts, keeps local configuration files and does not let `needrestart` restart other services. apt verifies the package signature. The package itself starts or restarts tailscaled.
- **Tailscale SSH is never used.** Every login passes `--ssh=false`, and the script runs `tailscale set --ssh=false` on a node that is logged in. Make sure ordinary SSH works before running it on a node reached through Tailscale SSH.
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
| `--install-to-home [DIR]` | Install the binaries in DIR (default `/home/tailscale-bin`) and symlink them from `/usr`. State and logs go to the state directory. **Default on WAGO PLCs.** |
| `--inplace` | Install into `/usr/sbin` and `/usr/bin`, also on WAGO. Refused if it leaves less than 50 MB / 20 % free. |
| `--state-dir DIR` | Dedicated, absolute state and log directory in home mode (default `/home/tailscale-state`). The installer sets mode 0700. |
| `--yes`, `-y` | Approve updates and a detached restart when needed. Equivalent to `TS_YES=1`. Never starts an interactive login. |
| `--non-interactive` | Never read stdin. Without `--yes`, an available update requires approval and exits with an error. Restarts are deferred. |
| `--no-restart` | Leave the current service running or stopped. Defer login, DNS and SSH changes. Static installs only, because the apt package always restarts tailscaled. |
| `--hostname NAME` | Tailscale machine name. Also applied if the node is already logged in. |
| `--advertise-tags TAGS` | Tags to request at login, for example `tag:a,tag:b`. A node that is already logged in keeps its tags; change them in the admin console. |
| `--auth-key-file FILE` | Log in with the auth key in FILE, also unattended. Takes precedence over `TS_AUTHKEY`. |
| `--check` | Show what was detected (PLC/Edge/Debian), the install method, free space on `/`, where `/home` is mounted, the installed version and `RunSSH`. Changes nothing and does not need root, although `RunSSH` may do. Use this option by itself. |
| `--check-health` | Run the standalone health check. Use this option by itself. |
| `--no-accept-dns` | Do not let Tailscale manage `/etc/resolv.conf` (MagicDNS); leave DNS to the system (WBM on WAGO). |
| `--no-logs` | Pass `--no-logs-no-support` to tailscaled. Only if your tailnet does not require logging - otherwise the node connects and is stopped a second later. |
| `-h`, `--help` | Show the help text. |

Run as root. Unattended installs work on WAGO PLCs, Debian and Ubuntu. On other amd64 distros, explicitly select the static install mode: the installer requires interactive approval for distro shell commands. Use absolute paths without spaces or shell metacharacters for custom directories.

```sh
/bin/sh ./InstallTailscale.sh                           # auto-detect
/bin/sh ./InstallTailscale.sh --yes --no-restart        # WAGO maintenance window
/bin/sh ./InstallTailscale.sh --yes --install-to-home   # unattended static install
/bin/sh ./InstallTailscale.sh --install-to-home /home/ts  # custom binary directory
/bin/sh ./InstallTailscale.sh --no-accept-dns             # keep DNS from WBM
```

### Unattended login

```sh
/bin/sh ./InstallTailscale.sh --yes --hostname plc-01 --advertise-tags tag:a,tag:b --auth-key-file /root/ts.key
```

The key is read from the file or from the `TS_AUTHKEY` environment variable. It is never accepted as an argument, because arguments are visible in `ps`. The script removes `TS_AUTHKEY` from the environment of its child processes and hands the key to Tailscale through a temporary file with mode 0600, which it deletes after the login. Delete your own key file afterwards. The key and the tags are only used when the node is logged out.

Without an auth key, an unattended install does not log in. Check `tailscale status` and run `tailscale up --ssh=false` separately, with `--accept-dns=false` to keep the system DNS. An unattended install never reconnects a node that was stopped with `tailscale down`. After `--no-restart`, restart with `/etc/init.d/tailscale restart` or `systemctl restart tailscaled` when safe. A restart can disconnect SSH over Tailscale.

## Dependencies

- BusyBox `ash` as `/bin/sh` and common applets including `mktemp`, `cmp`, `pidof`, `sort` and `cut`
- `apt-get` and `dpkg-query` on Debian and Ubuntu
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
| `detectWago`, `applyWagoDefaults` | Detect a WAGO PLC and apply the WAGO defaults unless overridden. |
| `installMethod` | Chooses static binaries, the apt repository or distro commands. |
| `checkSystem` | Prints the `--check` overview. |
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
| `loadAuthKey`, `loginNode` | Read the auth key and log in with the chosen options. |
| `runSshState`, `enforceSshPolicy` | Read `RunSSH` and switch Tailscale SSH off. |
| `enforceDnsPolicy`, `checkResolver` | Apply the DNS preference via the CLI and warn about a missing resolver configuration. |
| `setupAptRepo`, `installFromAptRepo` | Configure Tailscale's apt repository and install or update the package. |
| `Install_From_Tailscale_Script` | Looks up and runs Tailscale's official install commands on other amd64 distros, after confirmation. |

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

Run `busybox ash tests/busybox.sh` from the repository root. The suite uses temporary files, a local test archive, OpenSSL-generated test certificates and simulated services. It requires BusyBox and OpenSSL on the test host. It runs without root or network access.

## Known issues

- A WAGO Edge Computer where an earlier version of this script installed static binaries in `/home` keeps that installation. `--check` shows the method in use.
- If no filesystem has room for a safe install, the script stops with a clear error and changes nothing.
- The generated init script requires `pidof` and `kill -0`. BusyBox applets vary by firmware.
- **Do not use `--no-logs-no-support` on a tailnet that requires logging.** `tailscale up` returns without an error, the node reaches *Running* and is switched to *Stopped* a second later (`tailscale status`: "Tailscale is stopped"). `tailscale login` shows the real cause: "tailnet requires logging to be enabled". Earlier versions of this script set the flag on WAGO by default.
- A copied state was not always accepted after moving to `/home`: on one PFC100 the node came up logged out and had to be logged in again.

# update_tailscale_certificates.sh

This BusyBox `/bin/sh` script maintains the HTTPS certificate for the WAGO lighttpd management interface. It uses the local node's `Self.DNSName` from `tailscale status --json` and requires a running Tailscale session. It never chooses a peer by hostname.

## Before the first update

Save the script as `/usr/local/bin/update_tailscale_certificates.sh`. Run the checks as root. Both checks leave files, logs and services unchanged.

```sh
/bin/sh /usr/local/bin/update_tailscale_certificates.sh --check-name
/bin/sh /usr/local/bin/update_tailscale_certificates.sh --check
```

| Command | Checks |
|---|---|
| `--check-name` | Reads and validates the local Tailscale DNS name. |
| `--check` | Checks the certificate dates, DNS name, server purpose, key, combined PEM, links and the SHA256 fingerprint served over HTTPS. Prints the expiry date and fingerprint for a valid pair. |
| No arguments | Imports, repairs or renews the deployment as needed, then checks the certificate served by lighttpd. |

For `--check`, exit code `0` means the deployment passed, `3` means renewal is due within seven days, `1` indicates a missing, invalid or inconsistent deployment or a failed probe, and `2` indicates incorrect arguments. A first installation with no exported certificate will therefore return `1` before setup. The local certificate is the reference for the HTTPS comparison. Public CA trust is outside this check.

The default TLS endpoint is `127.0.0.1:443`. The script sends the Tailscale DNS name as SNI. If WBM listens on a different address or port, set `TS_HTTPS_ADDR` to the appropriate local `host:port` for checks, updates and cron. A failed HTTPS check after a change triggers recovery.

The controller needs OpenSSL with `x509`, `pkey`, `verify` and `s_client`, BusyBox tools including `timeout`, `cmp`, `mktemp` and `mv -T`, and a Tailscale CLI supporting [cert --min-validity](https://tailscale.com/docs/reference/tailscale-cli). The script uses `jq` when available and otherwise parses the indented CLI output with `awk`.

## Deployment and recovery

- The script reads the running daemon's `--statedir=` option. It falls back to `/home/tailscale-state` when present, then `/var/lib/tailscale`. Set `TS_STATE_DIR` to override this with an existing absolute directory.
- On a default WAGO installation, the web files live in `/home/tailscale-state/lighttpd/`. The first run can reuse a valid matching pair from `/var/lib/tailscale/certs` or the state directory's `certs` cache. It leaves the originals in place.
- A missing or mismatched key, invalid certificate or remaining lifetime of seven days or less triggers a new request with `--min-validity=168h`. OpenSSL checks the staged pair before it can become active.
- The script publishes the certificate, private key and combined PEM together by atomically switching the `current` link. It keeps one prior managed set as `previous`. It repairs the links in `/etc/certificates` and `/etc/certificates/keys`. A pre-existing regular `custom-cert.pem` is backed up in the private web directory.
- WAGO rebuilds `/etc/lighttpd/https-cert.pem` from `/etc/lighttpd/custom-cert.pem` on startup. The script updates the latter and reloads lighttpd only when the deployment or web link changes. If reload fails it tries a restart. This can briefly interrupt WBM access.
- If activation or the subsequent HTTPS check fails, the script restores the previous files and links, attempts to reload them, and exits with an error. If recovery fails, it retains the snapshots in `/var/run/tailscale-cert-update.lock` and blocks further updates. Inspect the log, running processes and snapshots before removing a stale lock. The snapshots are on volatile storage.

## Daily renewal check

Run the first update during a maintenance window and verify the result.

```sh
/bin/sh /usr/local/bin/update_tailscale_certificates.sh
/bin/sh /usr/local/bin/update_tailscale_certificates.sh --check
```

Use the following root crontab entry for daily checks at 05:00.

```cron
0 5 * * * /bin/sh /usr/local/bin/update_tailscale_certificates.sh
```

The script resets `/var/log/tailscale_cert_update.log` when it reaches 64 KiB. Avoid redirecting cron output to the same file.

```sh
tail -n 20 /var/log/tailscale_cert_update.log
```

## Certificate migration on a WAGO PFC300

On 27 December 2026, the updater migrated an existing certificate on the controller described above. The SHA256 fingerprint stayed the same throughout the migration.

| Step | Observed result |
|---|---|
| Before migration | `--check-name` found the local node. `--check` confirmed that the legacy certificate, key, links and live HTTPS certificate matched. |
| Deployment | The updater reused the existing pair and switched `/home/tailscale-state/lighttpd/current` to the new set. The directory had mode `0700` and the three files had mode `0600`. |
| Web server | WAGO's reload stopped and started lighttpd. The HTTPS probe at `127.0.0.1:443` verified the expected certificate through the `https-cert.pem` → `custom-cert.pem` → `current` link chain. |
| Repeat run | Both `--check` and the next ordinary run returned `0`. The ordinary run verified HTTPS without requesting another certificate or reloading lighttpd. |

After the first migration, only `current` is expected. The updater creates `previous` when it replaces a managed set. The legacy files remain in place.

**Firmware warning.** During reload, lighttpd 1.4.85+wago1 warned that its OpenSSL library had reached end of life. `openssl version -a` reported OpenSSL 3.6.5. The HTTPS check passed. Review [OpenSSL's support notice](https://openssl-library.org/post/2026-11-01-eol34-36/) and [WAGO's security advisories](https://www.wago.com/global/products/automation-technology/psirt) separately when planning firmware maintenance.

Renewal near expiry and rollback after a failed deployment were tested locally with BusyBox, test certificates and a simulated lighttpd service. Both still need verification on the controller.

---

# update_tailscale_certificates_and_opcua.sh

**Status: experimental / unverified - do not deploy via cron as-is.** This separate script uses older certificate handling to push the Tailscale certificate into the CODESYS OPC UA server's PKI store (`/home/codesys_root/.pki/own/{cert,key}`), converted to DER, and restarts the CODESYS runtime. It does not include the deployment and rollback checks in the standalone lighttpd updater. **The OPC UA half is not confirmed to work, and the available evidence suggests it likely doesn't**, at least not without further work:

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
