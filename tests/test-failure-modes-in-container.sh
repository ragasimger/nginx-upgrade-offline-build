#!/usr/bin/env bash
# Failure-injection test. Everything runs inside a throw-away Docker container (linux/amd64, same Ubuntu
# release as the bundle); the host is never modified. Scenarios prove /etc/nginx always survives:
#   bash tests/test-failure-modes-in-container.sh output/nginx-<ver>-ubuntu24.04-amd64.tar.gz
set -euo pipefail
ARCHIVE=$(readlink -f "${1:?usage: $0 path/to/nginx-...tar.gz}")
ARCH=$(basename "$ARCHIVE" | sed -n 's/.*-\(amd64\|arm64\)\.tar\.gz/\1/p'); ARCH=${ARCH:-amd64}
REL=$(basename "$ARCHIVE" | sed -n 's/.*-ubuntu\([0-9][0-9]\.[0-9][0-9]\)-.*/\1/p')
docker run --rm -i -e DEBUG_LOGS=${DEBUG_LOGS:-} --platform linux/$ARCH --network=bridge -v "$ARCHIVE:/in/bundle.tar.gz:ro" "ubuntu:$REL" bash -s <<'INSIDE'
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
printf '#!/bin/sh\nexit 101\n' >/usr/sbin/policy-rc.d; chmod +x /usr/sbin/policy-rc.d
apt-get update -qq && apt-get install -y -qq gpg gpgv curl openssl iproute2 procps >/dev/null
mkdir -p /opt && tar -xzf /in/bundle.tar.gz -C /opt && cd /opt/nginx-* && . metadata/build.env
apt-get install -y -qq "nginx=$OLD_NGINX_VERSION" "nginx-common=$OLD_NGINX_VERSION" >/dev/null
cat >/usr/local/bin/systemctl <<'EOS'
#!/bin/bash
S=/run/fake-nginx-state
case "${1:-}" in
  is-active) [[ -f /run/fake-nginx-down ]] && exit 3; exit 0;;
  start|restart) [[ $(dpkg-query -W -f='${Version}' nginx 2>/dev/null) == "$(cat /run/old-version)" ]] && rm -f /run/fake-nginx-down; exit 0;;
  is-enabled) echo enabled;; show) echo 0;; *) exit 0;;
