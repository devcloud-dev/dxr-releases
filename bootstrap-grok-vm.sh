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
# Persistent copy of identity+config; /workspace survives a VM wipe, $HOME may not.
# Plain dir name on purpose: box updates wipe dist|build|out|coverage|target and dot-dirs.
STATE_DIR="${DXR_FABRIC_STATE_DIR:-/workspace/dxr-fabric-state}"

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
NO_APT=0; NO_HOSTNAME=0; HOST_EXPLICIT=0; NO_DXR=0; UPDATE_DXR=0; NO_START=0

# ping may be absent and ICMP grants vary: probe any granted TCP port instead
reach_ok() { local h="$1" p; for p in 2049 22022 22; do timeout 3 bash -c "</dev/tcp/$h/$p" 2>/dev/null && return 0; done; return 1; }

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
    --host <name>     fabric host name; also sets the system hostname to it
                      (default: current short hostname). --no-hostname skips that.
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
  3. Create the persistent dcr0 tun device as the VM user with network privileges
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

WIPE/REBOOT RECOVERY (standard routine)
  save      copy host key, chain, fleet root, mesh config, params and SSH keys to
            $DXR_FABRIC_STATE_DIR (default /workspace/dxr-fabric-state, mode 700).
            Runs automatically after activate and after a successful boot.
  restore   put back any MISSING saved files (never overwrites existing ones).
  boot      restore -> prereqs+dxr -> write configs -> dcr0 -> supervisor -> wait
            for data_ready + ping the authority. Idempotent; run from the VM
            startup path after a wipe/reboot. Fails loudly ("re-enrollment
            needed") instead of generating a new identity when no state exists.

  dxr-rpc   install the dxr-rpc client (~/.local/bin) from $STATE_DIR/bin or --dxr-rpc-from
            <path|url>, add ssh alias `inf`; kept in the state dir so a wipe restores it. Run by boot.
  mounts    mount inf's NFSv4.2 /devcloud (ONE mount; dxr dcb dc-control bin tmp
            scripts appear as subdirs) over the overlay; idempotent; run by boot.
            Needs the inf-side export + fabric tcp/2049 grant for this host.

PATH OVERRIDES (testing)
  DXR_FABRIC_STATE_DIR,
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

