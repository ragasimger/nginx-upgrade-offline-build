#!/usr/bin/env bash
# End-to-end test of installer/*.sh using FAKE nginx packages, a stubbed systemctl and a
# throw-away signing key. It installs/removes packages named nginx, nginx-common, libfoo, libbar
# in the dpkg database, so run it ONLY in a disposable VM/container:
#   I_AM_IN_A_DISPOSABLE_VM=yes bash tests/e2e-sandbox.sh
set -uo pipefail
[[ ${I_AM_IN_A_DISPOSABLE_VM:-} == yes ]] || { echo "refusing: set I_AM_IN_A_DISPOSABLE_VM=yes (this modifies dpkg state)"; exit 2; }
[[ $EUID -eq 0 ]] || { echo "must be root"; exit 2; }
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# This test DELETES /etc/nginx and purges nginx/nginx-common. Never do that silently: keep a copy first.
if [[ -d /etc/nginx ]]; then
  SAVED=/root/e2e-etc-nginx-saved-$(date +%Y%m%d-%H%M%S).tar.gz
  tar -pczf "$SAVED" -C / etc/nginx && echo "NOTE: existing /etc/nginx saved to $SAVED (this test wipes /etc/nginx)"
fi
# Preconditions that are about THIS machine, not about the code under test - report them clearly.
if [[ -n $(dpkg --audit 2>&1) ]]; then echo "PRECONDITION FAILED: dpkg is not clean:"; dpkg --audit 2>&1 | sed 's/^/    /'; echo "  fix: dpkg --configure -a"; exit 2; fi
if busy=$(pgrep -a -x 'apt|apt-get|dpkg|unattended-upgr' 2>/dev/null) && [[ -n $busy ]]; then
  echo "PRECONDITION FAILED: package manager is busy:"; echo "$busy" | sed 's/^/    /'
  echo "  wait for it, or: systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service"; exit 2; fi
T=$(mktemp -d /tmp/e2e.XXXXXX); chmod 755 "$T"
FAKEBIN=$T/fakebin; mkdir -p "$FAKEBIN"
PASS=0; FAIL=0
check() { local n=$1; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); echo "  ok   - $n"; else FAIL=$((FAIL+1)); echo "  FAIL - $n"; fi; }
checkn() { local n=$1; shift; if "$@" >/dev/null 2>&1; then FAIL=$((FAIL+1)); echo "  FAIL - $n (expected failure)"; else PASS=$((PASS+1)); echo "  ok   - $n"; fi; }

# ---------- stub systemctl ---------------------------------------------------------------
SD=$T/sd; mkdir -p "$SD"; echo active >"$SD/active"; echo enabled >"$SD/enabled"
cat >"$FAKEBIN/systemctl" <<EOF
#!/bin/bash
SD=$SD
a=("\$@"); cmd=\${a[0]}
[[ \$cmd == --* ]] && { cmd=\${a[1]}; }
case \$cmd in
  is-active) [[ \$(cat \$SD/active) == active ]] && { [[ \$* == *--quiet* ]] || echo active; exit 0; } || { echo inactive; exit 3; } ;;
  is-enabled) cat \$SD/enabled ;;
  start|restart) echo active >\$SD/active ;;
  stop) echo inactive >\$SD/active ;;
  enable) echo enabled >\$SD/enabled ;;
  disable) echo disabled >\$SD/enabled ;;
  daemon-reload) : ;;
  show) [[ \$* == *MainPID* ]] && { cat \$SD/pid 2>/dev/null || echo 0; } || echo "ActiveState=active" ;;
  cat) echo "[Service] fake unit" ;;
  *) : ;;
esac
EOF
chmod +x "$FAKEBIN/systemctl"
cp /bin/sleep "$FAKEBIN/nginx"   # processes whose comm is "nginx"
export PATH="$FAKEBIN:$PATH"
mkdir -p /run/systemd/system   # so installer/lib.sh uses the stubbed systemctl above (sandbox only)

# ---------- helpers to build fake .debs -----------------------------------------------------
mkdeb() { # name version arch "extra control lines" tree_dir out_dir
  local n=$1 v=$2 a=$3 extra=$4 tree=$5 out=$6
  mkdir -p "$tree/DEBIAN" "$out"
  { printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: Test Maintainer <sb@nginx.com>\nDescription: fake %s\n' "$n" "$v" "$a" "$n"
    [[ -n $extra ]] && printf '%b\n' "$extra"; } >"$tree/DEBIAN/control"
  dpkg-deb --root-owner-group -b "$tree" "$out/${n}_${v}_${a}.deb" >/dev/null
}
nginx_script() { # version
  cat <<EOF
#!/bin/sh
V=$1
case "\$1" in
  -v) echo "nginx version: nginx/\$V" >&2 ;;
  -V) echo "nginx version: nginx/\$V" >&2; echo "built with fake" >&2 ;;
  -t) grep -q fake-valid /etc/nginx/nginx.conf && { echo "nginx: configuration file /etc/nginx/nginx.conf test is successful" >&2; exit 0; } || { echo "nginx: [emerg] invalid" >&2; exit 1; } ;;
  -T) cat /etc/nginx/nginx.conf; find /etc/nginx/sites-enabled -type l 2>/dev/null ;;