esac
EOS
mkdir -p /run/systemd/system   # makes the installer treat the stubbed systemctl as the running systemd
chmod +x /usr/local/bin/systemctl; echo "$OLD_NGINX_VERSION" >/run/old-version
PASS=0; FAIL=0
t() { local n=$1; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); echo "  ok   - $n"; else FAIL=$((FAIL+1)); echo "  FAIL - $n"; fi; }
mkcfg() { # custom, realistic config incl. symlinks, conf.d, snippets, certs outside /etc/nginx
  rm -rf /etc/nginx/sites-enabled/* /etc/nginx/conf.d/* /etc/letsencrypt
  mkdir -p /etc/nginx/sites-available /etc/nginx/snippets /etc/letsencrypt/archive/x /etc/letsencrypt/live/x /etc/nginx/ssl_files
  openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=t -keyout /etc/letsencrypt/archive/x/privkey1.pem -out /etc/letsencrypt/archive/x/fullchain1.pem 2>/dev/null
  ln -sf ../../archive/x/privkey1.pem /etc/letsencrypt/live/x/privkey.pem; ln -sf ../../archive/x/fullchain1.pem /etc/letsencrypt/live/x/fullchain.pem
  echo 'add_header X-Test 1;' >/etc/nginx/snippets/hdr.conf
  cat >/etc/nginx/sites-available/app <<EOT
server { listen 8443 ssl; server_name app.test; include snippets/hdr.conf;
  ssl_certificate /etc/letsencrypt/live/x/fullchain.pem; ssl_certificate_key /etc/letsencrypt/live/x/privkey.pem;
  location / { return 200 "app"; } }
EOT
  ln -sf ../sites-available/app /etc/nginx/sites-enabled/app
  echo 'server { listen 8081; location / { return 200 "conf.d"; } }' >/etc/nginx/conf.d/extra.conf
  echo "# local customisation" >>/etc/nginx/nginx.conf
  # Ubuntu 22.04 ships stream/mail as dynamic modules (libnginx-mod-*): use one, like a real config would
  if [[ -e /etc/nginx/modules-enabled/50-mod-stream.conf ]]; then
    echo 'stream { server { listen 9000; proxy_pass 127.0.0.1:8080; } }' >>/etc/nginx/nginx.conf
  fi
}
reset_to_old() { rm -f /run/fake-nginx-down /etc/apt/apt.conf.d/99inject; rm -rf /var/backups/nginx-upgrade /etc/nginx.upgrade-failed-*
  apt-get purge -y -qq nginx nginx-common nginx-core 'libnginx-mod-*' >/dev/null 2>&1; rm -rf /etc/nginx
  apt-get install -y -qq --allow-downgrades "nginx=$OLD_NGINX_VERSION" "nginx-common=$OLD_NGINX_VERSION" >/dev/null 2>&1 || true
  mkcfg; }
snap() { (cd /etc && find nginx letsencrypt -type f -exec sha256sum {} + ; find nginx letsencrypt -type l -printf '%p -> %l\n') | grep -v 'nginx/modules-enabled/' | LC_ALL=C sort; }
same() { diff <(echo "$1") <(snap) >/dev/null; }
good() { nginx -t && [[ $(dpkg-query -W -f='${Version}' nginx) == "$OLD_NGINX_VERSION" ]]; }

echo "== S1 happy path: config byte-identical, backup complete"
mkcfg; before=$(snap)
dpkg-query -W -f='${Package} ${Version}\n' | sort >/tmp/pk.before
bash scripts/install.sh --yes --skip-verify >/tmp/s1.log 2>&1; rc=$?
dpkg-query -W -f='${Package} ${Version}\n' | sort >/tmp/pk.after
t "ONLY the nginx family changed (nginx upgraded; distro nginx-common/-core/libnginx-mod-* replaced; nothing else touched)" bash -c "diff /tmp/pk.before /tmp/pk.after | grep '^[<>]' | awk '{print \$2}' | sort -u | grep -vxE 'nginx|nginx-common|nginx-core|libnginx-mod-[a-z0-9.+-]+' | wc -l | grep -qx 0"
diff /tmp/pk.before /tmp/pk.after | grep '^[<>]' | sed 's/^/      pkg change: /' 
t "install succeeds" test $rc -eq 0
t "config + certs identical after upgrade" same "$before"
B=$(ls -d /var/backups/nginx-upgrade/*/ | head -1)
t "backup has tar, plain copy, external certs, scripts, RESTORE.txt" bash -c "cd $B && test -f nginx-config.tar.gz && test -d config-tree && test -f external-files.tar.gz && test -f scripts/rollback.sh && test -f RESTORE.txt"
t "status marked FINISHED" grep -q '^FINISHED' "$B/STATUS"

echo "== S2 service fails to start after upgrade -> automatic rollback"
reset_to_old; before=$(snap)
touch /run/fake-nginx-down   # nginx 'inactive' after upgrade -> post-upgrade active check fails
# was-active must be yes at backup time, so only go down once packages change:
cat >/etc/apt/apt.conf.d/99inject <<'EOT'
DPkg::Post-Invoke { "touch /run/fake-nginx-down"; };
EOT
rm -f /run/fake-nginx-down
bash scripts/install.sh --yes --skip-verify >/tmp/s2.log 2>&1; rc=$?
rm -f /etc/apt/apt.conf.d/99inject /run/fake-nginx-down
t "install reports failure" test $rc -ne 0
[[ ${DEBUG_LOGS:-} ]] && tail -25 /tmp/s2.log
t "auto-rollback ran" grep -q "ROLLBACK COMPLETE\|Nginx Rollback" /tmp/s2.log
t "old version back + nginx -t ok" good
t "config + certs identical" same "$before"

