# forge

Infrastructure-as-code for a home [Fedora CoreOS](https://fedoraproject.org/coreos/) (FCOS) [k3s](https://k3s.io/) cluster. Covers both node provisioning — Butane configs compiled to Ignition JSON and delivered at boot — and the Kubernetes workloads running on top.

All scripts must be run from the **repo root**. `butane`, `yq`, and `kubectl` run containerised via podman; there are no host-side tool dependencies beyond `make`, `podman`, and `jq`.

---

## Cluster Topology

| Node | Role | Hardware | OS |
|------|------|----------|----|
| `rick.expresso.lan` | k3s server | x86-64 bare-metal | Fedora CoreOS |
| `rpi4-0` | k3s agent | Raspberry Pi 4 | Fedora CoreOS |

---

## Prerequisites

| Tool | Purpose |
|------|---------|
| `podman` | Runs containerised build tools (butane, yq, kubectl, nginx) and stores secrets |
| `make` | Primary task runner |
| `jq` | JSON processing (token generation, secretsdata output) |
| `git` (with submodule support) | Clone and keep submodules up to date |

After cloning, initialise submodules:

```bash
git submodule update --init --recursive
```

Submodules:
- `hack/vendor/bash-utils/` — bash utility library (logging, error constants)
- `hack/vendor/bashkit/` — additional bash toolkit

---

## Repository Layout

```
.
├── deploy/
│   ├── butane/          # Butane (.bu) source configs → compiled to Ignition JSON
│   │   ├── base/        # Shared FCOS config (containers, firewalld, sysctl, users…)
│   │   └── overlays/
│   │       ├── prod/    # x86 bare-metal node (rick.expresso.lan)
│   │       ├── staging/ # KubeVirt development VM (rick-staging), runs on a local k3d cluster
│   │       └── rpi4/    # Raspberry Pi 4 agent node
│   ├── installer/       # Installer Makefile, downloaded FCOS ISOs, customised ISO variants
│   ├── k3d/             # k3d cluster configs (staging today; prod later)
├── hack/
│   ├── bin/             # Executable scripts (ignition gen, token gen, manifest gen…)
│   ├── lib/             # Sourced shell libraries
│   └── env/             # Environment files for build tooling
├── pkg/
│   ├── operators/       # Kustomize + Helm configs for cluster operators
│   ├── workloads/       # Application deployments, plus fcos-vm: the staging KubeVirt VM
│   ├── containers/      # Custom container image Containerfiles (no build targets yet)
│   └── schemas/         # JSON value schemas for Helm chart validation
└── docs/                # Extended documentation
```

---

## Quickstart

### 1. Populate secrets env (first time only)

Copy the example file and fill in paths to your LUKS keyfiles and SSH public keys:

```bash
cp deploy/butane/base/secrets-example.env deploy/butane/overlays/prod/secrets.env
# Edit secrets.env: set SECRET_FILES to point at your keyfiles and SSH pubkeys
```

### 2. Generate k3s tokens (first time only)

Tokens are pre-generated and stored as podman secrets so they can be embedded into ignition configs for all nodes before any node boots.

```bash
make k3s-tokens-generate-prod
```

This creates podman secrets `k3s-token` and `k3s-token-agent`. Existing secrets are left unchanged with a warning; delete the secret manually to rotate.

### 3. Generate ignition for the production node

```bash
make generate-ignition-prod
```

This will:
1. Generate all Kubernetes manifests from `pkg/` via `kubectl kustomize --enable-helm`
2. Compile every `.bu` file referenced by `deploy/butane/overlays/prod/main.bu` through containerised `butane`
3. Validate the merged ignition JSON
4. Store the result as the podman secret `ignition-payload-prod`, labeled with the butane spec, butane version and butane image digest that produced it

### 4. Serve ignition over HTTPS

```bash
# Generate self-signed TLS certs first (first time only)
make ignition-serve-gen-certs-prod

# Then serve
make ignition-serve-prod
```

Serves `ignition-prod` on ports 8080 and 8081 via a containerised nginx. Point the FCOS installer at `https://<build-host>:8081/config.ign` during PXE or ISO boot.

### 5. (Optional) Build a customised installer ISO

```bash
cd deploy/installer
make installer-ignition-gen-prod          # compiles install.bu → podman secret
make installer-iso-customize-prod         # embeds ignition into the downloaded FCOS ISO
```

---

## Make Targets Reference

Pass `XTRACE=1` to any root Makefile target to enable `set -x` shell tracing.

### Root `Makefile` — run as `make <target>` from repo root

#### Ignition Generation

| Target | Description |
|--------|-------------|
| `generate-ignition-prod` | Generate prod ignition (depends on all kube manifests + token gen) |
| `generate-ignition-staging` | Generate staging ignition (depends on staging kube manifests) |
| `generate-ignition-rpi4-0` | Generate RPi4 agent ignition (broken: depends on a nonexistent `k3s-tokens-generate` target) |
| `generate-ignition-base` | Generate base ignition (depends on base kube manifests) |

Each target calls `hack/bin/generate-ignition-main.sh -f <path/to/main.bu> -p <overlay> -l environment=<overlay>` and stores the result as the podman secret `ignition-payload-<overlay>`. Run `hack/bin/generate-ignition-main.sh -h` for every option.

#### Ignition Serving

Serving targets require TLS secrets to be present. Generate them first with the corresponding `ignition-serve-gen-certs-*` target.

| Target | Description |
|--------|-------------|
| `ignition-serve-prod` | Serve prod ignition on ports 8080/8081 via nginx |
| `ignition-serve-staging` | Serve staging ignition via nginx (depends on gen + certs + tokens) |
| `ignition-serve-rpi4-0` | Serve RPi4 ignition via nginx (depends on gen + certs) |
| `ignition-serve-base` | Serve base ignition via nginx (depends on gen + certs + tokens) |
| `ignition-serve-gen-certs-prod` | Generate self-signed TLS key+cert for prod (stored as podman secrets) |
| `ignition-serve-gen-certs-staging` | Generate self-signed TLS key+cert for staging |
| `ignition-serve-gen-certs-rpi4-0` | Generate self-signed TLS key+cert for rpi4-0 |
| `ignition-serve-gen-certs-base` | Generate self-signed TLS key+cert for base |

#### Kubernetes Manifests

| Target | Description |
|--------|-------------|
| `kube-manifests-gen-prod` | Generate prod manifests |
| `kube-manifests-gen-staging` | Generate staging manifests |
| `kube-manifests-gen-base` | Generate base manifests |
| `kube-manifests-gen-all` | Clean and regenerate base + staging + prod manifests |
| `clean` | Remove all generated manifest YAML files |

Pass `DEBUG=1` to `kube-manifests-gen.sh` to enable `set -x` tracing in that script.

#### Tokens and Secrets

| Target | Description |
|--------|-------------|
| `k3s-tokens-generate-prod` | Generate `k3s-token` and `k3s-token-agent` podman secrets (prod) |
| `k3s-tokens-generate-staging` | Generate k3s token secrets (staging) |
| `k3s-tokens-generate-base` | Generate k3s token secrets (base) |

#### Staging VM (k3d + KubeVirt)

| Target | Description |
|--------|-------------|
| `staging-vm-up` | Create or update the staging KubeVirt VM and its ignition Secret (depends on `generate-ignition-staging` + `k3d-cluster-create-staging`) |
| `staging-vm-down` | Delete the staging VM, leaving the k3d cluster running (not implemented yet: fails) |

Both call `hack/bin/kubevirt-vm-manage.sh` (`-c` or `-d`) with `-k pkg/workloads/fcos-vm/overlays/staging`. With `-c` it applies that kustomization, then fills the Secret named by the VM's `cloudInitConfigDrive` volume (`ignition-payload-staging`) from the podman ignition secret passed with `-i`, which is how the FCOS guest receives its ignition config. Run `hack/bin/kubevirt-vm-manage.sh -h` for details, and see [docs/staging-vm.md](docs/staging-vm.md) for the provisioning flow and how long it takes.

---

### `pkg/containers/` — no build targets

`pkg/containers/Makefile`, `hack/env/podman/build/*.env` and bashkit's
`podman-build.sh` have been removed, so the Containerfiles under
`pkg/containers/` currently have no build or push targets.
[docs/examples/container-build-env.md](docs/examples/container-build-env.md)
describes how they used to be built.

---

### `deploy/installer/Makefile` — run as `make -C deploy/installer <target>`

| Target | Description |
|--------|-------------|
| `installer-download-baremetal` | Download latest stable FCOS ISO |
| `installer-ignition-gen-base` | Compile base installer ignition → podman secret |
| `installer-ignition-gen-prod` | Compile prod installer ignition → podman secret |
| `installer-ignition-gen-all` | Compile base + prod installer ignition configs |
| `installer-iso-customize-base` | Embed base ignition into ISO via coreos-installer |
| `installer-iso-customize-prod` | Embed prod ignition into ISO via coreos-installer |

---

## Ignition Generation Pipeline

Entry point: `hack/bin/generate-ignition-main.sh -f <main.bu> [-p <secret_suffix>] [-s <secret_name>]... [-l <label>]...`

`-p` is optional: without it the secret suffix is the name of the directory holding `main.bu` (`deploy/butane/overlays/prod/main.bu` → `prod`). `-s` mounts an existing podman secret into the butane container under `files/secrets/<secret_name>`, and `-l` adds a `key=value` label to the stored secret.

1. Calls `ignition::gen_config_merge_inlines`, which parses `main.bu` via containerised `yq`, then iterates every `.ignition.config.merge[].inline` path.
2. For each referenced `.bu` file, runs containerised `butane` (`quay.io/coreos/butane:release`) with `--strict --files-dir=files`, mounting the `.bu` file's directory as `/data`.
3. Computes a `sha512` verification hash for each compiled inline.
4. Compiles the fully merged config once more through `butane --strict` to produce the final ignition JSON.
5. Stores the final ignition JSON as the podman secret `ignition-payload-<secret_suffix>` (e.g. `ignition-payload-prod`), replacing any existing one. Besides the `-l` labels, the secret is labeled with the butane config's `variant`/`version` (`butane_spec_variant`, `butane_spec_version`), `butane --version` (`butane_bin_version`) and the butane image's repo digest (`butane_image_digest`).

Key library files, all in bashkit (`hack/vendor/bashkit/local/lib/bashkit/`):

| File | Purpose |
|------|---------|
| `ignition/merge.sh` | Core merge logic (`ignition::gen_config_merge_inlines`) |
| `ignition/butane.sh` | Podman wrapper for containerised butane (`ignition::butane`); defines the `/data` workdir and the butane image |
| `podman/podman-secret.sh` | Secret create/show helpers (`podman::secret_create_replace_from_stdin`) |
| `os/logger.sh` | `os::logger_init`, which loads and starts the vendored bash-logger |

---

## Butane Config Structure

```
deploy/butane/
  base/               # Shared FCOS config (containers, firewalld, sysctl, users, btrfsmaintenance…)
  overlays/
    prod/             # Production x86 node ("rick.expresso.lan")
      main.bu         # Root config; lists all .bu files to merge under .ignition.config.merge[].inline
      secrets.env     # Declares SECRET_FILES array pointing to $HOME key files
      storage/        # disks.bu, filesystems.bu, luks.bu, raid.bu
    staging/          # Dev VM overlay (KubeVirt VM fcos-rick-staging on a local k3d cluster, hostname rick-staging)
    rpi4/             # Raspberry Pi 4 agent node
```

Prod storage layout:

- `root` — boot disk partition 4 (50 GiB), LUKS via TPM2 clevis, btrfs at `/`
- `var` — boot disk partition 5 (remaining), LUKS via keyfile, btrfs at `/var`
- `appdata` — 8 HDDs as mdadm RAID10 (`md-appdata`), LUKS via TPM2 + keyfile, btrfs at `/mnt/appdata`

---

## Kubernetes Manifests

`hack/bin/kube-manifests-gen.sh` finds all overlay directories matching the given overlay name under `pkg/`, runs `kubectl kustomize --enable-helm` on each, and writes `<app-name>.yaml` into the target manifests path. These generated YAML files are then embedded into the ignition config by butane.

Currently enabled apps (see `hack/env/kube-manifests-gen.env`):

**Operators:** `cert-manager`, `coredns-custom`, `intel-device-plugins-gpu`, `intel-device-plugins-operator`, `kube-vip`, `local-path-provisioner`, `mariadb-operator`, `mariadb-operator-crds`, `node-feature-discovery`, `traefik-custom`

**Workloads:** `jellyfin`, `mariadb-cluster`, `motion`, `v4l2rtspserver`

To enable or disable an app, edit the `apps_enabled` array in `hack/env/kube-manifests-gen.env`.

---

## k3s Token Generation

Entry point: `hack/bin/k3s-tokens-generate.sh -p <prefix>`

Tokens are pre-generated before any node boots and embedded into ignition configs so all server nodes share the same `K3S_TOKEN`. The script creates podman secrets `k3s-token` and `k3s-token-agent` (using `--ignore` to skip existing secrets), then produces `<prefix>-secrets.json` and `<prefix>-secretsdata.json` blobs stored as podman secrets. These JSON files use the podman file secret driver format and can be deployed to `/var/lib/containers/storage/secrets/filedriver/` on a remote host via ignition.

---

## Further Reading

- [Ignition Generation Pipeline](docs/ignition-pipeline.md) — how `.bu` files are compiled and merged
- [Storage Layout](docs/storage-layout.md) — RAID, LUKS, and btrfs configuration for the prod node
- [Kubernetes Operators and Workloads](docs/kubernetes.md) — what runs in the cluster
- [Networking](docs/networking.md) — physical LAN, podman networks, ingress, DNS, firewall
- [Node Provisioning](docs/node-provisioning.md) — end-to-end first-boot walkthrough
- [Staging VM](docs/staging-vm.md) — KubeVirt VM on k3d: provisioning flow, measured timings, troubleshooting

---

## Roadmap

- [ ] Run KubeVirt directly on the `rick` prod host (`deploy/k3d/prod.yaml`), reusing the staging k3d/KubeVirt automation
- [ ] GitHub Actions CI: lint and validate Quadlet container unit files
- [ ] CIS hardening for k3s ([guide](https://docs.k3s.io/security/hardening-guide))
- [ ] In-cluster container registry
