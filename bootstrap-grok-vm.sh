#!/usr/bin/env bash
# bootstrap-grok-vm.sh - prepare a new Grok VM to join the dxr-fabric overlay.
#
# Zero secrets: this script contains no tokens, keys, certificates, or internal
# addresses. The host private key is generated locally on the VM and never
# leaves it. Certificates are issued by the fabric operator
# (devcloudbot-dc-support) and supplied later to the "activate" phase.
#
# Phases:
#   prepare   (default) install prerequisites + dxr, create the fabric layout,
#             generate the local host key + CSR, print a handoff summary.
#   activate  after the operator returns the issued cert bundle + parameters,
#             install them, write the dialer launcher + supervisord program,
#             create dcr0, start dxr-fabric, and report status.
#   status    read-only status report.
#
# Run as the unprivileged VM user (e.g. "box"); sudo is used where root is
# required (apt, /usr/local/bin, supervisord config, dcr0 creation).
set -euo pipefail

DXR_BASE="${DXR_RELEASE_BASE:-https://github.com/devcloud-dev/dxr-releases/releases/latest/download}"
DXR_BIN=/usr/local/bin/dxr
RUN_USER="${SUDO_USER:-$(id -un)}"
RUN_HOME="$(getent passwd "$RUN_USER" | cut -d: -f6)"
[ -n "$RUN_HOME" ] || RUN_HOME="$HOME"

FABRIC_DIR="${DXR_FABRIC_DIR:-$RUN_HOME/.local/share/devopsx/fabric}"
LOG_DIR="${DXR_FABRIC_LOG_DIR:-/workspace/dxr-fabric}"
SUP_CONF_DIR="${DXR_FABRIC_SUPERVISOR_CONF_DIR:-/workspace/supervisor/conf.d}"
SUP_MAIN="${DXR_FABRIC_SUPERVISORD_CONF:-/etc/supervisor/supervisord.conf}"
NET_RUN_DIR=/run/devopsx/fabric-net
TUN_DEV=dcr0
SESSION="${DXR_FABRIC_SESSION:-devcloud-fabric}"

HOST="${DXR_FABRIC_HOST:-}"
REALM="${DXR_FABRIC_REALM:-}"
AUTHORITY_ENDPOINT="${DXR_FABRIC_AUTHORITY_ENDPOINT:-}"
SERVER_NAME="${DXR_FABRIC_SERVER_NAME:-}"
PEER_HOST="${DXR_FABRIC_PEER_HOST:-}"
ADDRESS="${DXR_FABRIC_ADDRESS:-}"
PEER_CIDR="${DXR_FABRIC_PEER_CIDR:-}"
PEER_CIDRS="${DXR_FABRIC_PEER_CIDRS:-}"
HOST_ID="${DXR_FABRIC_HOST_ID:-}"
BUNDLE=""; CERT_DIR=""
NO_APT=0; NO_DXR=0; UPDATE_DXR=0; NO_START=0