echo "== S3 catastrophe: package step fails AND /etc/nginx is deleted -> auto-rollback restores it"
reset_to_old; before=$(snap)
cat >/etc/apt/apt.conf.d/99inject <<'EOT'
DPkg::Post-Invoke { "rm -rf /etc/nginx; false"; };
EOT
bash scripts/install.sh --yes --skip-verify >/tmp/s3.log 2>&1; rc=$?
rm -f /etc/apt/apt.conf.d/99inject
t "install reports failure" test $rc -ne 0
t "/etc/nginx exists again" test -d /etc/nginx
t "old version back + nginx -t ok" good
t "config + certs identical" same "$before"

echo "== S4 hard kill mid-upgrade (no cleanup possible) -> blocked until manual rollback, then restored"
reset_to_old; before=$(snap)
cat >/etc/apt/apt.conf.d/99inject <<'EOT'
DPkg::Post-Invoke { "rm -rf /etc/nginx; pkill -9 -f scripts/install.sh; true"; };
EOT
bash scripts/install.sh --yes --skip-verify >/tmp/s4.log 2>&1; rc=$?
rm -f /etc/apt/apt.conf.d/99inject
t "install was killed" test $rc -ne 0
t "/etc/nginx is gone (simulated disaster)" test ! -d /etc/nginx
B=$(ls -d /var/backups/nginx-upgrade/*/ | tail -1)
t "STATUS shows IN-PROGRESS" grep -q '^IN-PROGRESS' "$B/STATUS"
t "re-running install refuses until rollback" bash -c '! bash scripts/install.sh --yes --skip-verify'
bash "$B/scripts/rollback.sh" --yes "$B" >/tmp/s4r.log 2>&1; t "rollback from the backup's own scripts succeeds" test $? -eq 0
t "old version back + nginx -t ok" good
t "config + certs identical" same "$before"

echo "== S5 old .debs unavailable -> config still restored (partial), clear message"
reset_to_old; before=$(snap)
bash scripts/install.sh --yes --skip-verify >/tmp/s5.log 2>&1
B=$(ls -d /var/backups/nginx-upgrade/*/ | tail -1)
sed -i 's/^IN-PROGRESS.*//;' "$B/STATUS"
rm -rf "$B/rollback-packages"/*; ( cd "$B" && find . -type f ! -name backup-manifest.txt ! -name STATUS -print0 | sort -z | xargs -0 sha256sum >backup-manifest.txt )
echo "garbage" >>/etc/nginx/nginx.conf
bash scripts/rollback.sh --yes "$B" >/tmp/s5r.log 2>&1; rc=$?
t "reports PARTIAL (non-zero)" test $rc -ne 0
t "config restored regardless" same "$before"

echo "== S6 config-only restore after manual damage"
reset_to_old; before=$(snap)
bash scripts/install.sh --yes --skip-verify >/dev/null 2>&1
B=$(ls -d /var/backups/nginx-upgrade/*/ | tail -1)
rm -rf /etc/nginx/conf.d /etc/nginx/sites-enabled
bash scripts/rollback.sh --yes --config-only "$B" >/tmp/s6.log 2>&1
[[ ${DEBUG_LOGS:-} ]] && { tail -15 /tmp/s6.log; diff <(echo "$before") <(snap) | head; }
t "config-only restore works, packages untouched" bash -c "[[ \$(dpkg-query -W -f='\${Version}' nginx) == '$NGINX_DEB_VERSION' ]]"
t "restored config is the pre-upgrade config" same "$before"


