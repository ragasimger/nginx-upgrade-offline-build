#!/usr/bin/env bash
# Safe unit tests for installer/lib.sh (no system changes; needs gpg, gpgv, dpkg).
#   bash tests/unit.sh
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=/dev/null
source "$ROOT/installer/lib.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
t() { local name=$1; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); echo "ok   - $name"; else FAIL=$((FAIL+1)); echo "FAIL - $name"; fi; }
tn() { local name=$1; shift; if "$@" >/dev/null 2>&1; then FAIL=$((FAIL+1)); echo "FAIL - $name (expected failure)"; else PASS=$((PASS+1)); echo "ok   - $name"; fi; }

# ---- throw-away signing key + fake signed repo ---------------------------------------------
export GNUPGHOME=$T/gnupg; mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --passphrase '' --quick-gen-key "test <t@example.com>" rsa2048 sign never 2>/dev/null
FPR=$(gpg --batch --with-colons --list-keys 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')
gpg --batch --export --armor >"$T/key.asc"
gpg --batch --export >"$T/ubuntu-test.gpg"
NGINX_KEY_FPRS_PINNED=("$FPR"); UBUNTU_KEYRING="$T/ubuntu-test.gpg"

mkdir "$T/lists"
echo "dummy" >"$T/pkg.deb"; H=$(sha256_of "$T/pkg.deb")
printf 'Package: foo\nVersion: 1\nSHA256: %s\n' "$H" >"$T/lists/nginx.org_packages_ubuntu_dists_resolute_nginx_binary-amd64_Packages"
PH=$(sha256_of "$T/lists/nginx.org_packages_ubuntu_dists_resolute_nginx_binary-amd64_Packages")
mkrelease() { printf 'Origin: x\nDate: Tue, 01 Dec 2026 00:00:00 UTC\nSHA256:\n %s 100 nginx/binary-amd64/Packages\n' "$1" >"$T/Release"
  gpg --batch --yes --quiet --clearsign --output "$T/lists/nginx.org_packages_ubuntu_dists_resolute_InRelease" "$T/Release"; }
mkrelease "$PH"

t  "prepare_keyring accepts pinned key" prepare_keyring "$T/key.asc" "$T/nginx.gpg"
t  "verify_index_chain accepts valid signed repo" verify_index_chain "$T/lists" "$T/nginx.gpg" "$T/verified.txt"
t  "deb found in signed index" verify_debs_in_index "$T/verified.txt" "$T/pkg.deb"
echo "tampered" >"$T/evil.deb"
tn "tampered deb rejected" bash -c "source '$ROOT/installer/lib.sh'; verify_debs_in_index '$T/verified.txt' '$T/evil.deb'"
NGINX_KEY_FPRS_PINNED=("0000000000000000000000000000000000000000")
tn "unpinned key rejected" bash -c "source '$ROOT/installer/lib.sh'; NGINX_KEY_FPRS_PINNED=(0000000000000000000000000000000000000000); prepare_keyring '$T/key.asc' '$T/x.gpg'"
NGINX_KEY_FPRS_PINNED=("$FPR")
echo "tampered" >>"$T/lists/nginx.org_packages_ubuntu_dists_resolute_nginx_binary-amd64_Packages"
tn "modified Packages index rejected" bash -c "$(declare -f die info ok warn sha256_of verify_index_chain _release_sha _ts); UBUNTU_KEYRING='$T/ubuntu-test.gpg'; verify_index_chain '$T/lists' '$T/nginx.gpg' '$T/v2.txt'"
# forged release signed by a different key
export GNUPGHOME=$T/gnupg2; mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --passphrase '' --quick-gen-key "evil <e@example.com>" rsa2048 sign never 2>/dev/null
printf 'Package: foo\nVersion: 1\nSHA256: %s\n' "$H" >"$T/lists/nginx.org_packages_ubuntu_dists_resolute_nginx_binary-amd64_Packages"
mkrelease "$(sha256_of "$T/lists/nginx.org_packages_ubuntu_dists_resolute_nginx_binary-amd64_Packages")"
tn "release signed by untrusted key rejected" bash -c "$(declare -f die info ok warn sha256_of verify_index_chain _release_sha _ts); UBUNTU_KEYRING='$T/ubuntu-test.gpg'; verify_index_chain '$T/lists' '$T/nginx.gpg' '$T/v3.txt'"

# ---- nginx.org-style key file: anchor key + a SEPARATE key that actually signs the repo ----------------
export GNUPGHOME=$T/gnupg3; mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --passphrase '' --quick-gen-key "anchor <a@example.com>" rsa2048 sign never 2>/dev/null
gpg --batch --quiet --passphrase '' --quick-gen-key "signer <s@example.com>" rsa2048 sign never 2>/dev/null
ANCHOR=$(gpg --batch --with-colons --list-keys anchor 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')
SIGNER=$(gpg --batch --with-colons --list-keys signer 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')
gpg --batch --export --armor >"$T/both.asc"
printf 'Package: foo\nVersion: 1\nSHA256: %s\n' "$H" >"$T/lists/nginx.org_packages_ubuntu_dists_resolute_nginx_binary-amd64_Packages"
mkrelease "$(sha256_of "$T/lists/nginx.org_packages_ubuntu_dists_resolute_nginx_binary-amd64_Packages")"
gpg --batch --yes --quiet --local-user "$SIGNER" --clearsign --output "$T/lists/nginx.org_packages_ubuntu_dists_resolute_InRelease" "$T/Release"
NGINX_KEY_FPRS_PINNED=("$ANCHOR"); NGINX_SIGNER_FPRS=""
t  "default mode: repo signed by non-anchor key from the same key file verifies" bash -c "$(declare -f die info ok warn sha256_of prepare_keyring verify_index_chain _release_sha _ts); NGINX_KEY_FPRS_PINNED=($ANCHOR); UBUNTU_KEYRING='$T/ubuntu-test.gpg'; prepare_keyring '$T/both.asc' '$T/both.gpg' && verify_index_chain '$T/lists' '$T/both.gpg' '$T/v4.txt'"
tn "strict mode with only the anchor key rejects that repo" bash -c "$(declare -f die info ok warn sha256_of prepare_keyring verify_index_chain _release_sha _ts); NGINX_KEY_FPRS_PINNED=($ANCHOR); NGINX_SIGNER_FPRS=$ANCHOR; UBUNTU_KEYRING='$T/ubuntu-test.gpg'; prepare_keyring '$T/both.asc' '$T/s.gpg' && verify_index_chain '$T/lists' '$T/s.gpg' '$T/v5.txt'"
t  "strict mode with the real signer pinned accepts it" bash -c "$(declare -f die info ok warn sha256_of prepare_keyring verify_index_chain _release_sha _ts); NGINX_KEY_FPRS_PINNED=($ANCHOR); NGINX_SIGNER_FPRS=$SIGNER; UBUNTU_KEYRING='$T/ubuntu-test.gpg'; prepare_keyring '$T/both.asc' '$T/s2.gpg' && verify_index_chain '$T/lists' '$T/s2.gpg' '$T/v6.txt'"
tn "key file without the anchor fingerprint is rejected" bash -c "$(declare -f die info ok warn prepare_keyring _ts); NGINX_KEY_FPRS_PINNED=(0000000000000000000000000000000000000000); prepare_keyring '$T/both.asc' '$T/x.gpg'"
NGINX_KEY_FPRS_PINNED=("$FPR")

# ---- Release that lists ONLY compressed indexes (as nginx.org does) ---------------------------------------
export GNUPGHOME=$T/gnupg4; mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --passphrase '' --quick-gen-key "gz <g@example.com>" rsa2048 sign never 2>/dev/null
gpg --batch --export >"$T/gz.gpg"
gzsetup() { rm -rf "$T/gl"; mkdir "$T/gl"; local P="$T/gl/nginx.org_packages_ubuntu_dists_noble_nginx_binary-amd64_Packages"
  printf 'Package: foo\nVersion: 1\nSHA256: %s\n' "$H" >"$P"; gzip -kn "$P"
  printf 'Date: x\nSHA256:\n %s 99 nginx/binary-amd64/Packages.gz\n' "$(sha256_of "$P.gz")" >"$T/gRel"
  gpg --batch --yes --quiet --clearsign --output "$T/gl/nginx.org_packages_ubuntu_dists_noble_InRelease" "$T/gRel"; }
GZV="$(declare -f die info ok warn sha256_of verify_index_chain _release_sha _ts)"
gzrun() { bash -c "$GZV; verify_index_chain '$T/gl' '$T/gz.gpg' '$T/gv.txt'"; }
gzsetup;                                                     t  "compressed-only Release: shipped .gz proves the plain index" gzrun
gzsetup; rm -f "$T"/gl/*Packages.gz;                         tn "compressed-only Release: missing companion .gz rejected" gzrun
gzsetup; echo "Package: evil" >>"$T/gl/nginx.org_packages_ubuntu_dists_noble_nginx_binary-amd64_Packages"; tn "compressed-only Release: plain index not matching the .gz rejected" gzrun
gzsetup; printf 'junk' >>"$T/gl/nginx.org_packages_ubuntu_dists_noble_nginx_binary-amd64_Packages.gz"; tn "compressed-only Release: tampered .gz rejected" gzrun

# ---- transaction policy -----------------------------------------------------------------------------
printf 'nginx\nlibfoo\n' >"$T/bundled"; : >"$T/noup"
RM='^(nginx|nginx-common|nginx-core)$'
sim() { printf '%s\n' "$@" >"$T/sim"; }
sim 'Remv nginx-common [1.28.3-2ubuntu1.14]' 'Inst nginx [1.28.3-2ubuntu1.14] (1.30.8-1~resolute Local [amd64])' 'Inst libfoo (2.0 Local [amd64])' 'Conf nginx (1.30.8 Local [amd64])'
t  "policy: expected nginx upgrade + removal + new dep" analyze_transaction "$T/sim" "$RM" "$T/bundled" "$T/noup"
sim 'Inst libc6 [2.42-0ubuntu1] (2.42-0ubuntu2 Ubuntu:resolute-updates [amd64])'
tn "policy: unrelated upgrade (libc6) rejected" analyze_transaction "$T/sim" "$RM" "$T/bundled" "$T/noup"
echo libc6 >"$T/allow"
t  "policy: upgrade allowed when explicitly approved" analyze_transaction "$T/sim" "$RM" "$T/bundled" "$T/allow"
sim 'Remv openssl [3.5.0]'
tn "policy: unexpected removal rejected" analyze_transaction "$T/sim" "$RM" "$T/bundled" "$T/noup"
sim 'Inst nginx [1.30.8-1~resolute] (1.28.3-2ubuntu1.14 Local [amd64])'
tn "policy: downgrade rejected by default" analyze_transaction "$T/sim" "$RM" "$T/bundled" "$T/noup"
t  "policy: downgrade allowed for rollback packages" analyze_transaction "$T/sim" "$RM" "$T/bundled" "$T/noup" "$T/bundled"
sim 'Inst surprise (1.0 Local [amd64])'
tn "policy: unexpected new package rejected" analyze_transaction "$T/sim" "$RM" "$T/bundled" "$T/noup"

# ---- misc ---------------------------------------------------------------------------------------------------------
printf 'https://a.example/x 200 127.0.0.1\n# c\n\nhttp://b.example -\n' >"$T/urls"
[[ $(read_urls "$T/urls" | wc -l) == 2 ]] && { PASS=$((PASS+1)); echo "ok   - read_urls skips comments/blank"; } || { FAIL=$((FAIL+1)); echo "FAIL - read_urls"; }
printf 'A="x=y"\nB=plain\n#c\nbad key=1\n' >"$T/env"; load_env "$T/env"
[[ ${A:-} == "x=y" && ${B:-} == plain ]] && { PASS=$((PASS+1)); echo "ok   - load_env parses safely"; } || { FAIL=$((FAIL+1)); echo "FAIL - load_env"; }

echo; echo "passed=$PASS failed=$FAIL"; ((FAIL == 0))