log()  { printf '%s\n' "bootstrap-grok-vm: $*"; }
warn() { printf '%s\n' "bootstrap-grok-vm: warning: $*" >&2; }
die()  { printf '%s\n' "bootstrap-grok-vm: error: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
bootstrap-grok-vm.sh - bootstrap a new Grok VM onto dxr-fabric (zero secrets)

USAGE
  bootstrap-grok-vm.sh [prepare] [options]      Phase 1 (default)
  bootstrap-grok-vm.sh activate [options]       Phase 2 (after cert issuance)
  bootstrap-grok-vm.sh status                   Read-only status
  bootstrap-grok-vm.sh --help

PHASE 1: prepare
  1. Check /dev/net/tun and prerequisites (curl, tar, sha256sum, jq, ip,
     openssl, supervisord, sshd); install missing apt packages with sudo
     unless --no-apt.
  2. Download dxr-linux-x86_64.tar.gz + SHA256SUMS from
     https://github.com/devcloud-dev/dxr-releases/releases/latest/download,
     verify, install /usr/local/bin/dxr (skipped if present unless --update-dxr).
  3. Create the fabric layout (0700):
       ~/.local/share/devopsx/fabric/   keys, CSR, certs, mesh config, launcher
       /workspace/dxr-fabric/           logs
       /workspace/supervisor/conf.d/    supervisord programs
     and make sure supervisord includes /workspace/supervisor/conf.d/*.conf
     (works without systemd; PID 1 may be tini).
  4. Generate a local P-256 host key (<host>-key.pem, 0600) and CSR
     (<host>.csr, CN=<host>) if absent, then print a handoff summary with the
     CSR for devcloudbot-dc-support, which enrolls the host on the fabric
     authority, issues the certificate chain + CA bundle, assigns the overlay
     address, and grants ACLs.

  prepare options:
    --host <name>     fabric host name (default: short hostname)
    --realm <realm>   realm the operator should enroll into (recorded only)
    --no-apt          do not install missing apt packages
    --no-dxr          do not download/install dxr
    --update-dxr      reinstall the latest dxr even if present

PHASE 2: activate
  1. Install the issued bundle from --bundle <tar.gz> or --cert-dir <dir>
     (or use files already placed in the fabric directory). Required:
       <host>-chain.pem   issued host certificate chain (leaf + issuer)
       fleet-root.pem     fabric root CA bundle
     The private key stays the one generated in prepare.
  2. Write <host>.toml (mesh config), run-dialer.sh and
     /workspace/supervisor/conf.d/dxr-fabric.conf (same shape as the
     reference Grok VM dialer).
  3. Create the persistent dcr0 tun device as root
     (dxr fabric mesh net reconcile --config <host>.toml).
  4. Start/reload supervisord, start dxr-fabric, print status
     (supervisorctl status dxr-fabric, ip addr show dcr0,
      dxr fabric lane status, dxr fabric route show).

  activate options (or environment variable):
    --host <name>                  fabric host name (DXR_FABRIC_HOST)
    --authority-endpoint <h:p>     dial address of the fabric authority,
                                   e.g. <authority-host>:4433 or an IP:port
                                   (DXR_FABRIC_AUTHORITY_ENDPOINT)
    --server-name <name>           TLS server name / SNI of the authority,
                                   e.g. authority.fabric.example
                                   (DXR_FABRIC_SERVER_NAME)
    --peer-host <name>             authority host name in the mesh config
                                   (DXR_FABRIC_PEER_HOST; default: first label
                                   of --server-name)
    --address <ip>[/32]            this VM's overlay address
                                   (DXR_FABRIC_ADDRESS)
    --peer-cidr <ip>[/32]          authority overlay address
                                   (DXR_FABRIC_PEER_CIDR)
    --peer-cidrs <a/32,b/32>       other overlay peers to route (optional)
                                   (DXR_FABRIC_PEER_CIDRS)
    --host-id <uuid>               enrolled host id, recorded for reference
                                   (DXR_FABRIC_HOST_ID)
    --realm <realm>                recorded for reference (DXR_FABRIC_REALM)
    --bundle <tar.gz>              cert bundle from the operator
    --cert-dir <dir>               directory holding the issued files
    --no-start                     write config only; do not touch dcr0 or
                                   supervisord

  Example:
    bootstrap-grok-vm.sh activate --host vm3 \
      --bundle /tmp/vm3-fabric-bundle.tar.gz \
      --authority-endpoint <authority-host>:4433 \
      --server-name authority.fabric.example \
      --address <overlay-ip> --peer-cidr <authority-overlay-ip>

PATH OVERRIDES (testing)
  DXR_FABRIC_DIR, DXR_FABRIC_LOG_DIR, DXR_FABRIC_SUPERVISOR_CONF_DIR,
  DXR_FABRIC_SUPERVISORD_CONF, DXR_RELEASE_BASE
EOF
}

as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo -n "$@"; fi; }
as_user() {
  if [ "$(id -un)" = "$RUN_USER" ]; then "$@"
  elif [ "$(id -u)" -eq 0 ]; then runuser -u "$RUN_USER" -- "$@"
  else sudo -n -u "$RUN_USER" -- "$@"; fi
}
valid_name() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }
cidr32() { case "$1" in */*) printf '%s' "$1" ;; *) printf '%s/32' "$1" ;; esac; }
valid_ipv4() { [[ "${1%%/*}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

default_host() {
  if [ -z "$HOST" ]; then HOST="$(hostname -s 2>/dev/null || hostname)"; fi
  valid_name "$HOST" || die "invalid host name '$HOST' (use --host)"
}

key_file()   { printf '%s/%s-key.pem' "$FABRIC_DIR" "$HOST"; }
csr_file()   { printf '%s/%s.csr' "$FABRIC_DIR" "$HOST"; }
chain_file() { printf '%s/%s-chain.pem' "$FABRIC_DIR" "$HOST"; }
ca_file()    { printf '%s/fleet-root.pem' "$FABRIC_DIR"; }
toml_file()  { printf '%s/%s.toml' "$FABRIC_DIR" "$HOST"; }

# ---------------------------------------------------------------- prepare
check_prereqs() {
  log "[1/4] prerequisites"
  if [ -c /dev/net/tun ]; then log "  /dev/net/tun: present"
  else warn "/dev/net/tun missing; the fabric tun device dcr0 cannot be created"; fi

  local missing_pkgs=()
  need() { # need <command> <package> [extra path]
    if command -v "$1" >/dev/null 2>&1 || { [ -n "${3:-}" ] && [ -x "$3" ]; }; then return; fi
    missing_pkgs+=("$2")
  }
  need curl curl
  need tar tar
  need sha256sum coreutils
  need jq jq
  need ip iproute2
  need openssl openssl
  need supervisord supervisor
  need sshd openssh-server /usr/sbin/sshd
  if [ "${#missing_pkgs[@]}" -eq 0 ]; then log "  packages: all present"; return; fi
  log "  missing packages: ${missing_pkgs[*]}"
  if [ "$NO_APT" -eq 1 ]; then warn "--no-apt set; continuing without installing them"; return; fi
  export DEBIAN_FRONTEND=noninteractive
  as_root apt-get update -qq || warn "apt-get update failed"
  as_root apt-get install -y -qq --no-install-recommends "${missing_pkgs[@]}" \
    || die "apt-get install failed: ${missing_pkgs[*]}"
}

install_dxr() {
  log "[2/4] dxr binary"
  if [ "$NO_DXR" -eq 1 ]; then log "  skipped (--no-dxr)"; return; fi
  if [ -x "$DXR_BIN" ] && [ "$UPDATE_DXR" -eq 0 ]; then
    log "  present: $("$DXR_BIN" --version 2>/dev/null || echo "$DXR_BIN")"; return
  fi
  local tmp; tmp="$(mktemp -d)"
  (
    cd "$tmp"
    curl -fsSLO "$DXR_BASE/dxr-linux-x86_64.tar.gz"
    curl -fsSLO "$DXR_BASE/SHA256SUMS"
    sha256sum -c --ignore-missing SHA256SUMS
    tar -xzf dxr-linux-x86_64.tar.gz
    ./dxr --version >/dev/null
  ) || { rm -rf "$tmp"; die "dxr download/verify failed"; }
  as_root install -m 0755 "$tmp/dxr" "$DXR_BIN"
  rm -rf "$tmp"
  log "  installed: $("$DXR_BIN" --version)"
}

ensure_supervisor_include() {
  as_root mkdir -p "$SUP_CONF_DIR"
  as_root chown "$RUN_USER" "$SUP_CONF_DIR" 2>/dev/null || true
  if [ ! -f "$SUP_MAIN" ]; then
    if [ "$NO_APT" -eq 0 ] && command -v supervisord >/dev/null 2>&1; then
      warn "$SUP_MAIN not found"
    fi
    return
  fi
  if grep -Eq "^[[:space:]]*files[[:space:]]*=.*$(printf '%s' "$SUP_CONF_DIR" | sed 's/[.[*^$]/\\&/g')/\*\.conf" "$SUP_MAIN"; then
    log "  supervisord includes $SUP_CONF_DIR/*.conf"
  else
    printf '\n[include]\nfiles = %s/*.conf\n' "$SUP_CONF_DIR" | as_root tee -a "$SUP_MAIN" >/dev/null
    log "  added include of $SUP_CONF_DIR/*.conf to $SUP_MAIN"
  fi
}

setup_layout() {
  log "[3/4] fabric layout"
  as_user mkdir -p "$RUN_HOME/.local/share/devopsx"
  as_user chmod 0700 "$RUN_HOME/.local/share/devopsx" 2>/dev/null || true
  as_user mkdir -p "$FABRIC_DIR"
  as_user chmod 0700 "$FABRIC_DIR"
  as_user mkdir -p "$LOG_DIR"
  ensure_supervisor_include
  log "  fabric dir: $FABRIC_DIR (mode $(stat -c %a "$FABRIC_DIR"))"
}

generate_identity() {
  log "[4/4] local host identity"
  local key csr; key="$(key_file)"; csr="$(csr_file)"
  if [ -f "$key" ]; then
    log "  host key exists, keeping it: $key"
  else
    ( umask 077; as_user openssl ecparam -name prime256v1 -genkey -noout -out "$key" )
    log "  generated P-256 host key: $key"
  fi
  as_user chmod 0600 "$key"
  if [ -f "$csr" ]; then
    log "  CSR exists, keeping it: $csr"
  else
    as_user openssl req -new -key "$key" -subj "/CN=$HOST" -out "$csr"
    log "  generated CSR: $csr"
  fi
  as_user chmod 0644 "$csr"
  openssl req -in "$csr" -noout -verify >/dev/null 2>&1 || die "CSR self-signature check failed: $csr"
  local a b
  a="$(openssl req -in "$csr" -noout -pubkey | sha256sum | cut -d' ' -f1)"
  b="$(as_user openssl pkey -in "$key" -pubout | sha256sum | cut -d' ' -f1)"
  [ "$a" = "$b" ] || die "CSR public key does not match $key"
}

tun_status() { if [ -c /dev/net/tun ]; then echo present; else echo MISSING; fi; }

print_handoff() {
  local csr; csr="$(csr_file)"
  cat <<EOF

================ dxr-fabric handoff for devcloudbot-dc-support ================
phase:               prepare (complete)
hostname:            $(hostname)
fabric host name:    $HOST
realm:               ${REALM:-<realm, e.g. platform>}
box user:            $RUN_USER (uid $(id -u "$RUN_USER"))
/dev/net/tun:        $(tun_status)
dxr:                 $( [ -x "$DXR_BIN" ] && "$DXR_BIN" --version 2>/dev/null || echo "not installed")
supervisord:         $(command -v supervisord >/dev/null 2>&1 && supervisord --version 2>/dev/null || echo missing)$(pgrep -x supervisord >/dev/null 2>&1 && echo " (running)" || echo " (not running)")
fabric dir:          $FABRIC_DIR
host private key:    $(key_file) (mode $(stat -c %a "$(key_file)"); stays on this VM, do not copy)
CSR:                 $csr
CSR sha256:          $(sha256sum "$csr" | cut -d' ' -f1)
target cert paths:   $(chain_file)
                     $(ca_file)

----- CSR (public; safe to share) -----
$(cat "$csr")
-------------------------------------

Operator steps (devcloudbot-dc-support), on the fabric authority as root:
  1. Copy the CSR above to the authority, e.g. /tmp/$HOST-enroll.csr
  2. dxr fabric host enroll --realm <realm> --host $HOST \\
       --request-id <new-uuid> --csr /tmp/$HOST-enroll.csr --lane mesh \\
       --addr <overlay-ip>
     (use "dxr fabric host reenroll" if the host name already exists)
  3. From the JSON result, save the issued chain (chain_pem) as
     $HOST-chain.pem and the fleet root CA as fleet-root.pem; bundle them:
       tar -czf $HOST-fabric-bundle.tar.gz $HOST-chain.pem fleet-root.pem
  4. Allow the new host on the authority (allowed host ids) and add its
     overlay /32 to the authority mesh peer_cidrs, then add ACL grants with
     dxr fabric acl grant as required.
  5. Place the bundle on this VM and run:
       bootstrap-grok-vm.sh activate --host $HOST \\
         --bundle /tmp/$HOST-fabric-bundle.tar.gz \\
         --authority-endpoint <authority-host>:4433 \\
         --server-name <authority-server-name> \\
         --address <overlay-ip> --peer-cidr <authority-overlay-ip>
===============================================================================
EOF
}

do_prepare() {
  default_host
  check_prereqs
  install_dxr
  setup_layout
  generate_identity
  print_handoff
}

# --------------------------------------------------------------- activate
install_bundle() {
  local src="" tmp=""
  if [ -n "$BUNDLE" ]; then
    [ -f "$BUNDLE" ] || die "bundle not found: $BUNDLE"
    tmp="$(mktemp -d)"; tar -xzf "$BUNDLE" -C "$tmp" || die "cannot extract $BUNDLE"
    src="$tmp"
  elif [ -n "$CERT_DIR" ]; then
    [ -d "$CERT_DIR" ] || die "cert dir not found: $CERT_DIR"
    src="$CERT_DIR"
  fi
  if [ -n "$src" ]; then
    local chain="" ca="" f
    for f in "$src/$HOST-chain.pem" "$src/chain.pem" "$src/$HOST-fullchain.pem"; do
      [ -f "$f" ] && { chain="$f"; break; }
    done
    if [ -z "$chain" ]; then
      chain="$(find "$src" -maxdepth 2 -type f -name '*-chain.pem' | head -n1)"
    fi
    for f in "$src/fleet-root.pem" "$src/ca.pem" "$src/root.pem"; do
      [ -f "$f" ] && { ca="$f"; break; }
    done
    [ -n "$chain" ] || die "bundle has no host chain PEM (<host>-chain.pem)"
    [ -n "$ca" ] || die "bundle has no CA PEM (fleet-root.pem)"
    if find "$src" -maxdepth 2 -type f -name '*-key.pem' | grep -q .; then
      warn "bundle contains a private key file; ignoring it (the local prepare key is used)"
    fi
    as_user install -m 0644 "$chain" "$(chain_file)"
    as_user install -m 0644 "$ca" "$(ca_file)"
    [ -n "$tmp" ] && rm -rf "$tmp"
    log "  installed chain and CA from ${BUNDLE:-$CERT_DIR}"
  fi
}

validate_material() {
  local key csr chain ca; key="$(key_file)"; csr="$(csr_file)"; chain="$(chain_file)"; ca="$(ca_file)"
  [ -f "$key" ] || die "host key missing: $key (run prepare first)"
  [ -f "$chain" ] || die "host chain missing: $chain (pass --bundle or --cert-dir)"
  [ -f "$ca" ] || die "CA bundle missing: $ca (pass --bundle or --cert-dir)"
  as_user chmod 0600 "$key"
  local mode; mode="$(stat -c %a "$key")"
  [ "$mode" = "600" ] || die "host key $key has mode $mode, expected 600"
  grep -q 'BEGIN CERTIFICATE' "$chain" || die "$chain is not a PEM certificate"
  grep -q 'BEGIN CERTIFICATE' "$ca" || die "$ca is not a PEM certificate"
  grep -q 'PRIVATE KEY' "$chain" "$ca" && die "certificate file contains a private key"
  local a b
  a="$(openssl x509 -in "$chain" -noout -pubkey | sha256sum | cut -d' ' -f1)"
  b="$(as_user openssl pkey -in "$key" -pubout | sha256sum | cut -d' ' -f1)"
  [ "$a" = "$b" ] || die "issued certificate does not match the local host key $key"
  openssl verify -CAfile "$ca" -untrusted "$chain" "$chain" >/dev/null 2>&1 \
    || warn "could not verify $chain against $ca with openssl (continuing; dxr validates at runtime)"
  openssl x509 -in "$chain" -noout -checkend 0 >/dev/null 2>&1 || die "issued certificate is expired"
  log "  cert material OK: chain=$(grep -c 'BEGIN CERTIFICATE' "$chain") cert(s), key mode $mode"
  : "$csr"
}

load_params_file() {
  local p="$FABRIC_DIR/activate.env"
  [ -f "$p" ] || return 0
  local v saved
  for v in HOST REALM AUTHORITY_ENDPOINT SERVER_NAME PEER_HOST ADDRESS PEER_CIDR PEER_CIDRS HOST_ID; do
    if [ -z "${!v}" ]; then
      saved="$(sed -n "s/^DXR_FABRIC_${v}='\(.*\)'\$/\1/p" "$p" | head -n1)"
      printf -v "$v" '%s' "$saved"
    fi
  done
}

save_params() {
  local p="$FABRIC_DIR/activate.env"
  as_user tee "$p" >/dev/null <<EOF
# Written by bootstrap-grok-vm.sh activate (no secrets).
DXR_FABRIC_HOST='$HOST'
DXR_FABRIC_REALM='$REALM'
DXR_FABRIC_HOST_ID='$HOST_ID'
DXR_FABRIC_AUTHORITY_ENDPOINT='$AUTHORITY_ENDPOINT'
DXR_FABRIC_SERVER_NAME='$SERVER_NAME'
DXR_FABRIC_PEER_HOST='$PEER_HOST'
DXR_FABRIC_ADDRESS='$ADDRESS'
DXR_FABRIC_PEER_CIDR='$PEER_CIDR'
DXR_FABRIC_PEER_CIDRS='$PEER_CIDRS'
EOF
  as_user chmod 0600 "$p"
}

write_configs() {
  local toml launcher conf peers_toml="" p
  toml="$(toml_file)"; launcher="$FABRIC_DIR/run-dialer.sh"; conf="$SUP_CONF_DIR/dxr-fabric.conf"
  ADDRESS="$(cidr32 "$ADDRESS")"; PEER_CIDR="$(cidr32 "$PEER_CIDR")"
  if [ -n "$PEER_CIDRS" ]; then
    local IFS=,
    for p in $PEER_CIDRS; do
      [ -n "$p" ] || continue
      valid_ipv4 "$p" || die "invalid --peer-cidrs entry: $p"
      peers_toml="$peers_toml${peers_toml:+, }\"$(cidr32 "$p")\""
    done
  fi
  as_user tee "$toml" >/dev/null <<EOF
schema = "dxr.fabric-mesh-host/v1"
host = "$HOST"
enabled = true
role = "dialer"
underlay_endpoint = ""
server_name = "$SERVER_NAME"
peer_endpoint = "$SERVER_NAME:${AUTHORITY_ENDPOINT##*:}"
peer_host = "$PEER_HOST"

[tunnel]
enabled = true
ownership = "fabric_persistent_external"
mode = "tun"
mtu = 1180
device_name = "$TUN_DEV"
address_cidr = "$ADDRESS"
peer_cidr = "$PEER_CIDR"
peer_cidrs = [$peers_toml]
route_source = "${ADDRESS%%/*}"
owner_uid = $(id -u "$RUN_USER")
ownership_marker = "$NET_RUN_DIR/$TUN_DEV.json"
EOF
  as_user chmod 0644 "$toml"

  as_user tee "$launcher" >/dev/null <<EOF
#!/bin/bash
# $HOST dxr-fabric peer dialer launcher (supervisord, runs as user $RUN_USER).
# Generated by bootstrap-grok-vm.sh. dcr0 + $NET_RUN_DIR/dcr0.json are
# pre-created by root (persistent tun, owner $RUN_USER).
set -u
D=$FABRIC_DIR
export HOME=$RUN_HOME
export PATH=$RUN_HOME/.local/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
if ! ip link show $TUN_DEV >/dev/null 2>&1 || [ ! -f $NET_RUN_DIR/$TUN_DEV.json ]; then
  echo "$TUN_DEV or ownership marker missing; recreate with root: dxr fabric mesh net reconcile --config $toml" >&2
  exit 1
fi
export DEVOPSX_FABRIC_LOCAL_HOST=$HOST
export DEVOPSX_FABRIC_MESH_CONFIG=$toml
export DEVOPSX_QUIC_IMPL=quinn
export DEVOPSX_QUIC_FAILFAST=1
export DEVOPSX_QUIC_DATAGRAMS_ENABLE=1
export DEVOPSX_QUIC_MAX_DGRAM_SIZE=1200
export DEVOPSX_QUIC_ALPN_LIST=devopsx/1,devopsx-fabric/1
export DEVOPSX_QUIC_BIND_ON_SESSION=$SESSION
export DEVOPSX_FABRIC_QUIC_CERT=$(chain_file)
export DEVOPSX_FABRIC_QUIC_KEY=$(key_file)
export DEVOPSX_FABRIC_CLIENT_CERT=$(chain_file)
export DEVOPSX_FABRIC_CLIENT_KEY=$(key_file)
export DEVOPSX_FABRIC_SERVER_CA=$(ca_file)
export DEVOPSX_FABRIC_SERVER_NAME=$SERVER_NAME
export DEVOPSX_FABRIC_DIAL_ENDPOINT=$AUTHORITY_ENDPOINT
DXR_BIN=$DXR_BIN
[ -x "\$DXR_BIN" ] || DXR_BIN=$RUN_HOME/.local/bin/dxr
exec "\$DXR_BIN" control-server --session $SESSION
EOF
  as_user chmod 0755 "$launcher"

  as_root mkdir -p "$SUP_CONF_DIR" "$LOG_DIR"
  as_root tee "$conf" >/dev/null <<EOF
[program:dxr-fabric]
command=$launcher
directory=$FABRIC_DIR
user=$RUN_USER
autostart=true
autorestart=true
startsecs=5
stopsignal=TERM
stopwaitsecs=20
stdout_logfile=$LOG_DIR/box-dialer.log
stdout_logfile_maxbytes=50MB
stderr_logfile=$LOG_DIR/box-dialer.err.log
stderr_logfile_maxbytes=50MB
EOF
  as_root chmod 0644 "$conf"
  log "  wrote $toml, $launcher, $conf"
}

setup_dcr0() {
  as_root mkdir -p "$NET_RUN_DIR"
  as_root "$DXR_BIN" fabric mesh net reconcile --config "$(toml_file)"
  ip link show "$TUN_DEV" >/dev/null 2>&1 || die "$TUN_DEV was not created"
  log "  $TUN_DEV ready"
}

start_supervisor() {
  ensure_supervisor_include
  if ! as_root supervisorctl -c "$SUP_MAIN" pid >/dev/null 2>&1; then
    log "  starting supervisord"
    as_root supervisord -c "$SUP_MAIN" || true
    sleep 2
  fi
  as_root supervisorctl -c "$SUP_MAIN" reread >/dev/null || true
  as_root supervisorctl -c "$SUP_MAIN" update >/dev/null || true
  if as_root supervisorctl -c "$SUP_MAIN" status dxr-fabric 2>/dev/null | grep -q RUNNING; then
    as_root supervisorctl -c "$SUP_MAIN" restart dxr-fabric
  else
    as_root supervisorctl -c "$SUP_MAIN" start dxr-fabric || true
  fi
}

show_status() {
  echo
  echo "== supervisorctl status dxr-fabric =="
  as_root supervisorctl -c "$SUP_MAIN" status dxr-fabric 2>&1 || true
  echo "== ip addr show $TUN_DEV =="
  ip addr show "$TUN_DEV" 2>&1 || true
  echo "== dxr fabric lane status =="
  as_user env HOME="$RUN_HOME" "$DXR_BIN" fabric lane status 2>&1 || true
  echo "== dxr fabric route show =="
  as_user env HOME="$RUN_HOME" "$DXR_BIN" fabric route show 2>&1 || true
}

do_activate() {
  load_params_file
  default_host
  [ -n "$AUTHORITY_ENDPOINT" ] || die "--authority-endpoint <authority-host>:4433 is required"
  [[ "$AUTHORITY_ENDPOINT" =~ :[0-9]+$ ]] || die "--authority-endpoint must be host:port"
  if [ -z "$SERVER_NAME" ]; then
    SERVER_NAME="${AUTHORITY_ENDPOINT%:*}"
    valid_ipv4 "$SERVER_NAME" && die "--server-name is required when --authority-endpoint is an IP"
  fi
  [ -n "$PEER_HOST" ] || PEER_HOST="${SERVER_NAME%%.*}"
  [ -n "$ADDRESS" ] || die "--address <overlay-ip> is required"
  [ -n "$PEER_CIDR" ] || die "--peer-cidr <authority-overlay-ip> is required"
  valid_ipv4 "$ADDRESS" || die "invalid --address: $ADDRESS"
  valid_ipv4 "$PEER_CIDR" || die "invalid --peer-cidr: $PEER_CIDR"
  for v in "$SERVER_NAME" "$PEER_HOST" "$AUTHORITY_ENDPOINT"; do
    [[ "$v" =~ ^[A-Za-z0-9._:-]+$ ]] || die "invalid parameter value: $v"
  done
  [ -x "$DXR_BIN" ] || die "$DXR_BIN missing (run prepare first)"

  log "[1/4] certificate bundle"
  as_user mkdir -p "$FABRIC_DIR"; as_user chmod 0700 "$FABRIC_DIR"
  install_bundle
  validate_material
  log "[2/4] configuration"
  save_params
  write_configs
  if [ "$NO_START" -eq 1 ]; then log "--no-start set; skipping dcr0 and supervisord"; return; fi
  log "[3/4] dcr0"
  setup_dcr0
  log "[4/4] supervisord"
  start_supervisor
  sleep 6
  show_status
}

# ------------------------------------------------------------------- main
PHASE=prepare
if [ "$#" -gt 0 ]; then
  case "$1" in
    prepare|activate|status) PHASE="$1"; shift ;;
    --activate) PHASE=activate; shift ;;
    --prepare) PHASE=prepare; shift ;;
  esac
