#!/usr/bin/env bash
# lib.sh - shared helpers. Sourced by builder scripts (in the container) and by the
# installer scripts (on production). Defines functions only; sets no shell options.
# shellcheck shell=bash

# Independent trust anchor: primary key fingerprint(s) of the nginx.org signing key,
# as published on https://nginx.org/en/linux_packages.html. Do not edit casually.
NGINX_KEY_FPRS_PINNED=("573BFD6B3D8FBC641079A6ABABF5BD827BD9BF62")
UBUNTU_KEYRING="/usr/share/keyrings/ubuntu-archive-keyring.gpg"

_ts()  { date '+%Y-%m-%d %H:%M:%S'; }
info() { printf '[%s] INFO  %s\n'  "$(_ts)" "$*"; }
ok()   { printf '[%s] OK    %s\n'  "$(_ts)" "$*"; }
warn() { printf '[%s] WARN  %s\n'  "$(_ts)" "$*" >&2; }
die()  { printf '[%s] FATAL %s\n'  "$(_ts)" "$*" >&2; exit 1; }

require_cmds() {
  local c missing=()
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  ((${#missing[@]} == 0)) || die "required command(s) missing: ${missing[*]}"
}

sha256_of() { sha256sum "$1" | awk '{print $1}'; }

# prepare_keyring ARMORED_KEY OUT_KEYRING
# Follows nginx.org's documented procedure: the downloaded key file must contain the published
# anchor fingerprint (NGINX_KEY_FPRS_PINNED); nginx notes the file also holds the other keys that
# actually sign the repository, so by default ALL keys of the file become the verification keyring.
# STRICT mode: if NGINX_SIGNER_FPRS (space-separated full fingerprints) is set, ONLY those keys are
# exported - use it once you have verified the signer's fingerprint yourself.
# Every key found is printed so the operator can see exactly what is trusted.
prepare_keyring() {
  local key=$1 out=$2 gh present fpr pin_found=0
  gh=$(mktemp -d) && chmod 700 "$gh"
  gpg --homedir "$gh" --batch --quiet --import "$key" 2>/dev/null \
    || { rm -rf "$gh"; die "cannot import signing key file: $key"; }
  present=$(gpg --homedir "$gh" --batch --with-colons --fingerprint 2>/dev/null \
            | awk -F: '$1=="fpr"{print $10}')
  for fpr in "${NGINX_KEY_FPRS_PINNED[@]}"; do
    grep -qx "$fpr" <<<"$present" && pin_found=1
  done
  if ((pin_found == 0)); then
    rm -rf "$gh"
    die "signing key file does not contain the anchor fingerprint (${NGINX_KEY_FPRS_PINNED[*]}) - not the nginx.org key file"
  fi
  local fp e uid d
  while IFS='|' read -r fp e uid; do
    d=never; [[ -n $e ]] && d=$(date -u -d "@$e" +%F 2>/dev/null || echo "$e")
    printf '  key %s  expires %s  %s\n' "$fp" "$d" "$uid" >&2
  done < <(gpg --homedir "$gh" --batch --with-colons --list-keys 2>/dev/null | awk -F: '
    $1=="pub" {e=$7; st=1}
    $1=="fpr" && st==1 {fp=$10; st=2}
    $1=="uid" && st==2 {print fp "|" e "|" $10; st=0}')
  rm -f "$out"
  if [[ -n ${NGINX_SIGNER_FPRS:-} ]]; then
    # shellcheck disable=SC2086
    gpg --homedir "$gh" --batch --export $NGINX_SIGNER_FPRS >"$out" 2>/dev/null
    ok "strict mode: only configured signer key(s) trusted: $NGINX_SIGNER_FPRS"
  else
    gpg --homedir "$gh" --batch --export >"$out" 2>/dev/null
    ok "signing key file accepted (anchor fingerprint present); all keys in it form the keyring"
  fi
  rm -rf "$gh"
  [[ -s $out ]] || die "failed to export signing key(s)"
}

# _release_sha RELEASE_PLAINTEXT PATH -> SHA256 recorded for PATH in the signed Release (empty if none)
_release_sha() {
  awk -v p="$2" '
    { sub(/\r$/, "") }   # nginx.org InRelease uses CRLF line endings
    /^SHA256:/ {s=1; next}
    /^[A-Za-z0-9-]+:/ {s=0}
    s && $3==p {print $1; exit}' "$1"
}

# verify_index_chain LISTS_DIR NGINX_KEYRING VERIFIED_PACKAGES_OUT
# For every *_InRelease in LISTS_DIR: verify its signature (nginx.org -> pinned nginx key,
# everything else -> Ubuntu archive keyring), then require every sibling *_Packages file to
# match the SHA256 recorded in the signed release. Concatenates verified Packages indexes
# into VERIFIED_PACKAGES_OUT.
verify_index_chain() {
  local lists=$1 nkr=$2 out=$3 rel base kr plain f rest path want wantc got n=0 ng=0
  : >"$out"
  shopt -q nullglob && ng=1
  shopt -s nullglob
  for rel in "$lists"/*_InRelease; do
    base=${rel%InRelease}
    case "$(basename "$rel")" in
      nginx.org_*) kr=$nkr ;;
      *)           kr=$UBUNTU_KEYRING ;;
    esac
    [[ -s $kr ]] || die "keyring not found: $kr"
    plain=$(mktemp)
    gpgv --keyring "$kr" --output "$plain" "$rel" >/dev/null 2>&1 \
      || { rm -f "$plain"; die "BAD or untrusted signature on $(basename "$rel") (keyring $kr)"; }
    for f in "$base"*_Packages; do
      rest=${f#"$base"}
      path=${rest//_//}
      got=$(sha256_of "$f")
      want=$(_release_sha "$plain" "$path")
      if [[ -z $want ]]; then
        # Release lists only compressed variants: verify the shipped compressed copy against the
        # signed hash, then require the plain index to be exactly its decompressed content.
        local ext dec
        for ext in gz xz bz2; do
          wantc=$(_release_sha "$plain" "$path.$ext")
          [[ -n $wantc && -f $f.$ext ]] || continue
          [[ $wantc == "$(sha256_of "$f.$ext")" ]] || { rm -f "$plain"; die "signed hash mismatch for $(basename "$f").$ext"; }
          case $ext in gz) dec=gzip ;; xz) dec=xz ;; bz2) dec=bzip2 ;; esac
          command -v "$dec" >/dev/null 2>&1 || { rm -f "$plain"; die "need '$dec' to verify $(basename "$f")"; }
          "$dec" -dc "$f.$ext" 2>/dev/null | cmp -s - "$f" \
            || { rm -f "$plain"; die "$(basename "$f") does not match its signed compressed original"; }
          want=$got; break
        done
      fi
      [[ -n $want ]] || { rm -f "$plain"; die "no signed SHA256 for $path (or .gz/.xz/.bz2) in $(basename "$rel")"; }
      [[ $want == "$got" ]] || { rm -f "$plain"; die "index hash mismatch for $(basename "$f")"; }
      cat "$f" >>"$out"; printf '\n' >>"$out"
      n=$((n + 1))
    done
    ok "signed release verified: $(basename "$rel")"
    rm -f "$plain"
  done
  ((ng)) || shopt -u nullglob
  ((n > 0)) || die "no package indexes were verified in $lists"
}

# verify_debs_in_index VERIFIED_PACKAGES DEB...
# Every .deb must have a SHA256 that appears in a signature-verified Packages index.
verify_debs_in_index() {
  local idx=$1 d h bad=0
  shift
  for d in "$@"; do
    h=$(sha256_of "$d")
    if grep -qixF "SHA256: $h" "$idx"; then
      :
    else
      warn "NOT found in any signed index: $(basename "$d")"; bad=1
    fi
  done
  ((bad == 0)) || die "package authenticity check failed"
  ok "all $# package(s) match signed repository indexes"
}

# analyze_transaction SIM_FILE ALLOWED_REMOVE_REGEX BUNDLED_NAMES_FILE ALLOWED_UPGRADES_FILE [DOWNGRADE_OK_FILE]
# SIM_FILE is the output of `apt-get -s install ...`. Returns 1 if anything unsafe is present.
# Packages named in ALLOWED_UPGRADES_FILE (plus "nginx") may be upgraded; only packages named in
# DOWNGRADE_OK_FILE (rollback use) may be downgraded.
analyze_transaction() {
  local sim=$1 rm_re=$2 bundled=$3 upg=$4 dng=${5:-/dev/null} kind pkg rest old new bad=0
  while read -r kind pkg rest; do
    case $kind in
      Remv)
        if [[ $pkg =~ $rm_re ]]; then info "will REMOVE (allowed): $pkg"
        else warn "unexpected REMOVAL of $pkg"; bad=1; fi ;;
      Inst)
        old=""; new=""
        [[ $rest =~ ^\[([^]]+)\] ]] && old=${BASH_REMATCH[1]}
        [[ $rest =~ \(([^[:space:]]+) ]] && new=${BASH_REMATCH[1]}
        if [[ -n $old ]]; then
          if dpkg --compare-versions "$new" lt "$old"; then
            if grep -qxF "$pkg" "$dng"; then info "will DOWNGRADE (allowed): $pkg $old -> $new"
            else warn "unexpected DOWNGRADE of $pkg $old -> $new"; bad=1; fi
          elif [[ $pkg == nginx ]] || grep -qxF "$pkg" "$upg" || grep -qxF "$pkg" "$dng"; then
            info "will UPGRADE (allowed): $pkg $old -> $new"
          else
            warn "unexpected UPGRADE of $pkg $old -> $new"; bad=1
          fi
        else
          if grep -qxF "$pkg" "$bundled"; then info "will INSTALL (new, bundled): $pkg $new"
          else warn "unexpected NEW package $pkg $new (not in bundle list)"; bad=1; fi
        fi ;;
    esac
  done < <(grep -E '^(Inst|Remv) ' "$sim" || true)
  return "$bad"
}

# Builds apt options that point apt at ONLY the bundled local repo (no network, no host sources).
# make_local_apt STATE_DIR REPO_DIR   -> sets array LOCAL_APT_OPTS
make_local_apt() {
  local state=$1 repo=$2
  mkdir -p "$state/lists/partial" "$state/cache/partial" "$state/empty"
  printf 'deb [trusted=yes] file:%s ./\n' "$repo" >"$state/sources.list"
  LOCAL_APT_OPTS=(
    -o "Dir::Etc::SourceList=$state/sources.list"
    -o "Dir::Etc::SourceParts=$state/empty"
    -o "Dir::Etc::Preferences=/dev/null"
    -o "Dir::Etc::PreferencesParts=$state/empty"
    -o "Dir::State::Lists=$state/lists"
    -o "Dir::Cache::pkgcache="
    -o "Dir::Cache::srcpkgcache="
    -o "APT::Sandbox::User=root"
    -o "APT::Get::List-Cleanup=0"
    -o "Acquire::Languages=none"
    -o "Acquire::AllowInsecureRepositories=true"
    -o "APT::Install-Recommends=false"
    -o "APT::Install-Suggests=false"
    -o "DPkg::Lock::Timeout=120"
  )
}

# read simple KEY=VALUE env file safely (no code execution): load_env FILE
load_env() {
  local f=$1 k v
  [[ -r $f ]] || die "cannot read $f"
  while IFS='=' read -r k v; do
    [[ $k =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
    v=${v#\"}; v=${v%\"}
    printf -v "$k" '%s' "$v"
  done <"$f"
}

# ============================================================================
# Production-side helpers
# ============================================================================
NGINX_BIN=/usr/sbin/nginx
BACKUP_ROOT=/var/backups/nginx-upgrade
LOG_ROOT=/var/log/nginx-upgrade

require_root() { [[ $EUID -eq 0 ]] || die "must run as root"; }

# "pkg version" for every installed nginx-family package
installed_nginx_pkgs() {
  { dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' 'nginx' 'nginx-*' 'libnginx-mod-*' 2>/dev/null || true; } \
    | awk '$1 ~ /^i/ {print $2, $3}'
}
installed_version() { dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true; }
nginx_binary_version() { "$NGINX_BIN" -v 2>&1 | sed -n 's#^nginx version: nginx/\([^ ]*\).*#\1#p'; }

# find_old_deb PKG VERSION BUNDLE_ROOT -> prints path of a matching .deb, else returns 1
find_old_deb() {
  local pkg=$1 ver=$2 root=$3 enc f dir
  enc=${ver//:/%3a}
  for dir in "$root/rollback-packages" /var/cache/apt/archives; do
    for f in "$dir/${pkg}_${enc}_"*.deb; do
      [[ -f $f ]] || continue
      if [[ $(dpkg-deb -f "$f" Package 2>/dev/null) == "$pkg" && $(dpkg-deb -f "$f" Version 2>/dev/null) == "$ver" ]]; then
        printf '%s\n' "$f"; return 0
      fi
    done
  done
  return 1
}

# snapshot_tree DIR OUT_PREFIX -> OUT_PREFIX.meta (path,type,mode,owner,link) and OUT_PREFIX.sha
snapshot_tree() {
  local dir=$1 out=$2
  find "$dir" -printf '%p\t%y\t%m\t%U:%G\t%l\n' 2>/dev/null | LC_ALL=C sort >"$out.meta"
  find "$dir" -type f -exec sha256sum {} + 2>/dev/null | LC_ALL=C sort >"$out.sha"
}

# SSL certificate + key files referenced by the active config, plus everything under ssl_files
list_ssl_files() {
  {
    "$NGINX_BIN" -T 2>/dev/null | awk '
      $1=="ssl_certificate" || $1=="ssl_certificate_key" || $1=="ssl_trusted_certificate" || $1=="ssl_client_certificate" {
        p=$2; sub(/;$/,"",p); gsub(/["'\'']/,"",p); if (p !~ /\$/ && p !~ /^(data|engine):/) print p }'
    if [[ -d /etc/nginx/ssl_files ]]; then find /etc/nginx/ssl_files \( -type f -o -type l \) 2>/dev/null; fi
  } | while read -r p; do
    [[ $p == /* ]] || p="/etc/nginx/$p"
    if [[ -f $p ]]; then echo "$p"; fi
  done | LC_ALL=C sort -u
}
ssl_files_hashes() { list_ssl_files | while read -r f; do printf '%s  %s  %s\n' "$(sha256_of "$f")" "$(stat -c '%a %U:%G' "$f")" "$f"; done; }

# TCP ports where nginx has an ssl listener, derived from the effective config
ssl_listen_ports() {
  "$NGINX_BIN" -T 2>/dev/null | awk '
    $1=="listen" { tok=$2; gsub(/;/,"",tok); ssl=0
      for(i=3;i<=NF;i++) if ($i=="ssl" || $i=="ssl;") ssl=1
      if (ssl) { n=split(tok,a,":"); p=a[n]; if (p ~ /^[0-9]+$/) print p } }' | sort -un
}
# addresses (ip:port) nginx is actually listening on
listening_ports() { ss -Hlntp 2>/dev/null | awk '/"nginx"/ {n=split($4,a,":"); print a[n]}' | sort -un; }

# tls_probe PORT PROTOFLAG -> 0 if a handshake with that protocol succeeds
tls_probe() {
  local port=$1 flag=$2
  timeout 15 openssl s_client -connect "127.0.0.1:$port" "$flag" </dev/null 2>&1 \
    | grep -Eq 'Cipher is [A-Za-z0-9]|Cipher +: [A-Za-z][A-Za-z0-9_-]+'
}
tls_fingerprint() {
  timeout 15 openssl s_client -connect "127.0.0.1:$1" ${2:+-servername "$2"} </dev/null 2>/dev/null \
    | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//'
}
tls_summary_line() { # PORT -> "port tls1.2=ok|no tls1.3=ok|no fp=..."
  local p=$1 a=no b=no
  tls_probe "$p" -tls1_2 && a=ok
  tls_probe "$p" -tls1_3 && b=ok
  printf '%s tls1.2=%s tls1.3=%s fp=%s\n' "$p" "$a" "$b" "$(tls_fingerprint "$p")"
}

# read_urls FILE -> lines "URL EXPECTED IP" (EXPECTED/IP may be '-')
read_urls() {
  local f=$1 u e i
  [[ -s $f ]] || return 0
  while read -r u e i _; do
    [[ -z $u || $u == \#* ]] && continue
    printf '%s %s %s\n' "$u" "${e:--}" "${i:--}"
  done <"$f"
}
probe_url() { # URL [IP|-] -> HTTP status (000 on connection failure)
  local url=$1 ip=${2:--} rest hostport host port code args=()
  rest=${url#*://}; hostport=${rest%%/*}; host=${hostport%%:*}
  if [[ $hostport == *:* ]]; then port=${hostport##*:}; elif [[ $url == https://* ]]; then port=443; else port=80; fi
  [[ $ip != - ]] && args+=(--resolve "$host:$port:$ip")
  code=$(curl -sk --noproxy '*' --max-time 15 -o /dev/null -w '%{http_code}' "${args[@]}" "$url" 2>/dev/null || true)
  printf '%s\n' "${code:-000}"
}
url_host_matches_cert() { # URL IP|- -> 0 if the served certificate matches the URL host
  local url=$1 ip=${2:--} rest hostport host port target
  rest=${url#*://}; hostport=${rest%%/*}; host=${hostport%%:*}
  if [[ $hostport == *:* ]]; then port=${hostport##*:}; else port=443; fi
  target=${ip}; [[ $ip == - ]] && target=$host
  timeout 15 openssl s_client -connect "$target:$port" -servername "$host" </dev/null 2>/dev/null \
    | openssl x509 -noout -checkhost "$host" 2>/dev/null | grep -q 'does match'
}

latest_backup_dir() { find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | LC_ALL=C sort | tail -1; }

# external_config_files -> absolute paths OUTSIDE /etc/nginx that the active config depends on
# (certs, keys, dhparam, htpasswd, absolute includes). Uses the running config (nginx -T).
external_config_files() {
  "$NGINX_BIN" -T 2>/dev/null | awk '
    $1 ~ /^(ssl_certificate|ssl_certificate_key|ssl_trusted_certificate|ssl_client_certificate|ssl_dhparam|ssl_password_file|ssl_session_ticket_key|auth_basic_user_file|auth_jwt_key_file|include|load_module)$/ {
      p=$2; sub(/;$/,"",p); gsub(/["'\'']/,"",p)
      if (p ~ /^\// && p !~ /^\/etc\/nginx\// && p !~ /[$*?\[]/) print p }' | LC_ALL=C sort -u | while read -r p; do
    if [[ -f $p ]]; then printf '%s\n' "$p"; fi
  done
}
# an interrupted (never finished) upgrade leaves STATUS=IN-PROGRESS in its backup dir
incomplete_backup_dir() {
  local d
  for d in "$BACKUP_ROOT"/*/; do
    [[ -f ${d}STATUS ]] && grep -q '^IN-PROGRESS' "${d}STATUS" && { printf '%s\n' "${d%/}"; return 0; }
  done
  return 1
}

# ---- systemd awareness -------------------------------------------------------------------------------
# On hosts/containers where systemd is not the running init, `systemctl` either does not exist or fails with
# "System has not been booted with systemd". Instead of warnings and empty values, this wrapper falls back to
# process checks and the SysV `service` command, so every script can keep calling `systemctl` unchanged.
have_systemd() { [[ -d /run/systemd/system ]] && command systemctl --version >/dev/null 2>&1; }
systemctl() {
  if have_systemd; then command systemctl "$@"; return; fi
  local a=() x cmd=""
  for x in "$@"; do case $x in --*) a+=("$x") ;; *) [[ -z $cmd ]] && cmd=$x ;; esac; done
  case $cmd in
    is-active)  if pgrep -x nginx >/dev/null 2>&1; then [[ " $* " == *" --quiet "* ]] || echo active; return 0
                else [[ " $* " == *" --quiet "* ]] || echo inactive; return 3; fi ;;
    is-enabled) echo unknown; return 1 ;;
    show)       [[ " $* " == *MainPID* ]] && echo 0; return 0 ;;
    start|restart|stop) command -v service >/dev/null 2>&1 && service nginx "$cmd" >/dev/null 2>&1 || true; return 0 ;;
    *)          return 0 ;;   # daemon-reload, enable, disable, cat: nothing to do without systemd
  esac
}
# one-word service state for reports
nginx_state() {
  local st; st=$(systemctl is-active nginx 2>/dev/null || true)
  [[ -n $st ]] || st=unknown
  if have_systemd; then printf '%s' "$st"; else printf '%s (systemd not running)' "$st"; fi
}
