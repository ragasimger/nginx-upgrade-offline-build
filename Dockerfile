# Offline package builder - runs on UAT, produces the production bundle.
# The base image is the SAME Ubuntu release as the production server, so dependency resolution matches it.
# Target Ubuntu release = the release running on the production server (build arg).
ARG UBUNTU_VERSION=26.04
FROM ubuntu:${UBUNTU_VERSION}

ENV DEBIAN_FRONTEND=noninteractive \
    LC_ALL=C.UTF-8

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg gpgv dpkg-dev apt-utils xz-utils tar gzip jq \
 && rm -f /etc/apt/apt.conf.d/docker-clean /etc/apt/apt.conf.d/docker-gzip-indexes \
 && rm -rf /var/lib/apt/lists/*

COPY builder/   /opt/builder/
COPY installer/ /opt/installer/
COPY config/    /opt/config/
RUN chmod -R a+rX /opt && chmod +x /opt/builder/*.sh /opt/installer/*.sh

WORKDIR /work
ENTRYPOINT ["/opt/builder/build.sh"]