fi
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --activate) PHASE=activate ;;
    --host) HOST="${2:?--host needs a value}"; shift ;;
    --realm) REALM="${2:?--realm needs a value}"; shift ;;
    --authority-endpoint) AUTHORITY_ENDPOINT="${2:?--authority-endpoint needs a value}"; shift ;;
    --server-name) SERVER_NAME="${2:?--server-name needs a value}"; shift ;;
    --peer-host) PEER_HOST="${2:?--peer-host needs a value}"; shift ;;
    --address|--fabric-ip) ADDRESS="${2:?--address needs a value}"; shift ;;
    --peer-cidr) PEER_CIDR="${2:?--peer-cidr needs a value}"; shift ;;
    --peer-cidrs) PEER_CIDRS="${2:?--peer-cidrs needs a value}"; shift ;;
    --host-id) HOST_ID="${2:?--host-id needs a value}"; shift ;;
    --bundle) BUNDLE="${2:?--bundle needs a value}"; shift ;;
    --cert-dir) CERT_DIR="${2:?--cert-dir needs a value}"; shift ;;
    --no-apt) NO_APT=1 ;;
    --no-dxr) NO_DXR=1 ;;
    --update-dxr) UPDATE_DXR=1 ;;
    --no-start) NO_START=1 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done

case "$PHASE" in
  prepare) do_prepare ;;
  activate) do_activate ;;
  status) show_status ;;
esac
