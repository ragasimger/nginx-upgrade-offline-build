#!/usr/bin/env bash
# Phase 2: configure the official nginx.org STABLE repo, validate the signing key, resolve
# nginx <NGINX_VERSION> against the target Ubuntu release and download the .deb files (+ rollback debs).
# Expects env from build.sh: BUNDLE, WORK.
set -Eeuo pipefail
# shellcheck source=/dev/null
source /opt/installer/lib.sh
# shellcheck source=/dev/null
source /opt/config/nginx-repository.conf

: "${BUNDLE:?}" "${WORK:?}"
LISTS=/var/lib/apt/lists
KEYRING=/usr/share/keyrings/nginx-archive-keyring.gpg
APT=(-o APT::Sandbox::User=root -o Acquire::GzipIndexes=false -o APT::Install-Recommends=false -o APT::Install-Suggests=false)

# 1. Signing key: download over HTTPS, accept ONLY if the pinned fingerprint is inside.
info "Downloading nginx signing key"
curl -fsSL --proto '=https' --tlsv1.2 "$NGINX_KEY_URL" -o "$WORK/nginx_signing.key"
prepare_keyring "$WORK/nginx_signing.key" "$KEYRING"
install -m 0644 "$WORK/nginx_signing.key" "$BUNDLE/keys/nginx_signing.key"
install -m 0644 "$KEYRING"               "$BUNDLE/keys/nginx_signing.gpg"

# 2. Repository + pinning (nginx.org beats Ubuntu's own nginx for this resolution)
cat >/etc/apt/sources.list.d/nginx.list <<EOF
deb [signed-by=$KEYRING arch=$TARGET_ARCH] $NGINX_REPO_URL $TARGET_CODENAME nginx
EOF
cat >/etc/apt/preferences.d/99nginx <<'EOF'
Package: *
Pin: origin nginx.org
Pin: release o=nginx
Pin-Priority: 900
EOF