# Make the system hostname match the fabric host name (gf1/gf2/gf4...). Idempotent.
# Done for every phase that has a host name, unless --no-hostname. No systemd on
# these VMs, so: hostname(1) + /etc/hostname + a 127.0.1.1 line in /etc/hosts.
set_hostname() {
  [ "$NO_HOSTNAME" -eq 0 ] || return 0
  [ -n "$HOST" ] || return 0
  local cur; cur="$(hostname -s 2>/dev/null || hostname)"
  [ "$cur" = "$HOST" ] && grep -qx "$HOST" /etc/hostname 2>/dev/null && return 0
  as_root hostname "$HOST" || { warn "cannot set hostname to $HOST"; return 0; }
  printf '%s\n' "$HOST" | as_root tee /etc/hostname >/dev/null
  if grep -qE '^127\.0\.1\.1[[:space:]]' /etc/hosts 2>/dev/null; then
    as_root sed -i -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $HOST/" /etc/hosts
  else
    printf '127.0.1.1 %s\n' "$HOST" | as_root tee -a /etc/hosts >/dev/null
  fi
  log "hostname set: $cur -> $HOST"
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
  need setpriv util-linux      # root startup wrapper
  need flock util-linux
  need mount.nfs nfs-common /sbin/mount.nfs    # NFS /devcloud shares
  # Operator tools: best-effort (a failure here never blocks the fabric)
  local tools=() t
  for t in "ping:iputils-ping" "htop:htop" "whois:whois" "nmap:nmap" "dig:dnsutils" "traceroute:traceroute" \
           "tcpdump:tcpdump" "iperf3:iperf3" "rsync:rsync" "less:less" "nc:netcat-openbsd" "ss:iproute2"; do
    command -v "${t%%:*}" >/dev/null 2>&1 || tools+=("${t#*:}")
  done
  if [ "${#tools[@]}" -gt 0 ] && [ "$NO_APT" -eq 0 ]; then
    log "  installing operator tools: ${tools[*]}"
    export DEBIAN_FRONTEND=noninteractive
    as_root apt-get update -qq >/dev/null 2>&1 || true
    as_root apt-get install -y -qq --no-install-recommends "${tools[@]}" >/dev/null 2>&1 \
      || { local x; for x in "${tools[@]}"; do as_root apt-get install -y -qq --no-install-recommends "$x" >/dev/null 2>&1 || warn "optional package failed: $x"; done; }
  fi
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
  [ "$NO_START" -eq 0 ] || { log "  --no-start: not touching $SUP_MAIN"; return 0; }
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
  [ "$HOST_EXPLICIT" -eq 1 ] && set_hostname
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
# prepared by the supervisor startup wrapper (persistent tun, owner $RUN_USER).
set -u
D=$FABRIC_DIR
export HOME=$RUN_HOME
export PATH=$RUN_HOME/.local/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
if ! ip link show $TUN_DEV >/dev/null 2>&1 || [ ! -f $NET_RUN_DIR/$TUN_DEV.json ]; then
  echo "$TUN_DEV or ownership marker missing; recreate with: sudo /usr/local/lib/dxr-fabric/start-dialer.sh prepare-network" >&2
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

  local startup=/usr/local/lib/dxr-fabric/start-dialer.sh
  local owner_uid owner_gid q_toml q_launcher q_home
  owner_uid="$(id -u "$RUN_USER")"; owner_gid="$(id -g "$RUN_USER")"
  printf -v q_toml '%q' "$toml"
  printf -v q_launcher '%q' "$launcher"
  printf -v q_home '%q' "$RUN_HOME"
  [[ "$q_toml$q_launcher$q_home" != *'`'* ]] || die "unsupported backtick in path"
  if [ "$NO_START" -eq 1 ]; then log "  --no-start: root wrapper not installed"; else
  as_root install -d -o root -g root -m 0755 /usr/local/lib/dxr-fabric
  as_root tee "$startup" >/dev/null <<DXR_STARTUP
#!/bin/bash
# Root-owned startup wrapper for ${HOST}. The dialer itself runs as ${RUN_USER}.
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

uid=${owner_uid}
gid=${owner_gid}
net=/run/devopsx/fabric-net
control=/run/devopsx/fabric
dev=${TUN_DEV}
config=${q_toml}
launcher=${q_launcher}
marker="\$net/\$dev.json"

fail() { printf 'dxr-fabric startup: %s\\n' "\$*" >&2; exit 1; }
[ "\$(id -u)" -eq 0 ] || fail "must be run as root"
for d in /run/devopsx "\$net" "\$control"; do
  [ ! -L "\$d" ] || fail "\$d is a symbolic link"
  mkdir -p "\$d"
done
chown -h "\$uid:\$gid" "\$net" "\$control"
chmod 0755 "\$net"
chmod 0700 "\$control"

exec 9>/run/devopsx/dxr-fabric-start.lock
flock 9

as_owner() {
  /usr/bin/setpriv --reuid="\$uid" --regid="\$gid" --init-groups \\
    env HOME=${q_home} PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin "\$@"
}

if ip link show "\$dev" >/dev/null 2>&1; then
  # Reuse only the tunnel created for this exact configuration.
  [ -f "\$marker" ] && [ ! -L "\$marker" ] || fail "\$dev exists without its ownership marker; leaving it unchanged"
  [ "\$(stat -c %u "\$marker")" = "\$uid" ] || fail "\$marker has an unexpected owner"
  index=\$(ip -j link show "\$dev" | jq -er '.[0].ifindex')
  digest=\$(as_owner cat -- "\$config" | sha256sum | cut -d' ' -f1)
  as_owner cat -- "\$marker" | jq -e --arg dev "\$dev" --arg digest "\$digest" \\
    --argjson index "\$index" --argjson uid "\$uid" \\
    '.schema == "dxr.fabric-tunnel-marker/v1" and .name == \$dev and .config_sha256 == \$digest and .ifindex == \$index and .owner_uid == \$uid' \\
    >/dev/null || fail "\$dev does not match this configuration; leaving it unchanged"
else
  if [ -e "\$marker" ] || [ -L "\$marker" ]; then
    fail "\$marker exists but \$dev is missing; inspect the stale marker before retrying"
  fi
  /usr/bin/setpriv --reuid="\$uid" --regid="\$gid" --clear-groups \\
    --inh-caps=+net_admin --ambient-caps=+net_admin \\
    env HOME=${q_home} PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \\
    /usr/local/bin/dxr fabric mesh net reconcile --config "\$config"
fi
ip link show "\$dev" >/dev/null 2>&1 || fail "\$dev was not created"
flock -u 9
exec 9>&-

case "\${1:-}" in
  prepare-network) exit 0 ;;
  start) exec /usr/bin/setpriv --reuid="\$uid" --regid="\$gid" --init-groups \\
      env PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin /bin/bash "\$launcher" ;;
  *) fail "usage: \$0 prepare-network|start" ;;
