#!/usr/bin/env bash
# The action prepends the CILIUM_CLI_* settings below to this script when it installs it.

set -euo pipefail

: "${CILIUM_CLI_IMAGE:?}" "${CILIUM_CLI_KUBECONFIG:?}" "${CILIUM_CLI_WORKDIR:?}"
read -r -d '' -a read_only <<< "${CILIUM_CLI_READ_ONLY_PATHS:-}" || true
read -r -d '' -a outputs <<< "${CILIUM_CLI_OUTPUT_FILES:-}" || true

mkdir -p "${CILIUM_CLI_WORKDIR}"
work="$(cd -P -- "${CILIUM_CLI_WORKDIR}" && pwd)"
host="${PWD}"
staged=0

# No container can reach the stage directory, so an entry tested there keeps its type; its content can still change.
move_file() {
  local entry="${stage}/$((staged += 1))"
  [[ -f "${1}" && ! -L "${1}" ]] || return 0
  mv -f -T -- "${1}" "${entry}" || return 0
  [[ -f "${entry}" && ! -L "${entry}" ]] || return 0
  [[ -d "${2%/*}" ]] || mkdir -p -- "${2%/*}" || return 0
  mv -f -T -- "${entry}" "${2}" || return 0
}

# Moves back only regular files that match the output patterns, from directories that are still the real ones.
move_back() {
  local pattern dir f
  stage="$(mktemp -d -- "${work}.stage.XXXXXX")" || return 0
  shopt -s nullglob
  for pattern in "${outputs[@]}"; do
    dir="$(dirname -- "${pattern}")"
    if [[ "${dir}" == "." ]]; then
      for f in "${work}"/${pattern}; do
        move_file "${f}" "${host}/${f##*/}"
      done
      continue
    fi
    [[ ! -L "${host}/${dir}" ]] || continue
    cd -P -- "${work}/${dir}" 2>/dev/null && [[ "$(readlink /proc/self/cwd)" == "${work}/${dir}" ]] || continue
    for f in ${pattern##*/}; do
      move_file "${f}" "${host}/${dir}/${f}"
    done
  done
  rm -rf -- "${stage}" 2>/dev/null || true
}

for pattern in "${outputs[@]}"; do
  dir="$(dirname -- "${pattern}")"
  if [[ "${pattern}" == /* || "${pattern}" == */ || "${dir}" == */* || "${dir}" == .?* || "${dir}" == *[\*\?\[]* ]]; then
    echo "cilium: output pattern ${pattern} must be NAME or DIR/NAME" >&2
    exit 1
  fi
  if [[ "${dir}" != "." ]]; then
    if [[ -L "${work}/${dir}" ]]; then
      rm -f -- "${work:?}/${dir}"
    fi
    mkdir -p "${work}/${dir}"
  fi
done

args=(
  --rm --network host
  --user "$(id -u):$(id -g)" --cap-drop ALL --security-opt no-new-privileges
  -e HOME=/tmp -e GITHUB_WORKFLOW_REF
  -v "${work}:/work" -w /work
)

if [[ -f "${CILIUM_CLI_KUBECONFIG}" && ! -L "${CILIUM_CLI_KUBECONFIG}" ]]; then
  args+=(-v "${CILIUM_CLI_KUBECONFIG}:/kube/config:ro" -e KUBECONFIG=/kube/config)
elif [[ -e "${CILIUM_CLI_KUBECONFIG}" || -L "${CILIUM_CLI_KUBECONFIG}" ]]; then
  echo "cilium: ${CILIUM_CLI_KUBECONFIG} is not a regular file, refusing to mount it" >&2
  exit 1
fi

# Mount points of a running container stay in place, so only replace entries of the wrong type.
shopt -s nullglob
for pattern in "${read_only[@]}"; do
  for p in ${pattern}; do
    if [[ "${p}" == */* || "${p}" == .* ]]; then
      echo "cilium: read-only path ${p} must be a top-level name in the working directory" >&2
      exit 1
    fi
    if [[ -L "${host}/${p}" ]] || [[ ! -d "${host}/${p}" && ! -f "${host}/${p}" ]]; then
      continue
    fi
    if [[ -L "${work}/${p}" ]] || { [[ -d "${host}/${p}" ]] && [[ -e "${work}/${p}" && ! -d "${work}/${p}" ]]; } ||
       { [[ -f "${host}/${p}" ]] && [[ -e "${work}/${p}" && ! -f "${work}/${p}" ]]; }; then
      rm -rf -- "${work:?}/${p}"
    fi
    args+=(-v "${host}/${p}:/work/${p}:ro")
  done
done
shopt -u nullglob

trap 'move_back || true' EXIT
docker run "${args[@]}" "${CILIUM_CLI_IMAGE}" cilium "$@"
