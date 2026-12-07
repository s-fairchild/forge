#!/bin/bash
# Create or update a KubeVirt VirtualMachine from a kustomize directory, along
# with the Secret its cloudInitConfigDrive volume reads the ignition config from
# (filled from a podman secret), in the current kubectl context. Deleting the VM
# (-d) is not implemented yet.

[[ "${XTRACE:-0}" -eq 1 ]] && set -x

# os/bk-bootstrap.sh, sourced below, sets errexit, nounset and pipefail.
set -o noclobber

# shellcheck source=../vendor/bashkit/local/lib/bashkit/os/bk-bootstrap.sh
. "${BASH_SOURCE[0]%/*}/../vendor/bashkit/local/lib/bashkit/os/bk-bootstrap.sh"
# shellcheck source=../vendor/bash-logger/logging.sh
. /dev/null
# shellcheck source=../vendor/bashkit/local/lib/bashkit/os/logger.sh
. /dev/null
import os/logger.sh
# shellcheck source=../vendor/bashkit/local/lib/bashkit/core/yq-utils.sh
. /dev/null
import core/yq-utils.sh
# shellcheck source=../vendor/bashkit/local/lib/bashkit/podman/podman-secret.sh
. /dev/null
import podman/podman-secret.sh
# shellcheck source=../vendor/bashkit/local/lib/bashkit/kube/kube.sh
. /dev/null
import kube/kube.sh
# shellcheck source=../vendor/bashkit/local/lib/bashkit/ignition/butane.sh
. /dev/null
import ignition/butane.sh

