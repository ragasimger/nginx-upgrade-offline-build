# nginx upgrade - step-by-step guide (UAT, then PROD)

Production has **no internet**. Everything is built once on a machine that has Docker + internet (UAT / build
machine), rehearsed, and then the resulting archive is carried to production.

| Where | What happens |
|---|---|
| **PROD** (read-only) | Step 1 - collect the package state |
| **UAT / build machine** (Docker + internet) | Steps 2-5 - build, test in containers, rehearse |
| **PROD** | Steps 6-10 - upload, verify, dry-run, upgrade, confirm |

Commands are marked `[UAT]` or `[PROD]`. Run PROD commands as root. Never skip the rehearsal.

---

## Phase A - prepare

### Step 1 `[PROD]` Collect what is installed (read-only, changes nothing)
```bash
bash installer/collect-prod-state.sh /tmp/ntag-dpkg-status      # script is in this repo; copy it to prod first
cat /etc/os-release | grep -E 'PRETTY|VERSION_ID'              # note the Ubuntu release, e.g. 24.04
dpkg-query -W 'nginx' 'nginx-*' 'libnginx-mod-*'                # note installed nginx packages + versions
sudo nginx -T > /tmp/prod-nginx-T.txt                           # full effective config (for the rehearsal)
```
Copy `/tmp/ntag-dpkg-status` to the UAT machine (repo root). It contains package names/versions only.

**Stop and read the list:** if `libnginx-mod-*` packages (Ubuntu dynamic modules) are installed, the installer will
refuse the upgrade (only `nginx`/`nginx-common` may be removed). Resolve that first.

### Step 2 `[UAT]` Get the repo and set the health-check URLs
```bash
git clone git@github.com:ragasimger/nginx-upgrade-offline-build.git && cd nginx-upgrade-offline-build
# put the prod state file next to build-bundle.sh:  ./ntag-dpkg-status
```
Edit `config/verify-urls.txt` with your real application endpoints (checked before and after the upgrade):
```
https://app.example.com/health 200 127.0.0.1
```
Without URLs the report says `Application Checks: SKIPPED` - the app is then **not** verified.

---

## Phase B - build and rehearse on UAT

### Step 3 `[UAT]` Build the bundle
Works on any machine with Docker (Mac, Linux; builds the amd64 bundle even on Apple Silicon, just slower).
```bash
./build-bundle.sh --ubuntu 24.04 --prod-state ./ntag-dpkg-status            # newest stable nginx
./build-bundle.sh --ubuntu 24.04 --prod-state ./ntag-dpkg-status --nginx 1.30.8   # or pin a version
```
Output: `output/nginx-<ver>-ubuntu24.04-amd64.tar.gz` and `.sha256`.
**Write the printed SHA-256 down somewhere other than next to the file** (chat, ticket). You compare it on PROD.

Use the Ubuntu release you noted in step 1. The build stops with a clear message if anything is unsafe
(bad signature, unrelated package changes, missing rollback package).

### Step 4 `[UAT]` Automated tests in throw-away containers (no host changes)
```bash
bash tests/test-bundle-in-container.sh output/nginx-<ver>-ubuntu24.04-amd64.tar.gz           # real upgrade + rollback
bash tests/test-failure-modes-in-container.sh output/nginx-<ver>-ubuntu24.04-amd64.tar.gz    # failures at every stage
```
Expected: `CONTAINER TEST PASSED` and `RESULT: N passed, 0 failed`.

> `tests/e2e-sandbox.sh` **deletes `/etc/nginx`** and purges nginx. Run it only inside a container or disposable VM
> (it saves a copy of `/etc/nginx` first, but do not run it on a server you care about).

### Step 5 `[UAT]` Rehearse with your REAL config (most important test)
Goal: prove your configuration is valid on the new nginx version, and that rollback works with it.

