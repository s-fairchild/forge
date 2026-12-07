# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What This Repo Is

Infrastructure-as-code for a Fedora CoreOS (FCOS) k3s cluster. The two main concerns are:

1. **Node provisioning** — Butane configs compiled to Ignition JSON, delivered to FCOS nodes at boot
2. **Kubernetes workloads** — Kustomize + Helm manifests for operators and workloads running in k3s

All scripts must be run from the **repo root**. `butane`, `yq`, and `kubectl` run containerized via podman; there are no host-side dependencies for those tools beyond `make`, `podman`, and `jq`.

After cloning, initialize submodules:
```bash
git submodule update --init --recursive
```
Submodules: `hack/vendor/bashkit/` (github:s-fairchild/bashkit, standalone bash function library), `hack/vendor/bash-logger/` (github:s-fairchild/bash-logger, logging engine), `deploy/butane/base/vendor/btrfsmaintenance/`, and the bats test framework under `test/vendor/` (`bats-core`, `bats-support`, `bats-assert`, `bats-file`, `bats-mock`). There is no `bash-utils` submodule — an earlier logging stack of that name was fully replaced by `bash-logger` (see below).

`make test` runs the bats suites (vendored `test/vendor/bats-core`, run from repo root): `test/bin/<name>.bats` for `hack/bin/<name>.sh`, and `test/lib/<dir>/<file>.bats` for `hack/lib/<dir>/<file>.sh` (none yet). `test/test_helper.bash` has the shared setup and explains how to load what a new test exercises. Today only `generate-ignition-main.sh`, `generate-kustomize.sh` and `generate-serve-certs.sh` have tests. There is no CI. `.shellcheckrc` sets `external-sources=true source-path=SCRIPTDIR check-sourced=true`; validate a changed script with `shellcheck <file>` (`make lint-hack`), `make test`, and by actually sourcing/running it from repo root.

## Key Make Targets

```bash
# Generate k3s tokens (run once before ignition gen; skips existing secrets with a warning)
make k3s-tokens-generate-prod

# Generate ignition configs (stores result as the podman secret ignition-payload-<overlay>)
make generate-ignition-prod     # depends on generate-kustomize + k3s-tokens-generate-prod
make generate-ignition-staging  # staging overlay
make generate-ignition-base     # base overlay
make generate-ignition-rpi4-0   # rpi4-0 agent overlay — currently BROKEN: depends on a
                                 # nonexistent `k3s-tokens-generate` target (only the
                                 # -base/-staging/-prod variants exist)

# Serve ignition over HTTPS after generating (requires the matching *-gen-certs-* target first)
make ignition-serve-gen-certs-prod
make ignition-serve-prod        # via podman-run nginx (TLS), ports 8080/8081

# Generate kube manifests only (runs kubectl kustomize --enable-helm)
make kube-manifests-gen-prod
make kube-manifests-gen-all     # clean + base + staging + prod

# Clean generated kube manifests
make clean

# Bring up / tear down the k3d + KubeVirt staging VM (see "Staging VM" below)
make staging-vm-up
make staging-vm-down

# Bring up / tear down the underlying k3d cluster itself (KubeVirt + CDI auto-installed)
make k3d-cluster-create-staging
make k3d-cluster-delete-staging
```

`XTRACE=1` enables `set -x` tracing on the `hack/bin/*.sh` entry points. Logging and podman settings come from bashkit and start with `BASHKIT_` (see "Logging" below): verbosity comes from `BASHKIT_VERBOSE`/`BASHKIT_QUIET`/`BASHKIT_LEVEL`, and `BASHKIT_PODMAN_LOG_LEVEL` sets `podman run --log-level` for bashkit's containerized butane, ignition-validate, nginx, yq, envsubst and coreos-installer (it was `PODMAN_LOG_LEVEL`, which nothing reads any more).

