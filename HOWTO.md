# HOWTO: bring a new Grok VM onto dxr-fabric

You only need to do **three things**. Do not set up tunnels, keys, certificates,
DNS, firewall rules, or anything else - the operator handles the rest.

## 1. Prepare (about 2 minutes)

Run as the normal VM user (e.g. `box`, needs `sudo`). Use the host name the operator gave you, e.g. `gf4`.

```sh
curl -fsSLO https://raw.githubusercontent.com/devcloud-dev/dxr-releases/main/bootstrap-grok-vm.sh
chmod +x bootstrap-grok-vm.sh
./bootstrap-grok-vm.sh prepare --host <host-name>
```

This installs the few packages needed, installs a checksum-verified `dxr`,
creates a private key (it never leaves the VM) and a certificate request (CSR).

## 2. Hand over the CSR

`prepare` prints a **handoff summary** at the end. Copy the whole summary
(it contains the CSR and a sha256) and give it to the operator. It is safe to
share: it contains no secrets.

Then **stop and wait**. The operator replies with a bundle file
(`<host-name>-fabric-bundle.tar.gz`) and one exact command.

## 3. Activate

Save the bundle on the VM and run the exact command the operator sent, which looks like:

```sh
./bootstrap-grok-vm.sh activate --host <host-name> --bundle <host-name>-fabric-bundle.tar.gz [flags the operator lists]
```

Then check:

```sh
./bootstrap-grok-vm.sh status
```

Success looks like: `dxr-fabric RUNNING` and `dcr0` up. Send the `status` output to the operator.

## Rules

- Do **not** edit the script, copy keys off the VM, or paste the private key anywhere.
- If a step fails, send the exact error text to the operator. Do not improvise fixes.
- Re-running any step is safe.