esac
EOF
}
OLDV=1.28.3-2ubuntu1.14; NEWV=1.30.8-1~resolute
build_old() { # -> $T/old/*.deb
  rm -rf "$T/old" "$T/o"; mkdir -p "$T/o/common/etc/nginx" "$T/o/bin/usr/sbin"
  echo "fake-valid stock-ubuntu" >"$T/o/common/etc/nginx/nginx.conf"; echo "types{}" >"$T/o/common/etc/nginx/mime.types"
  printf '/etc/nginx/nginx.conf\n/etc/nginx/mime.types\n' >"$T/o/common/DEBIAN.conffiles"
  mkdir -p "$T/o/common/DEBIAN"; mv "$T/o/common/DEBIAN.conffiles" "$T/o/common/DEBIAN/conffiles"
  mkdeb nginx-common $OLDV all "" "$T/o/common" "$T/old"
  nginx_script 1.28.3 >"$T/o/bin/usr/sbin/nginx"; chmod 755 "$T/o/bin/usr/sbin/nginx"
  mkdeb nginx $OLDV amd64 "Depends: nginx-common (= $OLDV)" "$T/o/bin" "$T/old"
}
build_new() { # $1 = extra control for nginx ; builds $T/new/{nginx,deps}
  rm -rf "$T/new" "$T/n"; mkdir -p "$T/n/bin/usr/sbin" "$T/n/bin/etc/nginx/conf.d" "$T/n/lib" "$T/n/bin/DEBIAN"
  nginx_script 1.30.8 >"$T/n/bin/usr/sbin/nginx"; chmod 755 "$T/n/bin/usr/sbin/nginx"
  echo "fake-valid nginx-org-default" >"$T/n/bin/etc/nginx/nginx.conf"; echo "types{ new }" >"$T/n/bin/etc/nginx/mime.types"
  echo "server { listen 80; server_name localhost; }" >"$T/n/bin/etc/nginx/conf.d/default.conf"
  printf '/etc/nginx/nginx.conf\n/etc/nginx/mime.types\n/etc/nginx/conf.d/default.conf\n' >"$T/n/bin/DEBIAN/conffiles"
  mkdeb nginx $NEWV amd64 "Depends: libfoo (>= 1.0)${1:+, $1}\nConflicts: nginx-common\nReplaces: nginx-common" "$T/n/bin" "$T/new"
  mkdir -p "$T/n/lib/usr/share/libfoo"; echo x >"$T/n/lib/usr/share/libfoo/f"
  mkdeb libfoo 2.0 amd64 "" "$T/n/lib" "$T/new/deps"
}

