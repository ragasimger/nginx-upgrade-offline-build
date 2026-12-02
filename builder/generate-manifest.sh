#!/usr/bin/env bash
# Writes metadata/build.env (read by production scripts), build-information.txt and manifest.json.
# Expects env from build.sh: BUNDLE, WORK, BUILD_ID.
set -Eeuo pipefail
# shellcheck source=/dev/null
source /opt/installer/lib.sh
# shellcheck source=/dev/null
source /opt/config/nginx-repository.conf

: "${BUNDLE:?}" "${WORK:?}" "${BUILD_ID:?}"
MD="$BUNDLE/metadata"
NGINX_DEB_VERSION=$(<"$WORK/nginx-deb-version")
BASIS=$(<"$WORK/resolution-basis")
RB_MISSING=$(<"$WORK/rollback-missing")
OLD_NGINX_VERSION=$(<"$WORK/old-nginx-version")
OLD_NGINX_PACKAGES=$(awk '{print $1}' "$WORK/old-packages.txt" | tr '\n' ' ')

cat >"$MD/build.env" <<EOF
NGINX_VERSION="$NGINX_VERSION"
NGINX_DEB_VERSION="$NGINX_DEB_VERSION"
TARGET_OS_VERSION="$TARGET_OS_VERSION"
TARGET_CODENAME="$TARGET_CODENAME"
TARGET_ARCH="$TARGET_ARCH"
OLD_NGINX_PACKAGES="$OLD_NGINX_PACKAGES"
OLD_NGINX_VERSION="$OLD_NGINX_VERSION"
ALLOWED_REMOVE_REGEX="$ALLOWED_REMOVE_REGEX"
NGINX_SIGNER_FPRS="${NGINX_SIGNER_FPRS:-}"
EOF

# Release dates of the signed indexes (freshness evidence for the audit trail)
rel_dates=$(for r in "$MD"/apt-lists/*_InRelease; do
  printf '%s: %s\n' "$(basename "$r")" "$(grep -m1 '^Date:' "$r" | cut -d' ' -f2-)"; done)

{
  echo "Build ID:            $BUILD_ID"
  echo "Built (UTC):         $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "Builder OS:          $(. /etc/os-release && echo "$PRETTY_NAME")"
  echo "Target:              Ubuntu $TARGET_OS_VERSION ($TARGET_CODENAME) $TARGET_ARCH"
  echo "nginx package:       $NGINX_DEB_VERSION  (repo: $NGINX_REPO_URL, stable)"
  echo "Resolution basis:    $BASIS"
  echo "Pinned key fpr:      ${NGINX_KEY_FPRS_PINNED[*]}"
  echo "Rollback debs:       $([[ $RB_MISSING == 0 ]] && echo bundled || echo NOT-BUNDLED)"
  echo "Signed index dates:"; echo "$rel_dates" | sed 's/^/  /'
} >"$MD/build-information.txt"

# Per-package inventory
pk=$( (for d in "$BUNDLE"/packages/*.deb "$BUNDLE"/packages/dependencies/*.deb "$BUNDLE"/rollback-packages/*.deb; do
    [[ -f $d ]] || continue
    jq -n --arg f "${d#"$BUNDLE"/}" --arg p "$(dpkg-deb -f "$d" Package)" --arg v "$(dpkg-deb -f "$d" Version)" \
          --arg a "$(dpkg-deb -f "$d" Architecture)" --arg s "$(sha256_of "$d")" \
          '{file:$f,package:$p,version:$v,arch:$a,sha256:$s}'
  done) | jq -s '.')

jq -n --arg id "$BUILD_ID" --arg ver "$NGINX_DEB_VERSION" --arg up "$NGINX_VERSION" \
      --arg os "$TARGET_OS_VERSION" --arg cn "$TARGET_CODENAME" --arg ar "$TARGET_ARCH" \
      --arg basis "$BASIS" --arg repo "$NGINX_REPO_URL" --arg fpr "${NGINX_KEY_FPRS_PINNED[*]}" \
      --arg old "$OLD_NGINX_VERSION" --argjson rb "$([[ $RB_MISSING == 0 ]] && echo true || echo false)" \
      --argjson pk "$pk" \
      '{build_id:$id, nginx_upstream_version:$up, nginx_package_version:$ver, channel:"stable",
        repository:$repo, signing_key_fingerprints:($fpr|split(" ")), ubuntu:$os, codename:$cn, arch:$ar,
        dependency_resolution:$basis, previous_version:$old, rollback_packages_bundled:$rb, packages:$pk}' \
  >"$BUNDLE/manifest.json"
ok "manifest generated"