usage() {
  cat <<USAGE >&2
Usage: ${0##*/} -k kustomize_dir (-c -i cloud_init_config_drive_payload_podman_secret | -d) [-h]

Builds <kustomize_dir> with kustomize. The manifests must hold exactly one
Namespace, the VM's, and exactly one VirtualMachine with a cloudInitConfigDrive
volume, whose secretRef.name names the Kubernetes Secret for its ignition
config.

With -c, checks that the podman secret <cloud_init_config_drive_payload_podman_secret> exists, applies the
manifests and waits for the Namespace's phase to be Active, then creates or
updates that Secret in it (server-side apply) from the podman secret's raw
contents, under the key userdata. Finally waits for the VM to become Ready.
Each wait gives up after 300s.

-d is not implemented yet.

Options:
  -k kustomize_dir       Path to the kustomize directory for the KubeVirt
                         VirtualMachine, relative to the current directory
                         (e.g. pkg/workloads/fcos-vm/overlays/staging).
                         (required)
  -i cloud_init_config_drive_payload_podman_secret     Podman secret holding the compiled ignition JSON
                         (e.g. ${__BASHKIT_LIB_BUTANE_cloud_init_drive_payload_secret_NAME_PREFIX}staging, which
                         generate-ignition-main.sh -p staging stores).
                         (required with -c; not needed with -d)
  -c                     Create or update the VM and its ignition Secret.
  -d                     Delete the VM. Not implemented yet; the script exits
                         with an error if it is given.
  -h                     Print this help message and exit.

Exactly one of -c or -d is required.
USAGE
}

# main()
#
# Parses and checks the options, builds the VirtualMachine kustomize directory,
# reads the VM's namespace from the Namespace in its manifests, and checks that
# the podman secret exists. Applies the manifests in a background job and
# waits for that namespace's phase to be Active, then reads the ignition
# Secret's name from the VirtualMachine's cloudInitConfigDrive volume
# (.secretRef.name), builds the Secret from the podman secret's raw contents
# and applies it there. The Secret can only be created once its namespace
# exists, which is why the manifests are applied first. Finally reads the VM's
# name from the manifests, waits for the background apply to finish, and waits
# for the VM to become Ready. Both waits use kube::kubectl_wait's default
# timeout of 300s.
#
# Globals:
#   SCRIPT_NAME                                Read; set_script_name makes it <name>_main.
#   __BASHKIT_CORE_BOOLEAN_TRUE                Read to set the -c/-d flag values.
# Arguments:
#   -k kustomize_dir       Path to the kustomize directory for the KubeVirt
#                          VirtualMachine. (required)
#   -i cloud_init_config_drive_payload_podman_secret     Podman secret holding the compiled ignition JSON.
#                          (required with -c)
#   -c                     Create or update the VM and its ignition Secret.
#   -d                     Delete the VM. Not implemented yet; rejected.
#   -h                     Print usage and return 0.
#   Exactly one of -c or -d is required.
# Outputs:
#   Progress/log lines, including kubectl's output; usage text to stderr on -h
#   or an option error. An error and stack trace on any failure that returns
#   1; a failed wait logs only kubectl's output, at ERROR level. The ignition
#   payload only passes through pipes, never a variable or a command's
#   arguments, so XTRACE=1 doesn't trace it.
# Returns:
#   0 on success or -h. 1 on a bad or duplicate option, a missing -k, -c
#   without -i, or -d; a failed kustomize build or yq lookup; a missing
#   podman secret; or a failed Secret or background apply. A failed wait
#   exits the script with status 1 through errexit.
main() {
  os::logger_init --name "${0##*/}:${FUNCNAME[0]}"
  log_debug "Starting ${FUNCNAME[0]}($(IFS=' '; echo "$*"))"

  local kustomize_dir="" cloud_init_config_drive_payload_podman_secret=""
  local create="" delete="" opt
  local -i OPTIND=1
  while getopts ':k:i:cdh' opt; do
    case "${opt}" in
      k)
        if ! core::is_option_arg_dup "${opt}" "${kustomize_dir}"; then
          usage
          return 1
        fi
        kustomize_dir="${OPTARG}"
        ;;
      c)
        if ! core::is_option_arg_dup "${opt}" "${create}"; then
          usage
          return 1
        fi
        create="${__BASHKIT_CORE_BOOLEAN_TRUE}"
        ;;
      d)
        if ! core::is_option_arg_dup "${opt}" "${delete}"; then
          usage
          return 1
        fi
        delete="${__BASHKIT_CORE_BOOLEAN_TRUE}"
        ;;
      i)
        if ! core::is_option_arg_dup "${opt}" "${cloud_init_config_drive_payload_podman_secret}"; then
          usage
          return 1
        fi
        cloud_init_config_drive_payload_podman_secret="${__BASHKIT_LIB_BUTANE_IGNITION_PAYLOAD_SECRET_NAME_PREFIX}${OPTARG}"
        log_info "ignition payload secret will be used: ${cloud_init_config_drive_payload_podman_secret}"
        ;;
      h) usage; return 0 ;;
      :)
        usage
        os::throw "$(basename "${0}") -${OPTARG} operand is required." || return
        ;;
      ?)
        usage
        os::throw "$(basename "${0}") -${OPTARG} option is unknown." || return
        ;;
    esac
  done
  shift $((OPTIND - 1))
  readonly kustomize_dir create delete cloud_init_config_drive_payload_podman_secret
  log_debug "$(declare -p kustomize_dir create delete cloud_init_config_drive_payload_podman_secret)"

  if [[ -n "${create}" ]] && [[ -z "${cloud_init_config_drive_payload_podman_secret}" ]]; then
    usage
    os::throw "[-c -i] create mode requires the podman ignition payload secret name." || return
  elif [[ -z "${kustomize_dir}" ]]; then
    usage
    os::throw "$(basename "${0}") -k [kustomize_dir] operand must be provided." || return
  fi

  log_info "Building manifests from kustomize directory ${kustomize_dir}"
  local fcos_vm_manifests_yaml
  if ! fcos_vm_manifests_yaml="$(kube::kustomize_build "${kustomize_dir}")"; then
    os::throw "kustomize build failed: ${kustomize_dir}" || return
  fi
  readonly fcos_vm_manifests_yaml

  # TODO troubleshoot // error("no cloudInitConfigDrive secretRef in VirtualMachine"))     })
  local manifest_vars fcos_vm_namespace fcos_vm_name cloud_init_config_drive_k8s_secret
  if ! manifest_vars="$(
    core::yq eval-all -o shell '[.] | {
      "fcos_vm_namespace": ((.[] | select(.kind == "Namespace") | .metadata.name)
        // error("no Namespace in manifests")),
      "fcos_vm_name": ((.[] | select(.kind == "VirtualMachine") | .metadata.name)
        // error("no VirtualMachine in manifests")),
      "cloud_init_config_drive_k8s_secret": (
          (.[] | select(.kind == "VirtualMachine")
          | .spec.template.spec.volumes[] | select(has("cloudInitConfigDrive"))
          | .cloudInitConfigDrive.secretRef.name)
          // error("no cloudInitConfigDrive secretRef in VirtualMachine")
        )
    }' <<< "${fcos_vm_manifests_yaml}"
  )"; then
    os::throw "failed to read names from manifests." || return
  fi
  log_debug "Made it."
  log_debug "${manifest_vars}"

  eval "${manifest_vars}"
  unset manifest_vars
  readonly fcos_vm_namespace fcos_vm_name cloud_init_config_drive_k8s_secret
  log_debug "$(declare -p fcos_vm_namespace fcos_vm_name cloud_init_config_drive_k8s_secret)"

  if [[ -n "${create}" ]]; then
    kubevirt_vm_create "${fcos_vm_namespace}" \
      "${fcos_vm_name}" \
      "${cloud_init_config_drive_payload_podman_secret}" \
      "${cloud_init_config_drive_k8s_secret}" \
      fcos_vm_manifests_yaml
  elif [[ -n "${delete}" ]]; then
    kubevirt_vm_delete "${fcos_vm_namespace}" \
      "${fcos_vm_name}" \
      fcos_vm_manifests_yaml
  fi
}

