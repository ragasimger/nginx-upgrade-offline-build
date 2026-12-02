#!/usr/bin/env bash
# Runs builder/verify-packages.sh (the build-time safety gate) against signed FAKE packages.
# Temporarily uses /opt/{installer,builder,config} and installs a fake "libbar" in dpkg -> disposable VM only:
#   I_AM_IN_A_DISPOSABLE_VM=yes bash tests/builder-verify-sandbox.sh
set -uo pipefail
[[ ${I_AM_IN_A_DISPOSABLE_VM:-} == yes && $EUID -eq 0 ]] || { echo "refusing: need root + I_AM_IN_A_DISPOSABLE_VM=yes"; exit 2; }
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d /tmp/vp.XXXXXX); cd "$T" || exit 1
PASS=0; FAIL=0
ck()  { local n=$1; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); echo "  ok   - $n"; else FAIL=$((FAIL+1)); echo "  FAIL - $n"; fi; }
ckn() { local n=$1; shift; if "$@" >/dev/null 2>&1; then FAIL=$((FAIL+1)); echo "  FAIL - $n (expected failure)"; else PASS=$((PASS+1)); echo "  ok   - $n"; fi; }
export GNUPGHOME=$T/g; mkdir -m700 "$GNUPGHOME"
gpg --batch -q --passphrase '' --quick-gen-key "t <t@e.com>" rsa2048 sign never 2>/dev/null
FPR=$(gpg --batch --with-colons --list-keys | awk -F: '$1=="fpr"{print $10;exit}'); gpg --batch --export --armor >key.asc; gpg --batch --export >ubuntu.gpg
rm -rf /opt/installer /opt/builder /opt/config; mkdir -p /opt/installer /opt/builder
cp "$ROOT"/installer/lib.sh /opt/installer/; cp "$ROOT"/builder/*.sh /opt/builder/; cp -r "$ROOT/config" /opt/config
sed -i -E "s/^NGINX_KEY_FPRS_PINNED=.*/NGINX_KEY_FPRS_PINNED=(\"$FPR\")/; s#^UBUNTU_KEYRING=.*#UBUNTU_KEYRING=\"$T/ubuntu.gpg\"#" /opt/installer/lib.sh
export TARGET_ARCH=amd64 TARGET_OS_VERSION=24.04 TARGET_CODENAME=noble NGINX_VERSION=1.30.8
mk() { local d; d=$(mktemp -d); mkdir -p "$d/DEBIAN"; printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: x\nDescription: t\n%b\n' "$1" "$2" "$3" "$4" >"$d/DEBIAN/control"; dpkg-deb -b "$d" "$5/$1_$2_$3.deb" >/dev/null; }
ent() { printf 'Package: %s\nVersion: %s\nSHA256: %s\n\n' "$(dpkg-deb -f "$1" Package)" "$(dpkg-deb -f "$1" Version)" "$(sha256sum "$1" | cut -d' ' -f1)"; }
build() { # $1 extra nginx Depends, $2 dep version of libbar to bundle (optional)
  rm -rf bundle work; B=$T/bundle/nginx-test; mkdir -p "$B"/{packages/dependencies,rollback-packages,keys,metadata/apt-lists} work
  mk nginx 1.30.8-1~noble amd64 "Depends: libfoo (>= 1.0)${1:+, $1}" "$B/packages"; mk libfoo 2.0 amd64 "" "$B/packages/dependencies"
  [[ -n ${2:-} ]] && mk libbar "$2" amd64 "" "$B/packages/dependencies"
  mk nginx 1.24.0-2ubuntu7.6 amd64 "" "$B/rollback-packages"; mk nginx-common 1.24.0-2ubuntu7.6 all "" "$B/rollback-packages"
  cp key.asc "$B/keys/nginx_signing.key"; L=$B/metadata/apt-lists
  ent "$B"/packages/nginx_*.deb >"$L/nginx.org_packages_ubuntu_dists_noble_nginx_binary-amd64_Packages"
  : >"$L/archive.ubuntu.com_ubuntu_dists_noble_main_binary-amd64_Packages"
  for f in "$B"/packages/dependencies/*.deb "$B"/rollback-packages/*.deb; do ent "$f" >>"$L/archive.ubuntu.com_ubuntu_dists_noble_main_binary-amd64_Packages"; done
  echo "Package: unrelated" >"$L/archive.ubuntu.com_ubuntu_dists_noble_universe_binary-amd64_Packages"
  for pre in nginx.org_packages_ubuntu_dists_noble archive.ubuntu.com_ubuntu_dists_noble; do
    { printf 'Date: x\nSHA256:\n'; for f in "$L/${pre}_"*_Packages; do c=${f#"$L/${pre}_"}; c=${c%%_*}; printf ' %s 1 %s/binary-amd64/Packages\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$c"; done; } >rel
    gpg --batch --yes -q --clearsign -o "$L/${pre}_InRelease" rel
  done
  echo "1.30.8-1~noble" >work/nginx-deb-version
}
run() { WORK=$T/work BUNDLE=$T/bundle/nginx-test bash /opt/builder/verify-packages.sh >"$T/out.log" 2>&1; }

echo "== V1: good bundle"; build ""
ck  "verify-packages passes" run
ck  "unrelated index pruned" test ! -e bundle/nginx-test/metadata/apt-lists/archive.ubuntu.com_ubuntu_dists_noble_universe_binary-amd64_Packages
ck  "local repo index generated" test -s bundle/nginx-test/packages/Packages
echo "== V2: package modified after download"; build ""; echo x >>bundle/nginx-test/packages/dependencies/libfoo_2.0_amd64.deb
ckn "modified .deb rejected" run
echo "== V3: bundle that would upgrade an unrelated installed package"; mk libbar 1 amd64 "" "$T"; dpkg -i "$T/libbar_1_amd64.deb" >/dev/null 2>&1
build "libbar (>= 2)" 9
ckn "unrelated upgrade (libbar 1->9) rejected" run
ck  "reason is reported" grep -q 'unexpected UPGRADE of libbar' "$T/out.log"
dpkg --purge libbar >/dev/null 2>&1
echo "== V4: repo signed by a key that is not in the key file"
build ""; export GNUPGHOME=$T/g2; mkdir -m700 "$GNUPGHOME"; gpg --batch -q --passphrase '' --quick-gen-key "evil <e@e.com>" rsa2048 sign never 2>/dev/null
gpg --batch --yes -q --clearsign -o bundle/nginx-test/metadata/apt-lists/nginx.org_packages_ubuntu_dists_noble_InRelease rel
ckn "forged signature rejected" run
rm -rf /opt/installer /opt/builder /opt/config "$T"
echo; echo "passed=$PASS failed=$FAIL"; ((FAIL == 0))
