# dxr releases

Prebuilt **Linux x86_64** binaries for `dxr`. This repository contains release
artifacts only — no source code.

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
