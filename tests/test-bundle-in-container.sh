#!/usr/bin/env bash
# Milestone M6: exercise the REAL bundle against the REAL Ubuntu nginx package in a throw-away
# container of the SAME Ubuntu release as the bundle (read from the archive name; Docker + internet on UAT;
# systemctl is stubbed because containers have no systemd). Run on UAT after a build.
#   bash tests/test-bundle-in-container.sh output/nginx-1.30.8-ubuntu26.04-amd64.tar.gz
set -euo pipefail
ARCHIVE=$(readlink -f "${1:?usage: $0 path/to/nginx-...tar.gz}")
ARCH=$(basename "$ARCHIVE" | sed -n 's/.*-\(amd64\|arm64\)\.tar\.gz/\1/p'); ARCH=${ARCH:-amd64}
REL=$(basename "$ARCHIVE" | sed -n 's/.*-ubuntu\([0-9][0-9]\.[0-9][0-9]\)-.*/\1/p')
[[ -n $REL ]] || { echo "cannot read Ubuntu release from archive name"; exit 1; }
docker run --rm -i --platform linux/$ARCH --network=bridge \
  -v "$ARCHIVE:/in/bundle.tar.gz:ro" \
  "ubuntu:$REL" bash -s <<'INSIDE'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
printf '#!/bin/sh\nexit 101\n' >/usr/sbin/policy-rc.d; chmod +x /usr/sbin/policy-rc.d   # never start services
apt-get update -qq && apt-get install -y -qq gpg gpgv curl openssl iproute2 procps >/dev/null
mkdir -p /opt && tar -xzf /in/bundle.tar.gz -C /opt && cd /opt/nginx-*
. metadata/build.env
echo ">> installing the currently deployed Ubuntu build ($OLD_NGINX_VERSION)"
apt-get install -y -qq "nginx=$OLD_NGINX_VERSION" "nginx-common=$OLD_NGINX_VERSION" >/dev/null
# minimal systemctl stub: container has no systemd
cat >/usr/local/bin/systemctl <<'EOS'
#!/bin/bash
case "${1:-}" in is-active) exit 3;; is-enabled) echo enabled;; show) echo 0;; *) exit 0;; esac
EOS
mkdir -p /run/systemd/system; chmod +x /usr/local/bin/systemctl
# representative customisation
mkdir -p /etc/nginx/ssl_files; openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=test \
  -keyout /etc/nginx/ssl_files/test.key -out /etc/nginx/ssl_files/test.crt 2>/dev/null; chmod 600 /etc/nginx/ssl_files/test.key
echo "# local customisation" >>/etc/nginx/nginx.conf
before=$(cd /etc && find nginx -type f -exec sha256sum {} + | sort)
echo ">> dry run"; bash scripts/install.sh --dry-run
echo ">> real install"; bash scripts/install.sh --yes --skip-verify
echo ">> checks"
nginx -v 2>&1 | grep -q "nginx/$NGINX_VERSION"
nginx -t
after=$(cd /etc && find nginx -type f -exec sha256sum {} + | sort)
diff <(echo "$before") <(echo "$after") && echo "config + keys byte-identical"
bash scripts/install.sh --yes --skip-verify | grep -q "already installed"
echo ">> rollback"; bash scripts/rollback.sh --yes
[[ $(dpkg-query -W -f='${Version}' nginx) == "$OLD_NGINX_VERSION" ]]
nginx -t
echo "CONTAINER TEST PASSED"
INSIDE