kubevirt_vm_create() {
  SCRIPT_NAME="${SCRIPT_NAME:-}:${FUNCNAME[0]}"
  log_debug "Starting ${FUNCNAME[0]}($(IFS=' '; echo "$*"))"

  core::require_operands 5 "$@" || return
  local -r vm_ns="$1"
  local -r vm_name="$2"
  local -r cloud_init_drive_payload_secret="$3"
  local -r cloud_init_drive_k8s_secret="$4"
  core::require_nameref "$5" || return
  local -n manifests="$5"

  if ! podman::secret_exists "${cloud_init_drive_payload_secret}"; then
    os::throw "podman secret does not exist: ${cloud_init_drive_payload_secret}" || return
  fi

  if ! core::yq eval 'select(.kind == "Namespace")' <<< "${manifests}" \
    | kube::kubectl_apply - --cascade=foreground; then
    os::throw "failed to create namespace: ${vm_ns}" || return
  else
    # A Namespace has no Active condition, only .status.phase, so this waits on
    # a jsonpath. No quotes around it: kube::kubectl_wait passes this string to
    # kubectl as one argument, with no shell to strip them, and kubectl rejects
    # a quoted expression.
    kube::kubectl_wait -r "namespace/${vm_ns}" -c "--for=jsonpath={.status.phase}=Active"
  fi

  log_info "Applying Secret ${cloud_init_drive_k8s_secret} in namespace ${vm_ns} from podman secret ${cloud_init_drive_payload_secret}"
  # Secret data values are base64: tojson re-serializes the ignition JSON as one
  # compact string, which @base64 encodes under the userdata key the
  # cloudInitConfigDrive volume reads.
  if ! podman::secret_showsecret "${cloud_init_drive_payload_secret}" \
    | jq -c \
      --arg name "${cloud_init_drive_k8s_secret}" \
      --arg ns "${vm_ns}" \
      '{
        apiVersion: "v1",
        kind: "Secret",
        metadata: {name: $name, namespace: $ns},
        data: {userdata: (tojson | @base64)}
      }' \
    | kube::kubectl_apply - --server-side; then

    os::throw "Failed to create secret ${cloud_init_drive_k8s_secret} in namespace ${vm_ns}" \
      || return
  fi

  if ! core::yq eval \
      'select(.kind == "VirtualMachine")' \
      <<< "${manifests}" \
      | kube::kubectl_apply - --cascade=foreground; then
    os::throw "failed to apply VirtualMachine: ${vm_name}" || return
  else
    kube::kubectl_wait -n "${vm_ns}" \
      -t 600s \
      -c "--for=condition=Ready" \
      -r "virtualmachines/${vm_name}"
  fi
}

kubevirt_vm_delete() {
  SCRIPT_NAME="${SCRIPT_NAME:-}:${FUNCNAME[0]}"
  log_debug "Starting ${FUNCNAME[0]}($(IFS=' '; echo "$*"))"

  core::require_operands 3 "$@" || return
  local -r vm_ns="$1"
  local -r vm_name="$2"
  core::require_nameref "$3" || return
  local -n manifests="$3"

  log_info "Deleting VirtualMachine ${vm_name} in namespace ${vm_ns}"
  if ! core::yq eval 'select(.kind == "VirtualMachine")' <<< "${manifests}" \
    | kube::kubectl_delete - --ignore-not-found --cascade=foreground; then
    os::throw "failed to delete VirtualMachine ${vm_name} in namespace ${vm_ns}" \
      || return
  fi
}

main "$@"