Other Makefiles: `deploy/installer/Makefile` (its own `Makefile`, see "Other Directories" below — note it still calls `hack/bin/ignition-gen-main.sh`, the old name of `generate-ignition-main.sh`, with the older `-b`/`-n` flags, which that script doesn't accept (it takes `-f`/`-p`); treat its ignition-gen targets as stale until fixed).

## First-Time Setup for prod Ignition

Before running `make generate-ignition-prod`, create and populate the secrets env (gitignored, no template is checked in):

```bash
$EDITOR deploy/butane/overlays/prod/secrets.env
# declare -ar SECRET_FILES=( ... )  # paths to LUKS keyfiles and SSH pubkeys
```

## Logging and Vendored Dependencies

`hack/vendor/bashkit/` is a standalone, independently-versioned library (its own `hack/vendor/bashkit/CLAUDE.md` and `docs/STYLEGUIDE.md` have full detail) vendored as a git submodule at exactly `hack/vendor/bashkit/`. Logging comes from the vendored `bash-logger` submodule (`hack/vendor/bash-logger/`), which bashkit's `os::logger_init` (`os/logger.sh`) loads and initializes; verbosity comes from `BASHKIT_VERBOSE`/`BASHKIT_QUIET`/`BASHKIT_LEVEL` (see bashkit's `CLAUDE.md`). There are no `ERROR_*` message constants: messages are written out.