# 3. Optional: resolve against production's real package state instead of the container's.
if [[ -s /input/dpkg-status ]]; then
  grep -q '^Package: dpkg$' /input/dpkg-status || die "/input/dpkg-status does not look like a dpkg status file"
  grep -q '^Package: nginx$' /input/dpkg-status || warn "production status shows no nginx package"
  # Guard against a status file from a different Ubuntu release (e.g. 26.04 state with a 24.04 image):
  # libc6's upstream version is fixed per release.
  prod_libc=$(awk 'BEGIN{RS="";FS="\n"} /(^|\n)Package: libc6\n/ && /Status: install ok installed/ {for(i=1;i<=NF;i++) if($i~/^Version: /){print substr($i,10); exit}}' /input/dpkg-status | head -1)
  cont_libc=$(dpkg-query -W -f='${Version}' libc6)
  if [[ -n $prod_libc && ${prod_libc#*:} != "${cont_libc#*:}" ]]; then
    pu=${prod_libc#*:}; pu=${pu%%-*}; cu=${cont_libc#*:}; cu=${cu%%-*}
    [[ $pu == "$cu" ]] || die "prod state looks like a different Ubuntu release than $TARGET_OS_VERSION (libc6 $prod_libc vs $cont_libc in the image). Use --ubuntu <that server's release>."
  fi
  cp /var/lib/dpkg/status "$WORK/container-dpkg-status.orig"
  cp /input/dpkg-status /var/lib/dpkg/status
  echo "production-dpkg-status" >"$WORK/resolution-basis"
  ok "dependency resolution uses PRODUCTION package state (/input/dpkg-status)"
else
  echo "container-baseline" >"$WORK/resolution-basis"
  warn "no production package state supplied: resolving against a clean Ubuntu $TARGET_OS_VERSION image."
  warn "Run installer/collect-prod-state.sh on production and place the file in config/prod-state/ for a tighter bundle."
fi

# 4. Fetch indexes (the container has internet; production never does)
info "Updating package indexes"
apt-get "${APT[@]}" update
[[ -s $LISTS/nginx.org_packages_ubuntu_dists_${TARGET_CODENAME}_InRelease ]] \
  || die "nginx.org has no signed InRelease for '$TARGET_CODENAME' - the repo does not publish this release"

# 5. Resolve the exact package revision for the requested stable version
info "Resolving nginx $NGINX_VERSION from nginx.org"
apt-cache "${APT[@]}" madison nginx >"$WORK/madison.txt" || true
if [[ $NGINX_VERSION == latest ]]; then
  # Newest release published in the nginx.org STABLE repo for this Ubuntu release.
  NGINX_VERSION=$(awk -F'|' '{v=$2; gsub(/ /,"",v); if (index($3,"nginx.org")>0) {sub(/-.*/,"",v); print v}}' \
    "$WORK/madison.txt" | sort -uV | tail -1)
  [[ -n $NGINX_VERSION ]] || die "could not determine the latest nginx version from nginx.org"
  ok "latest stable nginx is $NGINX_VERSION"
fi
echo "$NGINX_VERSION" >"$WORK/nginx-version"
NGINX_DEB_VERSION=$(awk -F'|' -v v="$NGINX_VERSION" '
  {ver=$2; gsub(/ /,"",ver)}
  index(ver, v "-")==1 && index($3,"nginx.org")>0 {print ver}' "$WORK/madison.txt" | sort -V | tail -1)
if [[ -z $NGINX_DEB_VERSION ]]; then
  warn "versions published by nginx.org for $TARGET_CODENAME:"
  grep nginx.org "$WORK/madison.txt" >&2 || true
  die "nginx $NGINX_VERSION is not available from the nginx.org stable repo for $TARGET_CODENAME/$TARGET_ARCH"
fi
ok "selected nginx.org package version: $NGINX_DEB_VERSION"
echo "$NGINX_DEB_VERSION" >"$WORK/nginx-deb-version"

# 6. Simulate (records what apt would do in the build environment)
info "Simulating install transaction"
apt-get "${APT[@]}" -s install "nginx=$NGINX_DEB_VERSION" >"$BUNDLE/metadata/simulated-transaction-builder.txt"

# 7. Download nginx + every dependency not already satisfied
apt-get clean
apt-get "${APT[@]}" install -y --download-only "nginx=$NGINX_DEB_VERSION"
shopt -s nullglob
debs=(/var/cache/apt/archives/*.deb)
((${#debs[@]} > 0)) || die "apt downloaded no packages"
mkdir -p "$BUNDLE/packages/dependencies"
for d in "${debs[@]}"; do
  if [[ $(dpkg-deb -f "$d" Package) == nginx ]]; then
    install -m 0644 "$d" "$BUNDLE/packages/"
  else
    install -m 0644 "$d" "$BUNDLE/packages/dependencies/"
  fi
done
ls "$BUNDLE"/packages/nginx_*.deb >/dev/null 2>&1 || die "nginx .deb missing after download"
ok "downloaded ${#debs[@]} package file(s)"

# 8. Rollback packages: the exact currently-installed nginx-family builds of THIS production server
info "Determining installed nginx packages to retain for rollback"
: >"$WORK/old-packages.txt"
if [[ -s /input/dpkg-status ]]; then
  awk 'BEGIN{RS="";FS="\n"} {pkg="";ver="";st=""
       for(i=1;i<=NF;i++){ if($i~/^Package: /)pkg=substr($i,10); else if($i~/^Version: /)ver=substr($i,10); else if($i~/^Status: /)st=substr($i,9) }
       if (st ~ /install ok installed$/ && pkg ~ /^(nginx|nginx-.*|libnginx-mod-.*)$/) print pkg, ver}' \
    /input/dpkg-status >"$WORK/old-packages.txt"
elif [[ -n ${OLD_NGINX_VERSION:-} ]]; then
  for p in $OLD_NGINX_PACKAGES; do echo "$p $OLD_NGINX_VERSION"; done >"$WORK/old-packages.txt"
fi
if [[ ! -s $WORK/old-packages.txt ]]; then
  warn "no production package state and no OLD_NGINX_VERSION given: rollback packages NOT bundled."
  warn "Production must then still hold the exact old .debs in /var/cache/apt/archives, or preflight refuses."
fi
mkdir -p "$BUNDLE/rollback-packages"
rb_missing=0
( cd "$BUNDLE/rollback-packages"
  while read -r p v; do
    [[ -n $p ]] || continue
    apt-get "${APT[@]}" download "$p=$v" || { warn "cannot download $p=$v (superseded on the mirror?)"; touch .missing; }
  done <"$WORK/old-packages.txt" )
if [[ -e $BUNDLE/rollback-packages/.missing || ! -s $WORK/old-packages.txt ]]; then
  rb_missing=1; rm -f "$BUNDLE/rollback-packages/.missing"
  warn "rollback packages incomplete; the installer will require the old .debs in production's apt cache, or abort."
fi
echo "$rb_missing" >"$WORK/rollback-missing"
OLD_NGINX_VERSION=$(awk '$1=="nginx"{print $2}' "$WORK/old-packages.txt")
echo "${OLD_NGINX_VERSION:-unknown}" >"$WORK/old-nginx-version"

# 9. Keep a copy of the signed indexes for offline authenticity checking on production
mkdir -p "$BUNDLE/metadata/apt-lists"
cp "$LISTS"/*_InRelease "$LISTS"/*_Packages "$BUNDLE/metadata/apt-lists/"
# Some repos (nginx.org) list only COMPRESSED indexes in their signed Release. For those, also ship the
# compressed original so production can prove: signature -> compressed hash -> decompressed content.
while IFS='|' read -r by fname uri; do
  [[ $by == Packages && -f $fname ]] || continue
  base=$(basename "$fname"); h=$(sha256_of "$fname")
  grep -qsF "$h" "$LISTS"/*_InRelease && continue
  got=0
  for ext in gz xz bz2; do
    if curl -fsSL --max-time 180 "$uri.$ext" -o "$WORK/idx.$ext" 2>/dev/null \
       && grep -qsF "$(sha256_of "$WORK/idx.$ext")" "$LISTS"/*_InRelease; then
      install -m 0644 "$WORK/idx.$ext" "$BUNDLE/metadata/apt-lists/$base.$ext"; got=1
      info "shipping signed compressed index for $base (.$ext)"; break
    fi
  done
  ((got)) || warn "no signed compressed index found for $base - verification will fail"
done < <(apt-get "${APT[@]}" indextargets --format '$(CREATED_BY)|$(FILENAME)|$(URI)')
ok "download phase complete"