*Option 1 - UAT server that runs the same nginx/Ubuntu (preferred):* repeat steps 7-10 below on UAT exactly as on PROD,
then run `rollback.sh` once and confirm the old version and config return. Then upgrade again.

*Option 2 - container with a copy of prod config:*
```bash
mkdir -p rehearsal && scp -r prod:/etc/nginx rehearsal/nginx          # plus any cert paths listed in prod-nginx-T.txt
docker run --rm -it --platform linux/amd64 \
  -v "$PWD/output/nginx-<ver>-ubuntu24.04-amd64.tar.gz:/in/bundle.tar.gz:ro" \
  -v "$PWD/rehearsal/nginx:/rehearsal-nginx:ro" ubuntu:24.04 bash
# inside the container:
apt-get update && apt-get install -y gpg gpgv curl openssl iproute2 procps
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d && chmod +x /usr/sbin/policy-rc.d   # do not start services
tar -xzf /in/bundle.tar.gz -C /opt && cd /opt/nginx-* && . metadata/build.env
apt-get install -y nginx="$OLD_NGINX_VERSION" nginx-common="$OLD_NGINX_VERSION"   # the exact version prod runs
rm -rf /etc/nginx && cp -a /rehearsal-nginx /etc/nginx          # certs/keys must exist at the paths the config uses
nginx -t                                                         # must pass on the OLD version first
printf '#!/bin/bash\ncase "$1" in is-active) exit 3;; is-enabled) echo enabled;; show) echo 0;; *) exit 0;; esac\n' > /usr/local/bin/systemctl && chmod +x /usr/local/bin/systemctl
bash scripts/install.sh --yes --skip-verify && nginx -t         # config must be valid on the NEW version
bash scripts/rollback.sh --yes && nginx -t                      # and rollback must work
```
**Go/no-go:** `nginx -t` passes before, after the upgrade and after rollback. If a directive is rejected by the new
version, fix it in the config (or choose another version) *before* going to production.

Then transfer to PROD: `output/nginx-<ver>-ubuntu24.04-amd64.tar.gz` (scp/USB/your artefact store).

---

## Phase C - production

### Step 6 `[PROD]` Pre-checks (before the maintenance window)
```bash
sha256sum /opt/nginx-<ver>-ubuntu24.04-amd64.tar.gz       # must equal the value you recorded in step 3
dpkg --audit                                              # must print nothing
pgrep -a -x 'apt|apt-get|dpkg|unattended-upgr'            # must print nothing (wait/stop unattended-upgrades)
sudo nginx -t                                             # current config must be valid
df -h /var /usr /etc                                      # free space
```
Take your normal **VM snapshot / backup**. Use a second disk or mount for the extra backup copy (step 8).
Work inside `tmux` or `screen` so a dropped SSH session cannot matter. Keep a second SSH session open.

### Step 7 `[PROD]` Extract and dry-run (changes nothing)
```bash
cd /opt && umask 022 && tar -xzf nginx-<ver>-ubuntu24.04-amd64.tar.gz && cd nginx-<ver>-ubuntu24.04
bash scripts/install.sh --dry-run
```
Expected: `PREFLIGHT PASSED`, transaction shows only `UPGRADE nginx` and `REMOVE nginx-common`, then
`DRY RUN COMPLETE`. Any `FAIL` stops here - fix it, do not continue.

### Step 8 `[PROD]` Upgrade (maintenance window)
```bash
bash scripts/install.sh --backup-copy-to /mnt/other-disk/nginx-backups
```
Type `YES` when asked. nginx restarts briefly. What it does: preflight, backup (config, certs/keys outside
`/etc/nginx`, exact old `.deb`s, recovery scripts), upgrade only nginx, verify config files are unchanged, restart,
TLS and application checks.

If **anything** fails after changes began, it restores the previous version **and** config automatically and prints
where the backup is. Do not run other apt commands meanwhile.

