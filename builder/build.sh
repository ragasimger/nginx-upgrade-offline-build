#!/usr/bin/env bash
# Container entrypoint: orchestrates the whole build and writes the archive to /output.
set -Eeuo pipefail
# shellcheck source=/dev/null
source /opt/installer/lib.sh
# shellcheck source=/dev/null
source /opt/config/nginx-repository.conf

OUT=/output; LOGDIR=/logs
BUILD_ID=$(date -u +%Y%m%d-%H%M%S)
mkdir -p "$OUT" "$LOGDIR"
exec > >(tee -a "$LOGDIR/build-$BUILD_ID.log") 2>&1

finish() {
  local rc=$?
  if [[ -n ${HOST_UID:-} ]]; then chown -R "${HOST_UID}:${HOST_GID:-$HOST_UID}" "$OUT" "$LOGDIR" 2>/dev/null || true; fi
  if ((rc != 0)); then printf '\nBUILD FAILED (exit %s) - no usable archive was produced. See %s/build-%s.log\n' "$rc" "$LOGDIR" "$BUILD_ID" >&2; fi
}
trap finish EXIT
trap 'warn "error at line $LINENO: $BASH_COMMAND"' ERR

# --- Preconditions ------------------------------------------------------------
# The target release is whatever Ubuntu this container is (chosen with --build-arg UBUNTU_VERSION).
# shellcheck source=/dev/null
. /etc/os-release
export TARGET_OS_VERSION=${VERSION_ID:?} TARGET_CODENAME=${VERSION_CODENAME:?}
info "Build $BUILD_ID: nginx ${NGINX_VERSION} stable for Ubuntu $TARGET_OS_VERSION ($TARGET_CODENAME)/$TARGET_ARCH"
[[ ${ID:-} == ubuntu ]] || die "builder image is not Ubuntu"
[[ -z ${TARGET_UBUNTU:-} || $TARGET_UBUNTU == "$TARGET_OS_VERSION" ]] \
  || die "requested Ubuntu $TARGET_UBUNTU but the image is $TARGET_OS_VERSION - rebuild the image (docker compose build)"
[[ $(dpkg --print-architecture) == "$TARGET_ARCH" ]] || die "builder architecture is $(dpkg --print-architecture), expected $TARGET_ARCH"
[[ ${NGINX_KEY_FPRS_PINNED[*]} == *"$NGINX_KEY_FINGERPRINT"* ]] \
  || die "NGINX_KEY_FINGERPRINT in config differs from the pin in installer/lib.sh"
[[ ! -S /var/run/docker.sock ]] || die "Docker socket is mounted into the build container - refusing to run"
ok "build environment is Ubuntu $TARGET_OS_VERSION $TARGET_CODENAME $TARGET_ARCH"

export WORK BUNDLE BUILD_ID
WORK=$(mktemp -d /tmp/build.XXXXXX)
BUNDLE="$WORK/bundle"   # renamed to nginx-<version>-ubuntu<rel> once the version is resolved
mkdir -p "$BUNDLE"/{packages,keys,metadata,scripts}

# --- Phases 2 & 3 ---------------------------------------------------------------
bash /opt/builder/download-packages.sh
NGINX_VERSION=$(<"$WORK/nginx-version"); export NGINX_VERSION   # resolves "latest"
NAME="nginx-${NGINX_VERSION}-ubuntu${TARGET_OS_VERSION}"
bash /opt/builder/verify-packages.sh
bash /opt/builder/generate-manifest.sh

# --- Phase 4: assemble -----------------------------------------------------------
info "Assembling archive"
mv "$BUNDLE" "$WORK/$NAME"; BUNDLE="$WORK/$NAME"; export BUNDLE
for f in lib.sh preflight.sh install.sh verify.sh rollback.sh; do
  install -m 0755 "/opt/installer/$f" "$BUNDLE/scripts/$f"
done
if [[ -s /opt/config/verify-urls.txt ]]; then install -m 0644 /opt/config/verify-urls.txt "$BUNDLE/verify-urls.txt"; fi
install -m 0644 /opt/builder/BUNDLE-README.md "$BUNDLE/README.md"

( cd "$BUNDLE" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS )
( cd "$BUNDLE" && sha256sum -c --quiet SHA256SUMS ) || die "self-check of SHA256SUMS failed"

ARCHIVE="$NAME-$TARGET_ARCH.tar.gz"
tar --sort=name --owner=0 --group=0 --numeric-owner -C "$WORK" -czf "$WORK/$ARCHIVE" "$NAME"
# Re-verify what we are about to ship: unpack to a scratch dir and check every file
mkdir "$WORK/verify" && tar -xzf "$WORK/$ARCHIVE" -C "$WORK/verify"
( cd "$WORK/verify/$NAME" && sha256sum -c --quiet SHA256SUMS ) || die "archive failed post-build verification"

mv -f "$WORK/$ARCHIVE" "$OUT/$ARCHIVE.new" && mv -f "$OUT/$ARCHIVE.new" "$OUT/$ARCHIVE"
( cd "$OUT" && sha256sum "$ARCHIVE" >"$ARCHIVE.sha256" )
rm -rf "$WORK"

ok "BUILD SUCCESS"
echo
echo "  Archive : $OUT/$ARCHIVE"
echo "  SHA-256 : $(cut -d' ' -f1 "$OUT/$ARCHIVE.sha256")"
echo "  Record this SHA-256 through a trusted channel (not alongside the file) and compare on production."
