#!/usr/bin/env bash
# One command per production server. Runs on ANY host with Docker + internet (UAT's own OS is irrelevant):
#   ./build-bundle.sh --ubuntu 24.04 [--prod-state path/to/dpkg-status] [--nginx latest|1.30.8]
#                     [--old-version 1.24.0-2ubuntu7.x]   (only when --prod-state is not given)
#                     [--arch amd64|arm64]                (must match the production server; default amd64)
# The bundle is built inside an ubuntu:<release> container matching that production server and is
# written to output/nginx-<ver>-ubuntu<release>-amd64.tar.gz
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
UBUNTU=""; STATE=""
usage() { sed -n '2,7p' "${BASH_SOURCE[0]}"; exit "${1:-1}"; }
while (($#)); do
  case $1 in
    --ubuntu) UBUNTU=${2:?}; shift ;;
    --nginx) export NGINX_VERSION=${2:?}; shift ;;
    --prod-state) STATE=${2:?}; shift ;;
    --old-version) export OLD_NGINX_VERSION=${2:?}; shift ;;
    --arch) export TARGET_ARCH=${2:?}; shift ;;       # amd64 (default) or arm64: must match the production server
    -h|--help) usage 0 ;;
    *) echo "unknown option: $1" >&2; usage ;;
  esac
  shift
done
[[ $UBUNTU =~ ^[0-9]{2}\.[0-9]{2}$ ]] || { echo "--ubuntu is required, e.g. --ubuntu 24.04" >&2; usage; }
command -v docker >/dev/null 2>&1 || { echo "docker is required (Docker Desktop, or Docker Engine + compose plugin)" >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "the 'docker compose' plugin is required" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "cannot talk to the Docker daemon - is it running?" >&2; exit 1; }
# The builder always runs as linux/amd64 (production arch). On a non-amd64 host (Apple Silicon, ARM
# Linux) that needs emulation: Docker Desktop has it built in; on Linux run once:
#   docker run --privileged --rm tonistiigi/binfmt --install amd64
want=${TARGET_ARCH:-amd64}; case "$(uname -m)" in x86_64) have=amd64 ;; aarch64|arm64) have=arm64 ;; *) have=$(uname -m) ;; esac
[[ $have == "$want" ]] || echo "NOTE: $have host - building the $want bundle under emulation (slower; newest Ubuntu releases may not run under every emulator - use a native $want host if the build fails with 'Function not implemented')." >&2
HOST_UID=$(id -u); HOST_GID=$(id -g)
export TARGET_UBUNTU=$UBUNTU HOST_UID HOST_GID
PS_DIR=$(mktemp -d); trap 'rm -rf "$PS_DIR"' EXIT; chmod 755 "$PS_DIR"
if [[ -n $STATE ]]; then
  [[ -r $STATE ]] || { echo "cannot read $STATE" >&2; exit 1; }
  install -m 0644 "$STATE" "$PS_DIR/dpkg-status"
else
  echo "NOTE: no --prod-state given; dependencies resolve against a clean Ubuntu $UBUNTU image and the" >&2
  echo "      rollback packages need --old-version (or must exist in production's apt cache)." >&2
fi
export PROD_STATE_DIR=$PS_DIR
docker compose build
docker compose run --rm builder