### Step 9 `[PROD]` Confirm
Expected ending:
```
Nginx Upgrade: SUCCESS
Previous Version: 1.24.0   Installed Version: 1.30.8
Configuration: VALID   Service: ACTIVE   TLS Checks: PASSED   Application Checks: PASSED
Rollback Backup: AVAILABLE (/var/backups/nginx-upgrade/<timestamp>)
```
```bash
nginx -v && nginx -t && systemctl status nginx --no-pager
curl -skI https://<your-site>/ | head -1                  # plus your own smoke tests
tail -n 50 /var/log/nginx/error.log
```
Keep `/var/backups/nginx-upgrade/<timestamp>` and `/var/log/nginx-upgrade/` until you are satisfied (days, not minutes).

### Step 10 `[PROD]` Recovery (only if needed, any time later)
| Situation | Command |
|---|---|
| Upgrade failed, automatic restore ran | nothing to do - check `Nginx Rollback: SUCCESS` in the output |
| Upgrade worked but you want the old version back | `bash scripts/rollback.sh` (latest backup) |
| Only the config is damaged | `bash scripts/rollback.sh --config-only` |
| Pick a specific backup | `bash scripts/rollback.sh --list` then `bash scripts/rollback.sh /var/backups/nginx-upgrade/<ts>` |
| Bundle directory is gone | `bash /var/backups/nginx-upgrade/<ts>/scripts/rollback.sh /var/backups/nginx-upgrade/<ts>` |
| Scripts unusable | follow `/var/backups/nginx-upgrade/<ts>/RESTORE.txt` (plain `tar`/`dpkg -i`, no scripts) |
| Install was killed half-way (power loss, `kill -9`) | `install.sh` refuses to run again until you roll back: `bash scripts/rollback.sh` |

The broken tree is never deleted: it is kept at `/etc/nginx.upgrade-failed-<timestamp>`. Delete it only when no
longer needed.

---

## What the installer does when things are missing

| Situation on the server | Behaviour |
|---|---|
| nginx installed, `/etc/nginx/nginx.conf` present | **Upgrade.** Existing config preserved byte-for-byte; package-added files quarantined. |
| nginx installed, `/etc/nginx` or `nginx.conf` missing | **Install proceeds.** Package default config is created; any other existing files are kept. |
| nginx not installed, no `/etc/nginx` | **Fresh install.** Rollback removes nginx again (nothing was there before). |
| nginx not installed, config exists in `/etc/nginx` | **Install proceeds**, existing config kept; rollback restores it and removes nginx. |
| nginx was stopped before the upgrade | Not required to be running afterwards (no false failure). |
| systemd not running (e.g. plain Docker) | Service steps skipped; service state judged from the nginx process; report says `(SYSTEMD NOT RUNNING)`. |

In every case the current `/etc/nginx` is moved to `/etc/nginx.upgrade-failed-<ts>` on rollback, never deleted.

---

## Quick reference

```
[PROD] collect state        bash installer/collect-prod-state.sh
[UAT]  build                ./build-bundle.sh --ubuntu 24.04 --prod-state ./ntag-dpkg-status
[UAT]  test                 bash tests/test-bundle-in-container.sh <archive>
                            bash tests/test-failure-modes-in-container.sh <archive>
[UAT]  rehearse             real config on UAT server or container (step 5)
[PROD] verify + extract     sha256sum <archive> ; tar -xzf <archive> ; cd nginx-*
[PROD] dry-run              bash scripts/install.sh --dry-run
[PROD] upgrade              bash scripts/install.sh --backup-copy-to <other disk>
[PROD] rollback             bash scripts/rollback.sh [--config-only] [BACKUP_DIR]
```

Stop conditions - do **not** proceed if: the SHA-256 differs, preflight shows any `FAIL`, `libnginx-mod-*` packages
exist, the rehearsal `nginx -t` fails, or the UAT rollback test did not restore the old version.

Not covered by the tests: real systemd behaviour and your live traffic. Hence the rehearsal on UAT, the snapshot, and
the maintenance window.
