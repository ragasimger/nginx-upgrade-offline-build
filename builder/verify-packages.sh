#!/usr/bin/env bash
# Phase 3: integrity + compatibility checks. Fails (non-zero) instead of producing an unsafe bundle.
# Expects env from build.sh: BUNDLE, WORK.
set -Eeuo pipefail
# shellcheck source=/dev/null
source /opt/installer/lib.sh
# shellcheck source=/dev/null
source /opt/config/nginx-repository.conf

: "${BUNDLE:?}" "${WORK:?}"
NGINX_DEB_VERSION=$(<"$WORK/nginx-deb-version")
MD="$BUNDLE/metadata"
shopt -s nullglob
all_debs=("$BUNDLE"/packages/*.deb "$BUNDLE"/packages/dependencies/*.deb)
rb_debs=("$BUNDLE"/rollback-packages/*.deb)

# 1. Architecture / version / release-compat checks per package
info "Checking package metadata"
: >"$MD/package-list.txt"; : >"$MD/package-dependencies.txt"
for d in "${all_debs[@]}"; do
  pkg=$(dpkg-deb -f "$d" Package); ver=$(dpkg-deb -f "$d" Version); arch=$(dpkg-deb -f "$d" Architecture)
  [[ $arch == "$TARGET_ARCH" || $arch == all ]] || die "$(basename "$d"): architecture '$arch' not allowed"
  echo "$pkg" >>"$MD/package-list.txt"
  {
    echo "== $pkg $ver ($arch)"
    for fld in Depends Pre-Depends Conflicts Breaks Replaces Provides; do
      v=$(dpkg-deb -f "$d" "$fld" || true); [[ -n $v ]] && echo "$fld: $v"
    done
    echo
  } >>"$MD/package-dependencies.txt"
done
sort -u -o "$MD/package-list.txt" "$MD/package-list.txt"
nginx_deb=$(ls "$BUNDLE"/packages/nginx_*.deb)
[[ $(dpkg-deb -f "$nginx_deb" Version) == "$NGINX_DEB_VERSION" ]] || die "nginx deb version mismatch"
case $NGINX_DEB_VERSION in
  "$NGINX_VERSION"-*) ;;
  *) die "package version $NGINX_DEB_VERSION does not match target $NGINX_VERSION" ;;
esac
ok "package metadata consistent (nginx $NGINX_DEB_VERSION)"

# 2. Keep only the signed indexes that actually vouch for our .debs, then verify signatures
info "Pruning and verifying signed repository indexes"
LISTS="$MD/apt-lists"
declare -A keep=()
for d in "${all_debs[@]}" "${rb_debs[@]}"; do
  h=$(sha256_of "$d"); found=0
  for f in "$LISTS"/*_Packages; do
    if grep -qiF "SHA256: $h" "$f"; then keep["$f"]=1; found=1; fi
  done
  ((found)) || die "$(basename "$d") is not listed in any downloaded repository index"
done
for f in "$LISTS"/*_Packages; do [[ -n ${keep[$f]:-} ]] || rm -f "$f" "$f".gz "$f".xz "$f".bz2; done
for r in "$LISTS"/*_InRelease; do
  b=${r%InRelease}; set -- "$b"*_Packages
  (($# > 0)) || rm -f "$r"
done
prepare_keyring "$BUNDLE/keys/nginx_signing.key" "$WORK/nginx-pinned.gpg"
verify_index_chain "$LISTS" "$WORK/nginx-pinned.gpg" "$WORK/verified-packages.txt"
verify_debs_in_index "$WORK/verified-packages.txt" "${all_debs[@]}" "${rb_debs[@]}"

# 3. Build the local flat apt repository used on production (no network needed there)
info "Generating local apt repository index"
( cd "$BUNDLE/packages" && dpkg-scanpackages --multiversion . /dev/null >Packages 2>"$WORK/scan.log" ) \
  || { cat "$WORK/scan.log" >&2; die "dpkg-scanpackages failed"; }
[[ -s $BUNDLE/packages/Packages ]] || die "empty local Packages index"

# 4. Replay the production procedure here: install from the bundle only, simulate, apply policy
info "Simulating offline install from the bundle (no network sources)"
printf '%s\n' "${ALLOWED_UPGRADES}" | tr ' ' '\n' | sed '/^$/d' >"$MD/allowed-upgrades.txt"
make_local_apt "$WORK/aptstate" "$BUNDLE/packages"
APT=(-o APT::Install-Recommends=false -o APT::Install-Suggests=false)
apt-get "${LOCAL_APT_OPTS[@]}" "${APT[@]}" update >/dev/null
apt-get "${LOCAL_APT_OPTS[@]}" "${APT[@]}" -s install "nginx=$NGINX_DEB_VERSION" \
  >"$MD/simulated-transaction-offline.txt" || { cat "$MD/simulated-transaction-offline.txt" >&2; die "offline simulation failed - dependencies missing or conflicting"; }
analyze_transaction "$MD/simulated-transaction-offline.txt" "$ALLOWED_REMOVE_REGEX" \
  "$MD/package-list.txt" "$MD/allowed-upgrades.txt" \
  || die "package transaction contains unrelated/unsafe changes - refusing to build an archive"
ok "offline transaction is safe"
