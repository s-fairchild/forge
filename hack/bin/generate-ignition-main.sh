#!/bin/bash
# Compile a root butane config and every config it merges inline into one
# ignition document, and store it as the podman secret
# ignition-payload-<secret_suffix>. See usage().

[[ "${XTRACE:-0}" -eq 1 ]] && set -x

set -o noclobber

# shellcheck source=../lib/git/submodule.sh
. "${BASH_SOURCE[0]%/*}/../lib/git/submodule.sh"
git::submodule_require "${BASH_SOURCE[0]%/*}/../vendor/bashkit/local/lib/bashkit/os/bk-bootstrap.sh"
# Sourced, not imported: `import` is defined by the bootstrap itself.
# shellcheck source=../vendor/bashkit/local/lib/bashkit/os/bk-bootstrap.sh
. "${BASH_SOURCE[0]%/*}/../vendor/bashkit/local/lib/bashkit/os/bk-bootstrap.sh"
# Sourcing /dev/null to allow shellcheck to follow the provided sources.
# The directives are only following if . or source is passed next.
#
# shellcheck source=../vendor/bash-logger/logging.sh
. /dev/null
# shellcheck source=../vendor/bashkit/local/lib/bashkit/os/logger.sh
. /dev/null
import os/logger.sh
# shellcheck source=../vendor/bashkit/local/lib/bashkit/core/contract-utils.sh
. /dev/null
import core/contract-utils.sh
# shellcheck source=../vendor/bashkit/local/lib/bashkit/ignition/ignition.sh
. /dev/null
import ignition/ignition.sh
# shellcheck source=../vendor/bashkit/local/lib/bashkit/podman/podman-secret.sh
. /dev/null
import podman/podman-secret.sh

