# nginx offline upgrade bundle

Contents: signed-and-verified official nginx.org stable `.deb` packages, their dependencies,
the exact previous Ubuntu packages (for rollback), the signed repository indexes, and the scripts.
Nothing here needs internet access.

```
bash scripts/preflight.sh          # read-only checks (safe to run any time)
bash scripts/install.sh --dry-run  # + simulates the package transaction; changes nothing
bash scripts/install.sh            # upgrade (asks you to type YES; use --yes for unattended)
bash scripts/verify.sh             # post-install health/TLS/endpoint checks
bash scripts/rollback.sh           # restore previous version + config from the latest backup
```

* Run as root, from a root-owned directory (extract with `tar -xzf` as root).
* Backups, logs and reports: `/var/backups/nginx-upgrade/<timestamp>/`, `/var/log/nginx-upgrade/`.
* Put the real middleware URLs in `verify-urls.txt` BEFORE building (see project README) so the
  installer can compare endpoint behaviour before and after.
* Plan a maintenance window: the package swap restarts nginx (a short interruption).
