# Nginx offline upgrade (Ubuntu 26.04 → nginx 1.30.8 stable)

Builds a portable archive on the internet-connected UAT host (Docker, Ubuntu 26.04 image) and
installs it on the offline production host with automatic backup, safety checks, verification and rollback.
Implements the approved plan: official **nginx.org stable** `.deb` packages only, no compiled binaries.

## Workflow (one bundle per production server; UAT's own OS is irrelevant)

UAT only needs Docker + internet. The bundle is built inside an `ubuntu:<release>` container that
matches the **production server's** release, so each server with a different Ubuntu gets its own bundle.

**0. On each production server (read-only):** capture its package state
```
bash installer/collect-prod-state.sh /tmp/dpkg-status     # prints OS + installed nginx versions
```
Copy `dpkg-status` to UAT. From it the builder resolves dependencies against that server's real packages
and auto-detects the exact installed nginx builds to keep for rollback — no versions to type.

**1. Build on UAT, one command per server**
```
./build-bundle.sh --ubuntu 26.04 --prod-state ./ntagapp-dpkg-status
./build-bundle.sh --ubuntu 24.04 --prod-state ./other-dpkg-status --nginx 1.30.8
# -> output/nginx-1.30.8-ubuntu26.04-amd64.tar.gz (+ .sha256), output/nginx-1.30.8-ubuntu24.04-amd64.tar.gz ...
```
Options: `--ubuntu` (required, the server's release) · `--prod-state` (recommended) · `--nginx` (`latest` or a version) ·
`--old-version` (only if you skip `--prod-state`) · `--arch amd64|arm64`. Full list of build, install and rollback options:
see **UPGRADE-GUIDE.md** (step-by-step UAT/PROD procedure + options reference). Put your middleware URLs in
`config/verify-urls.txt` first. Record the printed SHA-256 through a channel separate from the file.
If nginx.org does not publish that release/version, the build stops with a clear message.

**2. (Milestone M6) test the real bundle** in a throw-away container of the same release:
```
bash tests/test-bundle-in-container.sh output/nginx-1.30.8-ubuntu26.04-amd64.tar.gz
```

**3. Upload to production, extract, install** (maintenance window; as root)
```
scp output/nginx-1.30.8-ubuntu26.04-amd64.tar.gz root@ntagapp:/opt/
cd /opt && sha256sum nginx-1.30.8-ubuntu26.04-amd64.tar.gz     # compare with the recorded value
tar -xzf nginx-1.30.8-ubuntu26.04-amd64.tar.gz && cd nginx-1.30.8-ubuntu26.04
bash scripts/install.sh --dry-run      # preflight + simulated transaction, changes nothing
bash scripts/install.sh                # asks you to type YES  (--yes to skip; failure after changes began => previous version AND config restored automatically, --no-auto-rollback to disable; --backup-copy-to DIR keeps a second verified copy)
```
The installer refuses a bundle built for a different Ubuntu release or architecture. Existing configs,
certificates and keys are preserved (see below). Expected ending:
```
Nginx Upgrade: SUCCESS / Previous Version: 1.28.3 / Installed Version: 1.30.8
Configuration: VALID / Service: ACTIVE / TLS Checks: PASSED / Application Checks: PASSED
Rollback Backup: AVAILABLE (/var/backups/nginx-upgrade/<timestamp>)
```
`Application Checks: SKIPPED` means no URLs were configured — AC-09 is then **not** verified.

**Rollback / recovery** (every backup in `/var/backups/nginx-upgrade/<ts>/` also holds its own `scripts/rollback.sh` and a `RESTORE.txt` with manual steps):
* `bash scripts/rollback.sh [BACKUP_DIR]` - previous packages + config (latest backup by default); `--list` shows backups and their status.
* `bash scripts/rollback.sh --config-only [BACKUP_DIR]` - only `/etc/nginx`, certs/keys outside it, systemd/logrotate files.
* The config is restored even when the package step fails; the current tree is moved to `/etc/nginx.upgrade-failed-<ts>`, never deleted.
* Backup contains: `nginx-config.tar.gz`, plain `config-tree/`, `external-files.tar.gz` (certs/keys outside `/etc/nginx`, symlinks dereferenced), exact old `.deb`s.
* A run killed half-way (power loss, SIGKILL) leaves `STATUS=IN-PROGRESS`; preflight and install then refuse to continue until you roll back.
* Tested in a disposable container: `bash tests/test-failure-modes-in-container.sh output/<bundle>.tar.gz`.

Supported targets: whatever nginx.org publishes for amd64 (22.04, 24.04, 26.04 at the time of writing). Without the
wrapper: `TARGET_UBUNTU=24.04 docker compose build && TARGET_UBUNTU=24.04 docker compose run --rm builder`.

## What protects production

| Concern | How it is handled |
|---|---|
| Authenticity | Follows nginx.org's documented procedure: the downloaded key file must contain the published anchor fingerprint `573BFD6B…BF62` (hard-coded in `installer/lib.sh`). nginx notes the file also holds the *other* keys that sign packages (the repo is currently signed by key `…2FD21310B49F6B46`), so by default all keys in the file form the keyring and the build log lists each one. For strict, repeatable builds set `NGINX_SIGNER_FPRS` (full fingerprint of the signer, verified by you) in `config/nginx-repository.conf`. Where a repo's signed Release lists only compressed indexes (nginx.org), the signed `.gz` is shipped too and proven offline (signature → compressed hash → identical decompressed index). Every `.deb` hash is checked against the repository `InRelease`/`Packages` indexes shipped in the bundle, **re-verified on production** (nginx key; Ubuntu debs against production's own `ubuntu-archive-keyring`). `SHA256SUMS` only detects corruption/edits. |
| Wrong OS/arch | The container *is* the target release/amd64; the release is written into the bundle and the installer refuses any other OS. |
| Unrelated upgrades | Install uses **only** the bundled local repo. The simulated transaction is rejected if anything other than `nginx` is upgraded, any package is downgraded, an unexpected package is added, or anything but `nginx*` is removed. Done at build time **and** again on production. |
| Config & certs | Full backup (0700, never overwritten), verified with `tar --diff`; dpkg runs with `--force-confold`; afterwards `/etc/nginx` is compared with the backup — changed/missing files are restored, package-added files are quarantined (`--keep-new-config-files` to keep). Certificate/key content, mode and owner are compared. |
| Rollback | Exact old `.deb`s are bundled (or taken from apt cache) and copied into the backup; preflight fails if they cannot be found. |
| Build container | Not privileged, no Docker socket (build aborts if present), capabilities dropped, no credentials. |
| Idempotence | Re-running the builder yields a fresh archive; re-running the installer on an upgraded host just re-verifies. |

## Acceptance criteria → where checked

AC-01/02 `verify.sh` (version, package version, maintainer) · AC-03 nothing in install path touches the network ·
AC-04 `apt-get check` + `dpkg --audit` · AC-05/06 tree + SSL file comparison · AC-07 `nginx -t` ·
AC-08 service/process checks · AC-09 `verify-urls.txt` before/after · AC-10 TLS protocols + served-certificate fingerprint vs. baseline, hostname match ·
AC-11 backup self-verification · AC-12 `rollback.sh` (+ tested, see below).

## Test status — read this

Run and **passing** in this project's sandbox: `tests/unit.sh` (24 checks: signature chain incl. tamper/untrusted-key/multi-key/compressed-only-Release cases, transaction policy) and
`tests/builder-verify-sandbox.sh` (7 checks of the build-time safety gate: modified package, unsafe upgrade, forged signature) and `tests/e2e-sandbox.sh` (30 checks of the real installer/rollback scripts against fake packages: tampered bundle refused, dry-run, upgrade, config/key/permission preservation, idempotence, rollback, unsafe dependency upgrade refused, broken config refused).

**Not run yet** (needs your UAT, no Docker/internet here): the Docker builder against the live nginx.org repo (for any release — 26.04 and the other releases alike), and `tests/test-bundle-in-container.sh`. The real nginx.org package's behaviour
(see assumptions) is therefore unconfirmed until M6 passes — do not skip M6.

## Assumptions to confirm during M6

* The nginx.org `nginx` package conflicts with/replaces Ubuntu's `nginx-common`. If so, the transaction shows `Remv nginx-common` (allowed by policy). If it does not, dpkg may report a file conflict and the installer stops before any change is made.
* nginx.org ships its own `nginx.conf`, `mime.types`, `conf.d/default.conf`, a different `nginx.service` and a `nginx` user. Your `nginx.conf` is kept; `conf.d/default.conf` is quarantined; the **systemd unit file itself is the nginx.org one** (your overrides in `/etc/systemd/system/nginx.service.d` are kept); worker user stays whatever your `nginx.conf` says (`www-data`); `/etc/logrotate.d/nginx` may be replaced by the package's (kept in the backup).
* nginx.org rotates its package-signing key about every two years. A new signer inside the same key file is picked up automatically; if the file ever stops containing the anchor fingerprint the build refuses and you must re-check nginx.org's published fingerprint before changing `NGINX_KEY_FPRS_PINNED`.
* `--prod-state` must come from the server you are building for. The builder compares libc6 with the image and refuses a state file from a different Ubuntu release.
* The old Ubuntu `.deb`s are fetched from the Ubuntu mirror; if the installed build was superseded there, the build warns and production must still have the files in `/var/cache/apt/archives` (otherwise preflight refuses, unless `--allow-no-rollback-debs`).
* Downtime: expect a short restart; schedule a window. After upgrading, consider `apt-mark hold nginx` so a future online `apt upgrade` does not swap packaging back.

## Layout

`build-bundle.sh` · `builder/` (build.sh, download-packages.sh, verify-packages.sh, generate-manifest.sh) · `installer/` (lib.sh, preflight.sh, install.sh, verify.sh, rollback.sh, collect-prod-state.sh) ·
`config/` (nginx-repository.conf, verify-urls.txt, prod-state/) · `tests/` · `output/` · `logs/`