# ---------- signing + bundle assembly ---------------------------------------------------------
export GNUPGHOME=$T/gnupg; mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --passphrase '' --quick-gen-key "test <t@example.com>" rsa2048 sign never 2>/dev/null
FPR=$(gpg --batch --with-colons --list-keys | awk -F: '$1=="fpr"{print $10;exit}')
gpg --batch --export --armor >"$T/key.asc"; gpg --batch --export >"$T/ubuntu-test.gpg"
pkgs_entry() { printf 'Package: %s\nVersion: %s\nArchitecture: %s\nSHA256: %s\n\n' "$(dpkg-deb -f "$1" Package)" "$(dpkg-deb -f "$1" Version)" "$(dpkg-deb -f "$1" Architecture)" "$(sha256sum "$1" | cut -d' ' -f1)"; }
sign_repo() { # lists_dir prefix comp debs...
  local dir=$1 pre=$2 comp=$3; shift 3
  local pf="$dir/${pre}_${comp}_binary-amd64_Packages"; : >"$pf"
  for d in "$@"; do pkgs_entry "$d" >>"$pf"; done
  printf 'Origin: test\nDate: Tue, 01 Dec 2026 00:00:00 UTC\nSHA256:\n %s 1 %s/binary-amd64/Packages\n' "$(sha256sum "$pf" | cut -d' ' -f1)" "$comp" >"$T/Release"
  gpg --batch --yes --quiet --clearsign --output "$dir/${pre}_InRelease" "$T/Release"
}
make_bundle() { # name -> $T/<name>/nginx-test
  local B=$T/$1/nginx-test; rm -rf "${T:?}/$1"; mkdir -p "$B"/{packages/dependencies,rollback-packages,keys,metadata/apt-lists,scripts}
  cp "$T"/new/nginx_*.deb "$B/packages/"; cp "$T"/new/deps/*.deb "$B/packages/dependencies/"; cp "$T"/old/*.deb "$B/rollback-packages/"
  cp "$T/key.asc" "$B/keys/nginx_signing.key"
  sign_repo "$B/metadata/apt-lists" nginx.org_packages_ubuntu_dists_resolute nginx "$B"/packages/nginx_*.deb
  sign_repo "$B/metadata/apt-lists" archive.ubuntu.com_ubuntu_dists_resolute main "$B"/packages/dependencies/*.deb "$B"/rollback-packages/*.deb
  # Release for the second signed repo would clash on file name; emulate with a distinct pocket instead
  . /etc/os-release
  cat >"$B/metadata/build.env" <<EOF
NGINX_VERSION="1.30.8"
NGINX_DEB_VERSION="$NEWV"
TARGET_OS_VERSION="$VERSION_ID"
TARGET_CODENAME="$VERSION_CODENAME"
TARGET_ARCH="amd64"
OLD_NGINX_PACKAGES="nginx nginx-common"
OLD_NGINX_VERSION="$OLDV"
ALLOWED_REMOVE_REGEX="^(nginx|nginx-common|nginx-core)\$"
EOF
  ( cd "$B/packages" && dpkg-scanpackages --multiversion . /dev/null >Packages 2>/dev/null )
  ls "$B"/packages/dependencies/*.deb | xargs -n1 basename | sed 's/_.*//' | sort -u >"$B/metadata/package-list.txt"; echo nginx >>"$B/metadata/package-list.txt"
  : >"$B/metadata/allowed-upgrades.txt"
  for f in lib.sh preflight.sh install.sh verify.sh rollback.sh; do cp "$ROOT/installer/$f" "$B/scripts/$f"; done
  sed -i -E "s/^NGINX_KEY_FPRS_PINNED=.*/NGINX_KEY_FPRS_PINNED=(\"$FPR\")/; s#^UBUNTU_KEYRING=.*#UBUNTU_KEYRING=\"$T/ubuntu-test.gpg\"#" "$B/scripts/lib.sh"
  chmod -R go-w "$B"; chmod 755 "$B"/scripts/*.sh
  ( cd "$B" && find . -type f ! -name SHA256SUMS -print0 | xargs -0 sha256sum >SHA256SUMS )
  echo "$B"
}

# The two signed repos need different InRelease names; sign_repo uses prefix as file name, so
# use real-looking, distinct prefixes: nginx.org_* (nginx key path) and archive.ubuntu.com_*.
reset_system() {
  pkill -x nginx 2>/dev/null; dpkg --purge nginx nginx-common libfoo libbar >/dev/null 2>&1
  rm -rf /etc/nginx /etc/nginx.upgrade-failed-* /var/backups/nginx-upgrade /var/log/nginx-upgrade
  echo active >"$SD/active"; echo enabled >"$SD/enabled"
}
install_old_and_customize() {
  dpkg -i "$T"/old/nginx-common_*.deb "$T"/old/nginx_*.deb >/dev/null 2>&1
  echo "fake-valid CUSTOM-USER-CONFIG" >/etc/nginx/nginx.conf
  mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled /etc/nginx/ssl_files /etc/nginx/conf.d
  echo "server { }" >/etc/nginx/sites-available/middleware_conf; ln -s ../sites-available/middleware_conf /etc/nginx/sites-enabled/middleware_conf
  echo "PRIVATE KEY" >/etc/nginx/ssl_files/key.pem; chmod 600 /etc/nginx/ssl_files/key.pem; chown 33:33 /etc/nginx/ssl_files/key.pem
  echo "CERT" >/etc/nginx/ssl_files/cert.pem
  "$FAKEBIN/nginx" 3000 & "$FAKEBIN/nginx" 3000 & disown -a; sleep 0.3
  pgrep -ox nginx >"$SD/pid"
}

echo "== build fake packages and bundle"
build_old; build_new ""
BUNDLE=$(make_bundle good)
reset_system; install_old_and_customize
before_hash=$(sha256sum /etc/nginx/nginx.conf /etc/nginx/ssl_files/* | sort)

echo "== S1: tampered bundle is refused"
cp -a "$T/good" "$T/tamper"; echo x >>"$T/tamper/nginx-test/packages/dependencies/libfoo_2.0_amd64.deb"
checkn "preflight/dry-run rejects modified .deb" bash "$T/tamper/nginx-test/scripts/install.sh" --dry-run
check  "nothing was installed by the failed run" test "$(dpkg-query -W -f='${Version}' nginx)" = "$OLDV"

echo "== S2: dry run"
bash "$BUNDLE/scripts/install.sh" --dry-run >"$T/dry.log" 2>&1; rc=$?
check "dry-run succeeds" test $rc -eq 0
check "dry-run lists removal of nginx-common" grep -q 'will REMOVE (allowed): nginx-common' "$T/dry.log"
check "dry-run changed nothing" test "$(dpkg-query -W -f='${Version}' nginx)" = "$OLDV"
check "dry-run made no backup" test ! -d /var/backups/nginx-upgrade -o -z "$(ls /var/backups/nginx-upgrade 2>/dev/null)"

echo "== S3: real upgrade"
bash "$BUNDLE/scripts/install.sh" --yes >"$T/inst.log" 2>&1; rc=$?
tail -22 "$T/inst.log" | sed 's/^/    | /'
check "installer exit 0" test $rc -eq 0
check "package version is new" test "$(dpkg-query -W -f='${Version}' nginx)" = "$NEWV"
check "nginx -v reports 1.30.8" bash -c '/usr/sbin/nginx -v 2>&1 | grep -q 1.30.8'
check "user nginx.conf preserved (not replaced by package default)" grep -q CUSTOM-USER-CONFIG /etc/nginx/nginx.conf
check "package-added conf.d/default.conf quarantined" test ! -e /etc/nginx/conf.d/default.conf
check "SSL key + config bytes unchanged" test "$before_hash" = "$(sha256sum /etc/nginx/nginx.conf /etc/nginx/ssl_files/* | sort)"
check "private key mode/owner preserved" test "$(stat -c '%a %u:%g' /etc/nginx/ssl_files/key.pem)" = "600 33:33"
check "sites-enabled symlink preserved" test -L /etc/nginx/sites-enabled/middleware_conf
check "backup dir is 0700" test "$(stat -c %a /var/backups/nginx-upgrade/*)" = 700
check "backup holds old debs" test "$(ls /var/backups/nginx-upgrade/*/rollback-packages | wc -l)" -ge 2
check "report says SUCCESS" grep -q 'Nginx Upgrade: SUCCESS' "$T/inst.log"
BK=$(ls -d /var/backups/nginx-upgrade/*)

echo "== S4: idempotent re-run"
bash "$BUNDLE/scripts/install.sh" --yes >"$T/again.log" 2>&1
check "already-installed detected" grep -q 'already installed' "$T/again.log"

echo "== S5: rollback"
bash "$BUNDLE/scripts/rollback.sh" --yes "$BK" >"$T/rb.log" 2>&1; rc=$?
tail -8 "$T/rb.log" | sed 's/^/    | /'
check "rollback exit 0" test $rc -eq 0
check "old package version restored" test "$(dpkg-query -W -f='${Version}' nginx)" = "$OLDV"
check "nginx-common back" test "$(dpkg-query -W -f='${Version}' nginx-common)" = "$OLDV"
check "custom config restored" grep -q CUSTOM-USER-CONFIG /etc/nginx/nginx.conf
check "ssl files restored identically" test "$before_hash" = "$(sha256sum /etc/nginx/nginx.conf /etc/nginx/ssl_files/* | sort)"
check "failed tree kept for forensics" bash -c 'ls -d /etc/nginx.upgrade-failed-* >/dev/null'

echo "== S6: unrelated dependency upgrade is rejected"
reset_system; build_new "libbar (>= 2)"
mkdir -p "$T/b1/DEBIAN" "$T/b2/DEBIAN"; mkdeb libbar 1 amd64 "" "$T/b1" "$T/bar"; mkdeb libbar 2 amd64 "" "$T/b2" "$T/new/deps"
install_old_and_customize; dpkg -i "$T/bar/libbar_1_amd64.deb" >/dev/null 2>&1
BUNDLE2=$(make_bundle bad)
bash "$BUNDLE2/scripts/install.sh" --yes >"$T/bad.log" 2>&1; rc=$?
checkn "installer refuses (non-zero)" test $rc -eq 0
check "reason: unexpected new/upgrade of libbar" grep -Eq 'unexpected (UPGRADE|NEW package) .*libbar|libbar' "$T/bad.log"
check "system untouched (still old nginx)" test "$(dpkg-query -W -f='${Version}' nginx)" = "$OLDV"
check "no backup created for rejected transaction" test -z "$(ls /var/backups/nginx-upgrade 2>/dev/null)"

echo "== S7: failing config blocks the upgrade"
reset_system; build_new ""; install_old_and_customize; BUNDLE3=$(make_bundle good2)
echo "broken" >/etc/nginx/nginx.conf
bash "$BUNDLE3/scripts/install.sh" --yes >"$T/badcfg.log" 2>&1; rc=$?
checkn "preflight blocks on invalid current config" test $rc -eq 0
check "still old version" test "$(dpkg-query -W -f='${Version}' nginx)" = "$OLDV"

reset_system; rm -rf "$T"
echo; echo "passed=$PASS failed=$FAIL"; ((FAIL == 0))