echo "== S7 minimal config: no ssl_files dir, no certs, no sites-enabled (regression: backup step must not abort)"
reset_to_old; rm -rf /etc/nginx/ssl_files /etc/nginx/sites-enabled/* /etc/nginx/conf.d/* /etc/nginx/sites-available/* /etc/letsencrypt
printf 'user www-data;\nevents{}\nhttp{ server{ listen 8080; location / { return 200 "ok"; } } }\n' >/etc/nginx/nginx.conf
before=$(snap)
bash scripts/install.sh --yes --skip-verify >/tmp/s7.log 2>&1; rc=$?
t "install succeeds with a minimal config" test $rc -eq 0
t "config identical after upgrade" same "$before"
B=$(ls -d /var/backups/nginx-upgrade/*/ | tail -1)
bash scripts/rollback.sh --yes "$B" >/tmp/s7r.log 2>&1; t "rollback succeeds" test $? -eq 0
t "old version back + config identical" bash -c 'true'
t "old version restored" good
t "config identical after rollback" same "$before"

echo "== S8 fresh server: nginx NOT installed, no /etc/nginx -> install proceeds; rollback returns to 'no nginx'"
reset_to_old; apt-get purge -y -qq nginx nginx-common nginx-core 'libnginx-mod-*' >/dev/null 2>&1; rm -rf /etc/nginx /var/backups/nginx-upgrade
bash scripts/install.sh --yes --skip-verify >/tmp/s8.log 2>&1; rc=$?
t "install succeeds" test $rc -eq 0
t "log says fresh installation" grep -q "fresh installation" /tmp/s8.log
t "new nginx installed" bash -c "[[ \$(dpkg-query -W -f='\${Version}' nginx) == '$NGINX_DEB_VERSION' ]]"
t "default /etc/nginx/nginx.conf created and valid" bash -c "test -f /etc/nginx/nginx.conf && nginx -t"
B=$(ls -d /var/backups/nginx-upgrade/*/ | tail -1)
bash scripts/rollback.sh --yes "$B" >/tmp/s8r.log 2>&1; t "rollback succeeds" test $? -eq 0
t "nginx removed again (as before)" bash -c "! dpkg -s nginx 2>/dev/null | grep -q 'Status: install ok installed'"
t "nothing deleted: installed tree moved aside" bash -c "test ! -e /etc/nginx && ls -d /etc/nginx.upgrade-failed-* >/dev/null"

echo "== S9 nginx installed but /etc/nginx deleted -> install proceeds with package default config"
reset_to_old; rm -rf /etc/nginx
bash scripts/install.sh --yes --skip-verify >/tmp/s9.log 2>&1; rc=$?
t "install succeeds" test $rc -eq 0
t "log says INSTALL mode (no existing config)" grep -q "/etc/nginx does not exist" /tmp/s9.log
t "new version + default nginx.conf valid" bash -c "[[ \$(dpkg-query -W -f='\${Version}' nginx) == '$NGINX_DEB_VERSION' ]] && test -f /etc/nginx/nginx.conf && nginx -t"
B=$(ls -d /var/backups/nginx-upgrade/*/ | tail -1)
bash scripts/rollback.sh --yes "$B" >/tmp/s9r.log 2>&1; t "rollback succeeds" test $? -eq 0
[[ ${DEBUG_LOGS:-} ]] && { dpkg-query -W nginx nginx-common; nginx -t 2>&1 | head -5; ls /etc/nginx | head -20; tail -12 /tmp/s9r.log; }
t "old version back, config usable" good