esac
DXR_STARTUP
  as_root chown root:root "$startup"
  as_root chmod 0755 "$startup"
  fi

  as_root mkdir -p "$SUP_CONF_DIR" "$LOG_DIR"
  as_root tee "$conf" >/dev/null <<EOF
[program:dxr-fabric]
command=$startup start
directory=$FABRIC_DIR
user=root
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
  as_root /usr/local/lib/dxr-fabric/start-dialer.sh prepare-network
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
  set_hostname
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
  save_state
  log "[3/4] dcr0"
  setup_dcr0
  log "[4/4] supervisord"
  start_supervisor
  sleep 6
  show_status
}

# ------------------------------------------------------------ save/restore/boot
# State = host key, issued chain, fleet root, mesh config, params, SSH keys.
# Never printed, never in git. Restore only fills MISSING files (never overwrites
# a differing live file) so a healthy VM is untouched.
STATE_SSH_FILES="id_ed25519 id_ed25519.pub id_ed25519_inf id_ed25519_inf.pub inf_door_ed25519 inf_door_ed25519.pub inf_tunnel_ed25519 inf_tunnel_ed25519.pub"
state_copy() { # src dst mode ; copy if dst missing or differs
  local src="$1" dst="$2" mode="$3"
  [ -f "$src" ] || return 0
  if [ -f "$dst" ] && cmp -s "$src" "$dst"; then return 0; fi
  install -m "$mode" "$src" "$dst"
}
save_state() {
  default_host
  [ -f "$(key_file)" ] && [ -f "$(chain_file)" ] || die "nothing to save: missing $(key_file) or $(chain_file)"
  ( umask 077; as_user mkdir -p "$STATE_DIR/fabric" "$STATE_DIR/ssh" ); as_user chmod 0700 "$STATE_DIR" "$STATE_DIR/fabric" "$STATE_DIR/ssh"
  local f
  for f in "$(key_file)" "$(chain_file)" "$(ca_file)" "$(toml_file)" "$FABRIC_DIR/activate.env" "$FABRIC_DIR/run-dialer.sh"; do
    [ -f "$f" ] && as_user bash -c "$(declare -f state_copy); state_copy '$f' '$STATE_DIR/fabric/$(basename "$f")' 0600"
  done
  for f in $STATE_SSH_FILES; do
    [ -f "$RUN_HOME/.ssh/$f" ] && as_user bash -c "$(declare -f state_copy); state_copy '$RUN_HOME/.ssh/$f' '$STATE_DIR/ssh/$f' 0600"
  done
  [ -f "$SUP_CONF_DIR/dxr-fabric.conf" ] && as_user bash -c "$(declare -f state_copy); state_copy '$SUP_CONF_DIR/dxr-fabric.conf' '$STATE_DIR/fabric/dxr-fabric.conf' 0600"
  printf '%s\n' "$HOST" | as_user tee "$STATE_DIR/host" >/dev/null; as_user chmod 0600 "$STATE_DIR/host"
  log "state saved to $STATE_DIR (mode $(stat -c %a "$STATE_DIR"))"
}
restore_state() {
  [ -d "$STATE_DIR/fabric" ] || { warn "no saved state at $STATE_DIR"; return 1; }
  if [ -z "$HOST" ] && [ -f "$STATE_DIR/host" ]; then HOST="$(head -n1 "$STATE_DIR/host")"; fi
  default_host
  ( umask 077; as_user mkdir -p "$FABRIC_DIR" "$RUN_HOME/.ssh" ); as_user chmod 0700 "$FABRIC_DIR" "$RUN_HOME/.ssh"
  local f n=0
  for f in "$STATE_DIR"/fabric/*; do
    [ -f "$f" ] || continue
    case "$(basename "$f")" in dxr-fabric.conf) continue ;; esac
    if [ ! -e "$FABRIC_DIR/$(basename "$f")" ]; then as_user install -m 0600 "$f" "$FABRIC_DIR/$(basename "$f")"; n=$((n+1)); log "  restored fabric/$(basename "$f")"; fi
  done
  for f in "$STATE_DIR"/ssh/*; do
    [ -f "$f" ] || continue
    if [ ! -e "$RUN_HOME/.ssh/$(basename "$f")" ]; then as_user install -m 0600 "$f" "$RUN_HOME/.ssh/$(basename "$f")"; n=$((n+1)); log "  restored ssh/$(basename "$f")"; fi
  done
  log "restore: $n file(s) restored"
}
do_boot() { # idempotent wipe/reboot recovery: restore -> prereqs/dxr -> configs -> dcr0 -> supervisor -> verify
  restore_state || true
  default_host
  set_hostname
  [ -f "$(key_file)" ] && [ -f "$(chain_file)" ] && [ -f "$(ca_file)" ] || die "no host identity for $HOST (no saved state): re-enrollment needed (run prepare, send CSR to operator)"
  check_prereqs
  install_dxr
  as_user mkdir -p "$LOG_DIR"; ensure_supervisor_include
  load_params_file
  [ -n "$AUTHORITY_ENDPOINT" ] && [ -n "$ADDRESS" ] && [ -n "$PEER_CIDR" ] || die "missing saved params ($FABRIC_DIR/activate.env)"
  [ -n "$SERVER_NAME" ] || SERVER_NAME="${AUTHORITY_ENDPOINT%:*}"
  [ -n "$PEER_HOST" ] || PEER_HOST="${SERVER_NAME%%.*}"
  write_configs
  if [ "$NO_START" -eq 1 ]; then log "boot --no-start: restore+configs only; dcr0/supervisor untouched"; return 0; fi
  setup_dcr0
  start_supervisor
  local i; for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    sleep 5
    if as_user env HOME="$RUN_HOME" "$DXR_BIN" fabric route show 2>/dev/null | grep -q '"state":"data_ready"' && reach_ok "${PEER_CIDR%%/*}"; then
      log "boot: data_ready and $PEER_CIDR reachable"; save_state; do_mounts || warn "boot: NFS mounts incomplete (fabric is up)"; do_dxr_rpc || warn "boot: dxr-rpc not installed"; return 0
    fi
  done
  show_status; die "boot: link not data_ready after 60s"
}

# ------------------------------------------------------------------ mounts
# Restricted NFSv4.2 view of inf's /devcloud over the overlay (replaces sshfs).
# inf side (not done here): /etc/exports.d/devcloud.exports line per client overlay
# IP (all_squash->devopsx) + fabric ACL grant tcp/2049 client->inf + iptables 2049 only from dcr0.
NFS_SHARES="${DXR_FABRIC_NFS_SHARES:-dxr dcb dc-control bin tmp scripts}"
NFS_OPTS="vers=4.2,proto=tcp,hard,timeo=600,rsize=1048576,wsize=1048576,nconnect=4"
do_mounts() {
  load_params_file
  local srv="${PEER_CIDR%%/*}"; [ -n "$srv" ] || srv="${FABRIC_HUB_IP:-}"
  if ! { command -v mount.nfs >/dev/null 2>&1 || [ -x /sbin/mount.nfs ]; }; then
    [ "$NO_APT" -eq 0 ] || die "mount.nfs missing and --no-apt set"
    as_root apt-get install -y -qq --no-install-recommends nfs-common >/dev/null || die "cannot install nfs-common"
  fi
  as_root mkdir -p /devcloud
  # drop an obsolete sshfs mount on any share path
  local d
  for d in $NFS_SHARES; do
    if findmnt -rn -t fuse.sshfs "/devcloud/$d" >/dev/null 2>&1; then as_user fusermount3 -u "/devcloud/$d" 2>/dev/null || as_root umount -l "/devcloud/$d"; fi
  done
  reach_ok "$srv" || { warn "mounts: $srv unreachable (overlay down?)"; return 1; }
  if ! mountpoint -q /devcloud; then
    as_root mount -t nfs4 -o "$NFS_OPTS" "$srv:/devcloud" /devcloud || { warn "mounts: cannot mount $srv:/devcloud (inf export/grant for this host missing?)"; return 1; }
  fi
  # ONE mount only (Noah 2026-01-01): /devcloud shows dxr dcb dc-control bin tmp scripts
  # as plain subdirectories; nothing is mounted per share. Drop any old per-share mounts.
  local rc=0
  for d in $NFS_SHARES; do
    if findmnt -rn -t nfs4 "/devcloud/$d" >/dev/null 2>&1; then as_root umount "/devcloud/$d" 2>/dev/null || as_root umount -l "/devcloud/$d" || rc=1; fi
  done
  ls /devcloud >/dev/null 2>&1 || { warn "mounts: /devcloud not readable"; rc=1; }
  grep -q "^$srv:/devcloud " /etc/fstab 2>/dev/null || printf '%s\n' "$srv:/devcloud /devcloud nfs4 _netdev,nofail,x-systemd.automount,$NFS_OPTS 0 0" | as_root tee -a /etc/fstab >/dev/null
  log "mounts: $(findmnt -rn -t nfs4 -o TARGET | tr '\n' ' ')"
  return $rc
}

# ------------------------------------------------------------------ dxr-rpc
# Client for dxr control-server sockets (ssh alias `inf`, default). Lives at
# ~/.local/bin/dxr-rpc, state in ~/.local/state/dxr-rpc. The binary is kept in
# $STATE_DIR/bin so a wiped VM can restore it with no network. First install:
# copy it to $STATE_DIR/bin/dxr-rpc (or pass --dxr-rpc-from <path|url>) and run `dxr-rpc` phase.
DXR_RPC_FROM="${DXR_FABRIC_DXR_RPC_FROM:-}"
do_dxr_rpc() {
  local dst="$RUN_HOME/.local/bin/dxr-rpc" src="$STATE_DIR/bin/dxr-rpc"
  as_user mkdir -p "$RUN_HOME/.local/bin" "$RUN_HOME/.local/state/dxr-rpc" "$STATE_DIR/bin"
  if [ -n "$DXR_RPC_FROM" ]; then
    case "$DXR_RPC_FROM" in
      http*) as_user curl -fsSL -o "$src.new" "$DXR_RPC_FROM" || die "download failed: $DXR_RPC_FROM" ;;
      *)     as_user cp "$DXR_RPC_FROM" "$src.new" || die "cannot read $DXR_RPC_FROM" ;;
    esac
    as_user chmod 0755 "$src.new"; as_user mv "$src.new" "$src"
  elif [ ! -x "$src" ] && [ -x /devcloud/bin/dxr-rpc ]; then
    as_user cp /devcloud/bin/dxr-rpc "$src"
  fi
  if [ -x "$src" ] && ! { [ -x "$dst" ] && cmp -s "$src" "$dst"; }; then as_user install -m 0755 "$src" "$dst"; log "dxr-rpc installed -> $dst"; fi
  [ -x "$dst" ] || { warn "dxr-rpc not installed (no copy in $STATE_DIR/bin; pass --dxr-rpc-from)"; return 1; }
  [ -x "$src" ] || as_user cp "$dst" "$src"            # keep a persistent copy
  # ssh alias `inf` over the overlay door, only if the user has none
  local cfg="$RUN_HOME/.ssh/config" key="$RUN_HOME/.ssh/id_ed25519"
  [ -f "$RUN_HOME/.ssh/inf_door_ed25519" ] && key="$RUN_HOME/.ssh/inf_door_ed25519"
  if ! grep -qE '^Host[[:space:]]+inf([[:space:]]|$)' "$cfg" 2>/dev/null; then
    printf 'Host inf\n  HostName %s\n  Port %s\n  User devopsx\n  IdentityFile %s\n  IdentitiesOnly yes\n  StrictHostKeyChecking yes\n' "${FABRIC_HUB_IP:-127.0.0.1}" "${FABRIC_DOOR_PORT:-22022}" "$key" | as_user tee -a "$cfg" >/dev/null
    as_user chmod 0600 "$cfg"; log "dxr-rpc: wrote Host inf (${FABRIC_HUB_IP:-?}:${FABRIC_DOOR_PORT:-22022}) to $cfg"
  fi
  log "dxr-rpc: $("$dst" --version 2>/dev/null | head -1 || echo installed) ($(sha256sum "$dst" | cut -c1-16))"
}

# ------------------------------------------------------------------- main
PHASE=prepare
if [ "$#" -gt 0 ]; then
  case "$1" in
    prepare|activate|status|save|restore|boot|mounts|dxr-rpc) PHASE="$1"; shift ;;
    --activate) PHASE=activate; shift ;;
    --prepare) PHASE=prepare; shift ;;
  esac
fi
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --activate) PHASE=activate ;;
    --host) HOST="${2:?--host needs a value}"; HOST_EXPLICIT=1; shift ;;
    --no-hostname) NO_HOSTNAME=1 ;;
    --dxr-rpc-from) DXR_RPC_FROM="${2:?--dxr-rpc-from needs a value}"; shift ;;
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
  save) save_state ;;
  restore) restore_state ;;
  boot) do_boot ;;
  mounts) do_mounts ;;
  dxr-rpc) do_dxr_rpc ;;
esac