- **Entry points** (`hack/bin/*.sh`) source `hack/vendor/bashkit/local/lib/bashkit/os/bk-bootstrap.sh` first, relative to themselves (`${BASH_SOURCE[0]%/*}/../vendor/bashkit/...`), then load bashkit (`import os/logger.sh` and the libraries they use, or a `.` line) and call `os::logger_init` once; a later call does nothing. They report a failure with `os::throw "<msg>" || return` (bashkit's `os/exceptions.sh`, which the bootstrap loads); `core::fail` and `core::logger_init` no longer exist. The bootstrap turns on `errexit`/`nounset`/`pipefail` and defines `import`. Without it, a bashkit library's `import` lines run ImageMagick's `import(1)`, which hangs waiting for a mouse click.
- **Files inside `hack/vendor/bashkit/`** import their own dependencies by name, so the `local/bin/*` wrappers work from any CWD. A wrapper run as a script sources the bootstrap itself.
- **`hack/lib/*`** files source their dependencies relative to themselves (`${BASH_SOURCE[0]%/*}/...`) and never source the bootstrap: the entry point that loads them must have done so.
- **Environment variables bashkit reads all start with `BASHKIT_`** (the one exception is `XTRACE`, shared with forge's own entry points), and bashkit never sets them; bashkit's README *Environment variables* lists them. Set them from outside: forge's `.envrc` sets `BASHKIT_ENV` (default `dev`) and `BASHKIT_LOG_CONFIG_DIR`. `PODMAN_LOG_LEVEL` was renamed `BASHKIT_PODMAN_LOG_LEVEL`, so set the new name. The prefix is only for settings bashkit reads; a variable only forge's own scripts read doesn't take it.

Every sourced file (`hack/lib/*`, `hack/etc/*.env`, and everything in `hack/vendor/bashkit/`) can be sourced any number of times without changing anything. There are no `__*_SOURCED` guard variables, and constants are only defined if they aren't already (`[[ -v X ]] || readonly X="..."`; for an array, test with `declare -p` and declare it with `declare -g`). Each file still loads its own dependencies rather than assuming a caller already did. bashkit's `os/bk-bootstrap.sh` is the one file that keeps a guard.

## Ignition Generation Pipeline

Entry point: `hack/bin/generate-ignition-main.sh -f <butane_file> [-p <secret_suffix>] [-s <secret_name>]... [-l <label>]... [-h]`
- `-f` — path to the root butane config (required)
- `-p` — suffix appended to `ignition-payload-` for the resulting podman secret name, e.g. `-p prod` → `ignition-payload-prod`. Optional: without it the suffix is the name of the directory holding the butane file (`deploy/butane/overlays/prod/main.bu` → `ignition-payload-prod`), with a warning. The Makefile's `generate-ignition-*` targets pass it anyway.
- `-s` — podman secret name to mount into the butane container as a file under `files/secrets/<name>` (repeatable)
- `-l` — `key=value` label attached to the created secret (repeatable)

The secret is named `ignition-payload-<suffix>`, the same name as the Kubernetes Secret the staging VM's `cloudInitConfigDrive` reads (`ignition-payload-staging`). It was `ignition-<suffix>` before, and the Makefile's `ignition-serve-*` targets still pass the old names to `serve -i`.

1. `ignition::gen_config_merge_inlines` (bashkit `ignition/merge.sh`) parses the root `.bu` via containerized `yq`, then for every entry in `.ignition.config.merge[]`: reads its `inline` path, compiles that subordinate `.bu` file to ignition JSON via containerized `butane` (`ignition::gen()`), computes a `sha512-<hex>` verification hash of the compiled output, and writes both the inline JSON and `.verification.hash` back into the merge entry.
2. The fully merged document (all merge entries now inlined with verification hashes) is compiled once more through `butane --strict --files-dir=files` to produce the final ignition JSON, then that final JSON is logged with its byte size.
3. Stores the final ignition JSON as the podman secret `ignition-payload-<suffix>` via `podman::secret_create_replace_from_stdin` (uses `--replace`). Besides the `-l` labels, the script labels it with the root butane config's `variant` and `version` (`butane_spec_variant`, `butane_spec_version`), `butane --version` (`butane_bin_version`), and the repo digest of the butane image (`butane_image_digest`, from `podman image inspect` of `__BASHKIT_LIB_BUTANE_CONTAINER_IMAGE`). `podman::secret_create_replace_from_stdin` adds its own provenance labels (`generated-by-*`, and `remote.origin.url` when git has one). There is no `format=ignition` label any more.

Key library files, all in bashkit (`hack/vendor/bashkit/local/lib/bashkit/`):
- `ignition/merge.sh` — merge/compile/hash logic (`ignition::gen`, `ignition::merge_read_inline_path`, `ignition::merge_compile_entry`, `ignition::merge_write_entry`, `ignition::gen_config_merge_inlines`)
- `ignition/butane.sh` — `ignition::butane`, the podman wrapper for containerized butane; defines `__BASHKIT_LIB_BUTANE_CONTAINER_WORKDIR` (`/data`) and `__BASHKIT_LIB_BUTANE_CONTAINER_IMAGE` (`quay.io/coreos/butane:release`)
- `podman/podman-secret.sh` — secret create/show helpers (`podman::secret_create_replace_from_stdin`, `podman::secret_showsecret`)

## Butane Config Structure

```
deploy/butane/
  base/               # shared FCOS config (containers, firewalld, sysctl, users, btrfsmaintenance…)
  overlays/
    prod/             # production x86 node ("rick.expresso.lan")
      main.bu         # root config; lists all .bu files to merge under .ignition.config.merge[].inline
      secrets.env     # declares SECRET_FILES array pointing to $HOME key files
      storage/        # disks.bu (partition layout), filesystems.bu (btrfs), luks.bu, raid.bu
      installer/      # install.bu — compiled separately via deploy/installer/Makefile
    staging/          # dev VM overlay (KubeVirt VM fcos-rick-staging on a local k3d cluster, hostname rick-staging)
    rpi4-0/           # Raspberry Pi 4 agent node
```

Each `main.bu` is an FCOS butane config. Its `inline` entries under `.ignition.config.merge[]` are paths to other `.bu` files; the pipeline replaces each path with its compiled ignition JSON (plus a verification hash) before producing the final merged config.

Prod storage layout:
- `root` — boot disk partition 4 (50 GiB), LUKS via TPM2 clevis, btrfs at `/`
- `var` — boot disk partition 5 (remaining), LUKS via keyfile `secrets/var.keyfile.gz`, btrfs at `/var`
- `appdata` — 8 HDDs assembled as mdadm RAID10 (`md-appdata`, far2 layout, 6 active + 2 hot spares, 1024 chunk), LUKS via TPM2 + keyfile `secrets/appdata.keyfile.gz`, btrfs at `/mnt/appdata`

SSH keys are injected via `ssh_authorized_keys_local` referencing pubkey secrets created from `SECRET_FILES` in `secrets.env`.

## Kubernetes Manifests

`hack/bin/kube-manifests-gen.sh` finds directories under `pkg/` matching the given overlay name (`base`/`staging`/`prod`), runs `kustomize build` (`kubectl kustomize --enable-helm`-equivalent) on each, and writes `<app-name>.yaml` to the target manifests path (e.g. `deploy/butane/overlays/prod/files/usr/local/lib/rancher/k3s/server/manifests/custom/`). These generated YAML files are then embedded into the ignition config by butane.

App inclusion is controlled by `apps_enabled` in `hack/env/kube-manifests-gen.env` — **this is an allow-list matched as an ERE against the app's directory name** (`is_enabled()` in `kube-manifests-gen.sh` builds a `(app1|app2|...)` regex from it); an app not listed there is skipped even if its directory exists under `pkg/operators` or `pkg/workloads`. Currently enabled: `cert-manager`, `coredns-custom`, `intel-device-plugins-gpu`, `intel-device-plugins-operator`, `kube-vip`, `local-path-provisioner`, `mariadb-operator`, `mariadb-operator-crds`, `node-feature-discovery`, `traefik-custom`, `jellyfin`, `mariadb-cluster`, `motion`, `v4l2rtspserver`. `pihole` exists under `pkg/workloads/` but is commented out (disabled). `fcos-vm` also exists under `pkg/workloads/` and appears only as a commented-out entry, which it must stay: it is the staging KubeVirt VM, not an in-cluster workload (see "Staging VM"). To enable/disable an app, edit the `apps_enabled` array directly.

## k3s Token Generation

Entry point: `hack/bin/k3s-tokens-generate.sh -p <prefix> [-l <label>]... [-h]` — **removed** in 78a991b along with `hack/lib/`, but the Makefile's `k3s-tokens-generate-*` targets (and `generate-ignition-prod`, `ignition-serve-base` and `ignition-serve-staging`, which depend on them) still call it, so they fail until it is rewritten on bashkit. The paragraph below on secrets describes what it did.
Library: bashkit's `k3s/token-utils.sh` (`hack/vendor/bashkit/local/lib/bashkit/k3s/token-utils.sh`)

Tokens are **pre-generated before any node boots** and embedded into ignition configs so all server nodes share the same `K3S_TOKEN`. Generating on first boot would require out-of-band coordination between nodes.

Creates podman secrets `k3s-token` and `k3s-token-agent` (skips existing secrets with a warning — delete manually to rotate), then produces `<prefix>-secrets.json` and `<prefix>-secretsdata.json` stored as podman secrets. These JSON files are consumed by the podman file secret driver and can be deployed to `/var/lib/containers/storage/secrets/filedriver/` on a remote host via ignition.

`k3s::token_gen` prints a token from the first generator that works: `k3s::token_gen_openssl` (`openssl rand -hex 32`), then `k3s::token_gen_tr`, then `k3s::token_gen_shasum` (`sha256sum`). A generator whose command is missing, or that fails, falls through to the next. Each generator stores its token in a variable the caller names (a nameref), checks it is 64 lowercase hex characters, and keeps it out of xtrace. `k3s::token_gen` prints it with no trailing newline — `podman::secret_create_replace_from_stdin` uses `printf '%s'` (not a here-string) to avoid a `\n` corrupting the stored token.

## Staging VM (k3d + KubeVirt)

Two clusters are involved and must not be conflated:
- **Outer cluster** — a local [k3d](https://k3d.io) cluster (config: `deploy/k3d/staging.yaml`, cluster name `kubevirt-staging`) hosting [KubeVirt](https://kubevirt.io) + CDI (Containerized Data Importer). This is what actually runs the FCOS guest as a `VirtualMachine` resource.
- **Inner cluster** — the k3s cluster that boots *inside* the FCOS guest via the normal ignition pipeline. This is unchanged by any of the above — still driven by `pkg/operators`/`pkg/workloads` + `apps_enabled` (see "Kubernetes Manifests").

`k3d`, `kubectl`, and `helm` are used as **host** binaries for this — unlike the containerized butane/yq/kubectl-kustomize used by the offline manifest pipeline, these commands manage/talk to a live cluster over the network, the same category of host tooling `virsh`/`virt-xml` used to be.

- `hack/bin/k3d-cluster-up.sh -f <k3d_config>` idempotently creates the k3d cluster (`k3d cluster create --config`, name read from `.metadata.name` via the containerized `yq()` wrapper) and installs KubeVirt + CDI via `hack/lib/kubevirt/kubevirt.sh` (`kubevirt_install`, `cdi_install`). `hack/bin/k3d-cluster-down.sh -f <k3d_config>` idempotently deletes it.
- KubeVirt (`v1.9.0`) and CDI (`v1.66.0`) are each defined as two flat `kustomization.yaml`s under `pkg/operators/{kubevirt,cdi}/{operator,cr}/`, each `resources:`-referencing the matching pinned upstream GitHub release URL — reusing the repo's normal kustomize-based operator pattern rather than raw `kubectl apply -f <url>`. `operator`/`cr` are separate kustomizations (not one) because the CR's CRD is only registered once the operator Deployment is running — `kubevirt_install`/`cdi_install` apply+wait on `operator` before applying `cr`. These are applied directly to the k3d/KubeVirt host cluster via `kubectl apply -k`, **not** picked up by `kube-manifests-gen.sh`/`apps_enabled` — deliberately flat (no `base`/`staging`/`prod` subdirectories anywhere under them) so its `find pkg -type d -name "$overlay"` traversal structurally can't match anything inside, keeping them out of any FCOS node's ignition-delivered k3s manifests.
- `hack/bin/kubevirt-vm-manage.sh -k <kustomize_dir> (-c -i <podman_ignition_secret> | -d)` manages the VM (`-i` is only required with `-c`). It runs `kustomize build <kustomize_dir>` (host binary) and reads three names from the result with the containerized `core::yq`: the VM's namespace from the one `Namespace`, and the VM's name and the ignition Secret's name from the one `VirtualMachine` (the Secret's from its `cloudInitConfigDrive` volume's `.secretRef.name`) — there is no separate Secret-name option. With `-c` it checks that the podman secret exists, applies the manifests in a background job, waits for the Namespace's `.status.phase` to be `Active` (a jsonpath wait — Namespaces have no `Active` condition), then server-side applies that Secret (key `userdata`) built from the raw contents of the podman secret (`podman::secret_showsecret | jq` → `tojson | @base64`, equivalent to `kubectl create secret generic <name> --from-literal=userdata=<compact JSON>`), reaps the background apply, and waits for the VM to reach condition `Ready` (each wait times out after `kube::kubectl_wait`'s default 300s). The `cloudInitConfigDrive` volume is how FCOS receives its ignition config under KubeVirt (no qemu fw_cfg involved). The ignition payload only ever flows through pipes, so `XTRACE=1` doesn't trace it. `-d` (delete just the VM, leaving the k3d cluster and KubeVirt/CDI running) is not implemented yet — the script rejects it. The usage says exactly one of `-c`/`-d` is required, but nothing rejects a call with neither yet: it runs the `-c` path.
- `pkg/workloads/fcos-vm/` — the VM's kustomization. `base/` holds the `fcos-vm` `Namespace` and the `VirtualMachine` `fcos`: a registry-sourced `DataVolume` template (CDI pulls `quay.io/fedora/fedora-coreos-kubevirt:stable`) for the OS disk, a masquerade-bound pod-network interface (KubeVirt's default NAT binding — the guest gets no LAN-routable IP; `deploy/butane/overlays/staging/files/etc/NetworkManager/system-connections/staging.nmconnection` is DHCP on `eth0` accordingly, not the static `192.168.150.10` the old passt setup used), and a `cloudinitdisk` volume whose `cloudInitConfigDrive.secretRef` is `ignition-payload`. `overlays/staging/` JSON-patches the VM to name `fcos-rick-staging`, hostname `rick-staging`, and secretRef `ignition-payload-staging` (the patch first `test`s that volume 1 is `cloudinitdisk`). Unlike the flat KubeVirt/CDI kustomizations above, it **does** have a `staging` directory, so the manifest generator's `find` matches it; only its absence from `apps_enabled` keeps it out of the inner cluster's ignition-delivered manifests — never add it there.
- Root `Makefile`: `staging-vm-up` (depends on `generate-ignition-staging` + `k3d-cluster-create-staging`) runs `kubevirt-vm-manage.sh -c -i ignition-payload-staging` (the podman secret `generate-ignition-staging` stores) and `staging-vm-down` runs `kubevirt-vm-manage.sh -d`, both with `-k $(KUBEVIRT_DIR_STAGING)` (`pkg/workloads/fcos-vm/overlays/staging`); `staging-vm-down` fails until `-d` is implemented. `k3d-cluster-create-staging`/`k3d-cluster-delete-staging` drive the outer cluster directly.
- `deploy/k3d/` is the common location for k3d cluster configs (`staging.yaml` today; a future `deploy/k3d/prod.yaml` + `k3d-cluster-create-prod`/`k3d-cluster-delete-prod` targets follow the same pattern, for running KubeVirt directly on the `rick` prod host once it's provisioned).
- `docs/staging-vm.md` has the provisioning flow diagram and measured timings: about 1.5 min from `-c` to VM `Ready` on a clean run, mostly CDI downloading the ~1.07 GB image, so the 300s wait default has ~3.5× headroom. It also covers the stall when the Secret is missing at VM creation: CDI can't import while the temporary virt-launcher pod holds the PVC, and its retry backoff stretched one run to ~13 min.

## Accessing the Staging Cluster

Use the **`kubernetes-mcp` MCP server** as the primary way to access the locally running k3d staging cluster (`kubevirt-staging`, the outer KubeVirt host cluster). Its tools are `mcp__kubernetes-mcp__*`, e.g. `pods_list_in_namespace`, `pods_get`, `pods_log`, `events_list`, `resources_list`/`resources_get`, `vm_troubleshoot`, `vm_guest_info`. They are deferred, so load them with ToolSearch before calling them.

**Only if `kubernetes-mcp` is unavailable** (the server failed to connect, or its tools aren't listed), fall back to host `kubectl` with the local kubeconfig `~/.kube/config`. `k3d-cluster-manage.sh -c` merges the cluster into that file as context `k3d-kubevirt-staging`. Pass `--context k3d-kubevirt-staging` explicitly rather than relying on or switching the current context, and say that you are falling back and why.

This is about ad-hoc access from Claude. The repo's own scripts (`hack/bin/k3d-cluster-manage.sh`, `hack/bin/kubevirt-vm-manage.sh`) call host `kubectl` against the current kubeconfig context by design; don't change them to use the MCP server.

## Ignition Serving

`hack/lib/ignition/serve.sh` defines a `serve()` function that launches a containerized nginx server. The Makefile sources this file and calls `serve` with:
- `-i <ignition_secret>` — podman secret containing the ignition JSON to serve as `config.ign` (optional — omit when ignition is delivered some other way, as staging now does via its KubeVirt `cloudInitConfigDrive` instead of HTTP)
- `-c <ssl_cert>` / `-k <ssl_key>` — podman secret names for the TLS cert/key (required)
- `-s <secret>` — additional podman secret spec passed to `podman run --secret` (repeatable; prod passes the LUKS keyfiles and k3s secretsdata this way, staging passes just `staging-secrets.json`/`staging-secretsdata.json`)

The `ignition-serve-gen-certs-<overlay>` targets (`hack/bin/ignition-gen-serving-certs.sh`) generate a self-signed TLS key+cert (stored as podman secrets `ssl-key-<env>`/`ssl-cert-<env>`) before serving; they no-op with a warning if the secrets already exist.

## Other Directories

- `deploy/installer/` — own `Makefile`; downloads FCOS ISOs/qcow2 images and embeds ignition into them via `hack/vendor/bashkit/local/bin/coreos-installer` (podman wrapper) and `coreos-installer iso customize`. Several targets are commented out or reference stale paths (e.g. `hack/vendor/bashkit/lib/virsh/...` missing the `local/` segment) — verify a target actually runs before relying on it.
- `deploy/k3d/` — k3d cluster configs (see "Staging VM" above)
- `pkg/workloads/fcos-vm/` — the staging KubeVirt `VirtualMachine`/`Namespace` kustomization, applied to the outer k3d cluster by `hack/bin/kubevirt-vm-manage.sh` (see "Staging VM" above)
- `pkg/containers/` — Containerfiles for the custom images (`ffmpeg`, `ffmpeg-rpi`, `motion`, `libcamera`, `rpicam-apps`, `envsubst`, `btrfs-progs`, `archlinuxarm`) pushed to `docker.io/steve51516`. Nothing in the repo builds them any more: their `Makefile` was removed in 78a991b, and the rest of the build tooling (`hack/env/podman/build/*.env` and bashkit's `podman/podman-build.sh`) after it. `docs/examples/container-build-env.md` describes that removed tooling.
- `pkg/charts/` — vendored Helm chart sources; `pkg/schemas/` — JSON value schemas for Helm chart validation
- `docs/` — extended docs (`ignition-pipeline.md`, `storage-layout.md`, `kubernetes.md`, `networking.md`, `node-provisioning.md`, `staging-vm.md`); `docs/subagent-recommendations.md` recommends working directly from this file for Butane/Ignition/FCOS work rather than delegating to a generic infrastructure subagent, since none of the catalogued ones target FCOS specifically

## Overlays and Environments

| Overlay | Node type | Notes |
|---------|-----------|-------|
| `prod` | x86 bare-metal | hostname `rick.expresso.lan`, RAID10 + LUKS |
| `staging` | k3d + KubeVirt VM | dev cluster, VM `fcos-rick-staging` (hostname `rick-staging`) |
| `rpi4-0` | Raspberry Pi 4 | k3s agent node |