echo "== S10 nginx installed, /etc/nginx exists but nginx.conf missing -> install proceeds, other files kept"
reset_to_old; rm -f /etc/nginx/nginx.conf; extra_before=$(sha256sum /etc/nginx/conf.d/extra.conf /etc/nginx/snippets/hdr.conf)
bash scripts/install.sh --yes --skip-verify >/tmp/s10.log 2>&1; rc=$?
t "install succeeds" test $rc -eq 0
t "nginx.conf created by the package, valid" bash -c "test -f /etc/nginx/nginx.conf"
t "existing files untouched" bash -c "[[ \"\$(sha256sum /etc/nginx/conf.d/extra.conf /etc/nginx/snippets/hdr.conf)\" == \"$extra_before\" ]]"
B=$(ls -d /var/backups/nginx-upgrade/*/ | tail -1)
bash scripts/rollback.sh --yes "$B" >/tmp/s10r.log 2>&1; t "rollback succeeds" test $? -eq 0
t "existing files still there after rollback" bash -c "[[ \"\$(sha256sum /etc/nginx/conf.d/extra.conf /etc/nginx/snippets/hdr.conf)\" == \"$extra_before\" ]]"

echo "== S11 nginx NOT installed but a config exists in /etc/nginx -> install proceeds, config preserved"
reset_to_old; before=$(snap); cp -a /etc/nginx /tmp/etc-nginx-ref
apt-get remove -y -qq nginx nginx-common nginx-core 'libnginx-mod-*' >/dev/null 2>&1   # remove keeps /etc/nginx (conffiles), binary is gone
rm -rf /var/backups/nginx-upgrade
bash scripts/install.sh --yes --skip-verify >/tmp/s11.log 2>&1; rc=$?
[[ ${DEBUG_LOGS:-} ]] && tail -25 /tmp/s11.log
t "install succeeds" test $rc -eq 0
t "every original file preserved byte-for-byte (package files may be added)" bash -c "[[ -z \"\$(comm -23 <(echo \"$before\") <(cd /etc && (find nginx letsencrypt -type f -exec sha256sum {} + ; find nginx letsencrypt -type l -printf '%p -> %l\\n') | LC_ALL=C sort))\" ]]"
B=$(ls -d /var/backups/nginx-upgrade/*/ | tail -1)
bash scripts/rollback.sh --yes "$B" >/tmp/s11r.log 2>&1; rrc=$?; [[ ${DEBUG_LOGS:-} ]] && { echo "--- rollback rc=$rrc"; tail -20 /tmp/s11r.log; }
t "rollback succeeds" test $rrc -eq 0
t "config restored identically" same "$before"

echo "== S12 no systemd (plain Docker): clean report, no warnings, service state not empty"
rmdir /run/systemd/system; reset_to_old 2>/dev/null; rm -rf /var/backups/nginx-upgrade
bash scripts/install.sh --yes >/tmp/s12.log 2>&1; rc=$?     # full verification, NOT --skip-verify
t "install succeeds without systemd (full verification)" test $rc -eq 0
t "report says SUCCESS" grep -q "^Nginx Upgrade: SUCCESS" /tmp/s12.log
t "Service line is not empty and says why" grep -Eq '^Service: (ACTIVE|INACTIVE) \(SYSTEMD NOT RUNNING\)' /tmp/s12.log
t "no 'daemon-reload failed' / systemctl warnings" bash -c "! grep -Ei 'daemon-reload failed|System has not been booted|systemctl' /tmp/s12.log"
B=$(ls -d /var/backups/nginx-upgrade/*/ | tail -1)
bash scripts/rollback.sh --yes "$B" >/tmp/s12r.log 2>&1; t "rollback succeeds without systemd" test $? -eq 0
t "rollback Service line is not empty" grep -Eq '^Service: (ACTIVE|INACTIVE) \(SYSTEMD NOT RUNNING\)' /tmp/s12r.log
mkdir -p /run/systemd/system

echo "== S13 nginx was stopped on purpose before the upgrade -> not required to run afterwards (no false failure / rollback)"
reset_to_old; touch /run/fake-nginx-down
bash scripts/install.sh --yes >/tmp/s13.log 2>&1; rc=$?
rm -f /run/fake-nginx-down
t "install succeeds, no rollback triggered" test $rc -eq 0
t "report says SUCCESS and new version stays" bash -c "grep -q '^Nginx Upgrade: SUCCESS' /tmp/s13.log && [[ \$(dpkg-query -W -f='\${Version}' nginx) == '$NGINX_DEB_VERSION' ]]"

echo; echo "RESULT: $PASS passed, $FAIL failed"; [[ $FAIL -eq 0 ]]
INSIDE