usage() {
  cat <<USAGE >&2
Usage: ${0##*/} -f butane_file [-p secret_suffix] [-s secret_name]...
                 [-l label]... [-h]

Recursively compile a root butane config, merging its inline references, and
store the resulting ignition JSON as the podman secret
ignition-payload-<secret_suffix>, replacing any secret of that name.

Options:
  -f butane_file    Path to the root butane config to compile and merge.
                    (required)
  -p secret_suffix  Suffix appended to "ignition-payload-" to form the podman
                    secret name (e.g. -p prod stores the result as
                    "${__BASHKIT_LIB_BUTANE_IGNITION_PAYLOAD_SECRET_NAME_PREFIX}prod"). (default: the name of the
                    directory holding butane_file, e.g. "prod" for
                    deploy/butane/overlays/prod/main.bu)
  -s secret_name    Podman secret name to mount into the butane container as
                    a file under files/secrets/<secret_name>. May be
                    specified multiple times.
  -l label          Additional "key=value" label to attach to the
                    ignition-payload-<secret_suffix> secret. May be specified
                    multiple times.
  -h                Print this help message and exit.

Besides any -l labels, the secret is labeled with:
  butane_spec_variant  The butane config's top-level variant (e.g. fcos).
  butane_spec_version  The butane config's top-level version (e.g. 1.7.0).
  butane_bin_version   The output of butane --version.
  butane_image_digest  The repo digest of the butane container image that
                       compiled it.
USAGE
}

# main()
#
# Entry point: parses CLI flags, merges the root butane config's inline
# references into a single ignition document with
# ignition::gen_config_merge_inlines, and stores the compiled result as the
# podman secret ignition-payload-<secret_suffix> with
# podman::secret_create_replace_from_stdin. secret_suffix is -p's value or,
# without -p, the name of the directory holding the butane file. The secret
# carries the -l labels, the butane_* labels listed in usage(), and the
# provenance labels podman::secret_create_replace_from_stdin adds itself.
#
# Globals:
#   __BASHKIT_LIB_BUTANE_CONTAINER_IMAGE  Read: the butane image whose repo
#                                         digest goes in butane_image_digest.
# Arguments:
#   See usage().
# Outputs:
#   Log lines, including the chosen secret name; usage text to stderr on
#   -h/bad options.
# Returns:
#   0 on success or -h; non-zero (via os::throw) on any option, merge, or
#   secret-store failure.
main() {
  os::logger_init --name "${0##*/}:${FUNCNAME[0]}"
  log_debug "Starting ${FUNCNAME[0]}($(IFS=' '; echo "$*"))"

  local -a labels=() secret_mounts=()
  local ignition_payload_secret_name="" butane_file="" opt
  # -p's value, or the butane file's directory name, is appended to this.
  local -i OPTIND=1
  while getopts ':s:p:l:f:h' opt; do
    case "${opt}" in
      p)
        core::is_option_arg_dup "${opt}" "${ignition_payload_secret_name}"
        ignition_payload_secret_name="${__BASHKIT_LIB_BUTANE_IGNITION_PAYLOAD_SECRET_NAME_PREFIX}${OPTARG}"
        ;;
      s) secret_mounts+=("${OPTARG}"); ;;
      l) labels+=("-${opt}" "${OPTARG}"); ;;
      f)
        core::is_option_arg_dup "${opt}" "${butane_file}"
        butane_file="${OPTARG}"
        ;;
      h) usage; return 0; ;;
      :)
        usage
        os::throw "-${OPTARG} operand is required." || return
        ;;
      ?)
        usage
        os::throw "-${OPTARG} option is unknown." || return
        ;;
    esac
  done
  shift $((OPTIND - 1))
  readonly butane_file

  if [[ -z "${butane_file}" ]]; then
    usage
    os::throw "-f option must be provided." || return
  elif [[ ! -f "${butane_file}" ]]; then
    usage
    os::throw "file not found: ${butane_file}" || return
  fi

  if [[ -z "${ignition_payload_secret_name}" ]]; then
    log_debug "Generating ignition payload podman secret name based on the parent directory of the butane file."
    # Without -p, name the secret after the directory holding the butane file:
    # deploy/butane/overlays/prod/main.bu -> ignition-payload-prod. realpath -s
    # makes a bare (main.bu) or ./-relative path absolute without resolving
    # symlinks, so the file always has a named parent directory to use.
    local butane_dir
    if ! butane_dir="$(realpath -s -- "${butane_file}")"; then
      os::throw "failed to resolve the directory of: ${butane_file}" || return
    fi
    butane_dir="${butane_dir%/*}"
    log_warn "No -p was given. Using the butane file's directory name as the podman secret suffix: ${butane_dir##*/}"
    ignition_payload_secret_name="${__BASHKIT_LIB_BUTANE_IGNITION_PAYLOAD_SECRET_NAME_PREFIX}${butane_dir##*/}"
  fi
  readonly ignition_payload_secret_name
  log_info "Ignition payload will be saved in podman secret: ${ignition_payload_secret_name}"

  log_debug "$(declare -p ignition_payload_secret_name labels butane_file)"

  # shellcheck disable=SC2034  # ignition_main is populated by name via nameref in ignition::gen_config_merge_inlines()
  local ignition_main
  if ! ignition::gen_config_merge_inlines "${butane_file}" ignition_main secret_mounts; then
    os::throw "failed to compile merged butane inline configs into JSON: ${butane_file}" || return
  fi

  # yq -o shell prints the map as butane_variant=... and butane_version=...
  # lines, which eval assigns to these locals.
  local butane_variant butane_version
  eval "$(
    core::yq -o shell \
      '{"butane_variant": .variant, "butane_version": .version}' \
      "${butane_file}"
  )"
  readonly butane_variant butane_version

  # TODO create a reusable library function that will add labels into an array with -l for the user.
  labels+=(
    "-l"
    "butane_spec_version=${butane_version}"
    "-l"
    "butane_spec_variant=${butane_variant}"
    "-l"
    "butane_bin_version=$(ignition::butane -- --version)"
    "-l"
    # TODO move this into local/lib/podman/ and/or ignition/butane.sh
    # Returns RepoDigest array element that matches the Digest string of the image used.
    "butane_image_digest=$(
      podman image \
        inspect \
        "${__BASHKIT_LIB_BUTANE_CONTAINER_IMAGE}" \
        --format '{{$d := .Digest}}{{range .RepoDigests}}{{if eq (index (split . "@") 1) $d}}{{.}}{{end}}{{end}}'
    )"
  )

  local ignition_payload_podman_secret_id
  if ! ignition_payload_podman_secret_id="$(
      podman::secret_create_replace_from_stdin "${labels[@]}" \
        "${ignition_payload_secret_name}" \
        <<< "${ignition_main}"
    )"; then

    os::throw "failed to create podman secret: ${ignition_payload_secret_name}" || return
  fi

  podman secret \
    inspect \
    --pretty \
    "${ignition_payload_podman_secret_id}"
}

main "$@"
