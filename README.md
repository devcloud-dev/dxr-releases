# dxr releases

Prebuilt **Linux x86_64** binaries for `dxr`. This repository contains release
artifacts and a VM bootstrap script only — no source code.

Each release ships:

- `dxr-linux-x86_64.tar.gz` — the `dxr` binary (stripped) at the top level of the archive
- `SHA256SUMS` — SHA-256 checksums for the release assets

Requires a Linux x86_64 system with glibc 2.39 or newer (plus `libstdc++`).

## Download and install (no authentication needed)

```sh
# 1. Download the latest release
curl -fL -o dxr-linux-x86_64.tar.gz \
  https://github.com/devcloud-dev/dxr-releases/releases/latest/download/dxr-linux-x86_64.tar.gz
curl -fL -o SHA256SUMS \
  https://github.com/devcloud-dev/dxr-releases/releases/latest/download/SHA256SUMS

# 2. Verify the checksum
sha256sum -c SHA256SUMS

# 3. Extract and install
tar -xzf dxr-linux-x86_64.tar.gz
./dxr --version
sudo install -m 0755 dxr /usr/local/bin/dxr
```

To pin a specific release instead of `latest`, replace
`releases/latest/download` with `releases/download/<tag>`.

Browse all releases: https://github.com/devcloud-dev/dxr-releases/releases

## Bootstrap a new Grok VM onto dxr-fabric

**Short version: see [HOWTO.md](HOWTO.md).** Details below.

`bootstrap-grok-vm.sh` prepares a fresh Grok VM (Linux x86_64, no systemd
required) to join the `dxr-fabric` overlay. It contains no secrets: the host
private key is generated on the VM and never leaves it, and all
deployment-specific values (authority endpoint, server name, overlay
addresses, realm) are passed as flags or environment variables.

```sh
curl -fsSLO https://raw.githubusercontent.com/devcloud-dev/dxr-releases/main/bootstrap-grok-vm.sh
chmod +x bootstrap-grok-vm.sh
./bootstrap-grok-vm.sh --help
```

### 1. prepare (on the new VM)

```sh
./bootstrap-grok-vm.sh prepare --host <host-name>
```

- Checks `/dev/net/tun` and installs missing prerequisites (`curl`, `tar`,
  `jq`, `iproute2`, `openssl`, `supervisor`, `openssh-server`) with
  `sudo apt-get` unless `--no-apt`.
- Downloads, verifies, and installs `/usr/local/bin/dxr` (`--update-dxr`
  refreshes it, `--no-dxr` skips it).
- Creates `~/.local/share/devopsx/fabric/` (mode 0700),
  `/workspace/dxr-fabric/` (logs) and `/workspace/supervisor/conf.d/`, and
  makes sure `supervisord` includes `/workspace/supervisor/conf.d/*.conf`.
- Generates a local P-256 host key (`<host>-key.pem`, mode 0600) and a CSR
  (`<host>.csr`), then prints a handoff summary containing the CSR.

Re-running `prepare` is safe: an existing key and CSR are kept.

### 2. handoff (devcloudbot-dc-support)

Send the handoff summary (including the CSR, which is public) to
`devcloudbot-dc-support`. The operator, on the fabric authority:

1. Enrolls the host with the CSR:
   `dxr fabric host enroll --realm <realm> --host <host-name> --request-id <uuid> --csr <host>.csr --lane mesh --addr <overlay-ip>`
2. Saves the issued certificate chain as `<host>-chain.pem` and the fleet
   root CA as `fleet-root.pem`, and bundles them:
   `tar -czf <host>-fabric-bundle.tar.gz <host>-chain.pem fleet-root.pem`
3. Allows the new host on the authority, adds its overlay address to the
   authority mesh peers, and adds any required `dxr fabric acl grant` rules.
4. Places the bundle on the VM and supplies the authority endpoint, server
   name, and overlay addresses.

### 3. activate (on the new VM)

```sh
./bootstrap-grok-vm.sh activate --host <host-name> \
  --bundle /tmp/<host-name>-fabric-bundle.tar.gz \
  --authority-endpoint <authority-host>:4433 \
  --server-name <authority-server-name> \
  --address <overlay-ip> \
  --peer-cidr <authority-overlay-ip> \
  [--peer-cidrs <other-overlay-ip>,...]
```

- Installs the bundle (or files from `--cert-dir <dir>`, or files already
  placed in the fabric directory) and checks that the issued certificate
  matches the local key and that the key is mode 0600.
- Writes `<host>.toml`, `run-dialer.sh`, and
  `/workspace/supervisor/conf.d/dxr-fabric.conf`.
- Creates the persistent `dcr0` tun device as root
  (`dxr fabric mesh net reconcile`), starts or reloads `supervisord`, starts
  the `dxr-fabric` program, and prints status
  (`supervisorctl status dxr-fabric`, `ip addr show dcr0`,
  `dxr fabric lane status`, `dxr fabric route show`).

The activate parameters are saved (without secrets) in
`~/.local/share/devopsx/fabric/activate.env`, so a later
`./bootstrap-grok-vm.sh activate` reuses them. `./bootstrap-grok-vm.sh status`
prints the status checks again. Use `--no-start` to write configuration
without touching `dcr0` or `supervisord`.
