#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${REPO_ROOT}/launch/lib/iap_tunnel.sh"
MR_DIR="${REPO_ROOT}/UB-MR"
MR_CONTAINER_NAME="ub-mr-container"

export BUILD_FOLDER="${BUILD_FOLDER:-v1.1.0}"
export CARLA_ARGS="${CARLA_ARGS:--prefernvidia -quality-level=Epic -nosound}"
export UB_AUTOWARE_CARLA_TOP_LIDAR_ONLY="${UB_AUTOWARE_CARLA_TOP_LIDAR_ONLY:-1}"
export UB_AUTOWARE_EGO_ONLY_PERCEPTION="${UB_AUTOWARE_EGO_ONLY_PERCEPTION:-1}"
export UB_AUTOWARE_CARLA_PLANNING_PRESET="${UB_AUTOWARE_CARLA_PLANNING_PRESET:-1}"
export UB_AUTOWARE_CONTROL_MODE_SHIM="${UB_AUTOWARE_CONTROL_MODE_SHIM:-0}"
export AUTOWARE_PLANNING_MODULE_PRESET="${AUTOWARE_PLANNING_MODULE_PRESET:-ub_carla}"
# UB-MR connects directly to the remote server through its Main Menu.
export UB_CARLA_EXTRA_SERVICES="${UB_CARLA_EXTRA_SERVICES:-}"

UB_MR_BUILD_FOLDER="${UB_MR_BUILD_FOLDER:-0.0.9}"
UB_MR_LOCALIZATION="${UB_MR_LOCALIZATION:-1}"
UB_KEEP_MR="${UB_KEEP_MR:-0}"

DRY_RUN=0
USE_IAP=0
LOCAL_STACK=0
MR_STARTED=0
MR_LOCALIZATION_STARTED=0
MR_RUN_PID=""
MR_WAIT_PID=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [--iap] [--local-stack] [--dry-run] [--help]

Without --iap, start UB-MR alongside local UB-CARLA and Autoware.
Autoware's ROS launch stays in the foreground for logs and Ctrl+C cleanup.

With --iap, open a managed GCP/IAP Redis tunnel and run the UB-MR player.
Add --local-stack to also start local CARLA, Autoware, and the CARLA
localization bridge (unless UB_MR_LOCALIZATION=0).
In UB-MR's Server connection menu use 127.0.0.1, port
${UB_IAP_LOCAL_REDIS_PORT:-16390}, and the remote Redis password. The tunnel
closes when this launcher exits, including when UB_KEEP_MR=1.
VM defaults: carla / buf-prj-digitaltwin-svxz / us-central1-a.
Override UB_IAP_INSTANCE, UB_IAP_PROJECT, UB_IAP_ZONE, UB_IAP_REDIS_HOST,
UB_IAP_REDIS_PORT, or UB_IAP_LOCAL_REDIS_PORT as needed.

Defaults:
  UB_MR_BUILD_FOLDER=${UB_MR_BUILD_FOLDER}
  BUILD_FOLDER=${BUILD_FOLDER}
  CARLA_ARGS=${CARLA_ARGS}
  UB_CARLA_EXTRA_SERVICES=${UB_CARLA_EXTRA_SERVICES}
  UB_MR_LOCALIZATION=${UB_MR_LOCALIZATION}
  UB_KEEP_MR=${UB_KEEP_MR}

Useful overrides:
  UB_MR_BUILD_FOLDER=0.0.7 $(basename "$0")
  UB_MR_LOCALIZATION=0 $(basename "$0")
  UB_KEEP_MR=1 $(basename "$0")
  BUILD_FOLDER=v1.0.0 $(basename "$0")
  CARLA_ARGS="-prefernvidia -quality-level=Epic -nosound" $(basename "$0")

Options:
  --iap          Run the player with a Redis IAP tunnel; requires authenticated gcloud and ssh.
  --local-stack  Also start local CARLA and Autoware when using --iap.
  --dry-run      Validate local prerequisites and preview the selected launch.
  --help         Show this help text.
EOF
}

has_running_container() {
  docker ps --format '{{.Names}}' | grep -qx "${MR_CONTAINER_NAME}"
}

collect_preflight_failures() {
  local failures_ref="$1"
  local -n preflight_failures="${failures_ref}"

  if ! command -v docker >/dev/null 2>&1; then
    preflight_failures+=("Docker is not installed or not on PATH.")
  fi

  if [[ ! -x "${MR_DIR}/run_ub_mr.sh" ]]; then
    preflight_failures+=("Missing executable UB-MR Docker launcher: ${MR_DIR}/run_ub_mr.sh")
  fi

  if [[ ! -f "${MR_DIR}/Builds/${UB_MR_BUILD_FOLDER}/UB-MR.x86_64" ]]; then
    preflight_failures+=("Missing UB-MR player: ${MR_DIR}/Builds/${UB_MR_BUILD_FOLDER}/UB-MR.x86_64")
  fi

  if [[ "${LOCAL_STACK}" -eq 1 ]]; then
    if [[ ! -x "${REPO_ROOT}/launch/launch_autoware_carla.sh" ]]; then
      preflight_failures+=("Missing executable Autoware/CARLA launcher: ${REPO_ROOT}/launch/launch_autoware_carla.sh")
    fi

    if [[ ! -x "${REPO_ROOT}/CARLA/start_autoware_carla.sh" ]]; then
      preflight_failures+=("Missing executable Autoware launcher: ${REPO_ROOT}/CARLA/start_autoware_carla.sh")
    fi
  fi
}

run_preflight() {
  local failures=()
  collect_preflight_failures failures

  if [[ ${#failures[@]} -gt 0 ]]; then
    echo "Preflight failed:"
    local failure
    for failure in "${failures[@]}"; do
      echo "  - ${failure}"
    done
    return 1
  fi
}

print_dry_run() {
  if [[ "${USE_IAP}" == 1 ]]; then
    ub_iap_preview redis
  fi
  cat <<EOF
Dry run passed for UB-MR launcher. The launcher would run:

  cd ${MR_DIR}
  ./run_ub_mr.sh ${UB_MR_BUILD_FOLDER} /app/ub-mr.sh

UB-MR launch settings:
  ub_mr_build_folder=${UB_MR_BUILD_FOLDER}
  ub_mr_player=${MR_DIR}/Builds/${UB_MR_BUILD_FOLDER}/UB-MR.x86_64
  ub_keep_mr=${UB_KEEP_MR}
EOF

  if [[ "${LOCAL_STACK}" -ne 1 ]]; then
    echo "The Redis tunnel stays open until the UB-MR player exits or the launcher is stopped."
    return 0
  fi

  if [[ "${UB_MR_LOCALIZATION}" == "1" ]]; then
    cat <<EOF

Then start the local CARLA localization bridge:
  docker exec -d ${MR_CONTAINER_NAME} bash -lc 'ros2 launch mr_pkg carla_localization.launch.py'
EOF
  fi

  cat <<EOF

Then it would delegate to:

  BUILD_FOLDER=${BUILD_FOLDER} \\
  CARLA_ARGS=${CARLA_ARGS} \\
  UB_CARLA_EXTRA_SERVICES="${UB_CARLA_EXTRA_SERVICES}" \\
  ${REPO_ROOT}/launch/launch_autoware_carla.sh --dry-run

Local stack settings:
  ub_mr_localization=${UB_MR_LOCALIZATION}
  carla_build_folder=${BUILD_FOLDER}
  carla_extra_services=${UB_CARLA_EXTRA_SERVICES}
EOF
}

wait_for_mr_container() {
  echo "Waiting for ${MR_CONTAINER_NAME} to start..."
  for _ in {1..60}; do
    if has_running_container; then
      echo "UB-MR container is running."
      return 0
    fi

    if [[ -n "${MR_RUN_PID}" ]] && ! kill -0 "${MR_RUN_PID}" >/dev/null 2>&1; then
      echo "Error: UB-MR launcher exited before the container started." >&2
      wait "${MR_RUN_PID}" || true
      return 1
    fi

    sleep 1
  done

  echo "Error: timed out waiting for ${MR_CONTAINER_NAME}." >&2
  return 1
}

start_mr() {
  if has_running_container; then
    echo "UB-MR container '${MR_CONTAINER_NAME}' is already running; reusing it."
    return 0
  fi

  echo "Starting UB-MR player build ${UB_MR_BUILD_FOLDER}..."
  (
    cd "${MR_DIR}"
    exec ./run_ub_mr.sh "${UB_MR_BUILD_FOLDER}" /app/ub-mr.sh
  ) &
  MR_RUN_PID="$!"
  MR_STARTED=1

  wait_for_mr_container
}

wait_for_mr_exit() {
  if [[ -n "${MR_RUN_PID}" ]]; then
    wait "${MR_RUN_PID}"
    return
  fi

  # A reused container has no player process for this shell to wait on.
  local wait_status=0
  docker wait "${MR_CONTAINER_NAME}" >/dev/null &
  MR_WAIT_PID="$!"
  wait "${MR_WAIT_PID}" || wait_status="$?"
  MR_WAIT_PID=""
  return "${wait_status}"
}

start_mr_localization() {
  if [[ "${UB_MR_LOCALIZATION}" != "1" ]]; then
    return 0
  fi

  echo "Starting UB-MR CARLA localization bridge."
  docker exec -d "${MR_CONTAINER_NAME}" bash -lc '
set -eo pipefail
source /app/ub-mr-env.sh
ROS_ENV_SCRIPT="${UB_MR_ROS_ENV_SCRIPT:-/app/Scripts/host_ros2_env.bash}"
if [[ -f "${ROS_ENV_SCRIPT}" ]]; then
  source "${ROS_ENV_SCRIPT}"
fi
exec ros2 launch mr_pkg carla_localization.launch.py
'
  MR_LOCALIZATION_STARTED=1
}

stop_mr_localization() {
  if [[ "${MR_LOCALIZATION_STARTED}" -ne 1 ]]; then
    return 0
  fi

  if has_running_container; then
    echo "Stopping UB-MR localization bridge."
    docker exec "${MR_CONTAINER_NAME}" bash -lc '
pkill -INT -f "ros2 launch mr_pkg carla_localization.launch.py" || true
sleep 1
pkill -TERM -f "ros2 launch mr_pkg carla_localization.launch.py" || true
pkill -TERM -f "mr_pkg.*carla_localization" || true
' >/dev/null 2>&1 || true
  fi
  MR_LOCALIZATION_STARTED=0
}

cleanup() {
  local exit_code="$?"

  if [[ -n "${MR_WAIT_PID}" ]]; then
    kill "${MR_WAIT_PID}" >/dev/null 2>&1 || true
    wait "${MR_WAIT_PID}" >/dev/null 2>&1 || true
  fi

  if [[ "${UB_KEEP_MR}" != "1" ]]; then
    stop_mr_localization

    if [[ "${MR_STARTED}" -eq 1 ]]; then
      echo "Stopping UB-MR container. Set UB_KEEP_MR=1 to leave it running."
      docker rm -f "${MR_CONTAINER_NAME}" >/dev/null 2>&1 || true
      MR_STARTED=0
    fi
  fi

  if [[ -n "${MR_RUN_PID}" && "${UB_KEEP_MR}" != "1" ]] && ! wait "${MR_RUN_PID}" >/dev/null 2>&1; then
    true
  fi

  ub_iap_cleanup
  exit "${exit_code}"
}

for arg in "$@"; do
  case "${arg}" in
    --iap)
      USE_IAP=1
      ;;
    --local-stack)
      LOCAL_STACK=1
      ;;
    --dry-run)
      DRY_RUN=1
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: ${arg}" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "${USE_IAP}" -eq 0 ]]; then
  LOCAL_STACK=1
fi

if [[ "${DRY_RUN}" -eq 1 ]]; then
  run_preflight
  print_dry_run
  if [[ "${LOCAL_STACK}" -eq 1 ]]; then
    printf '\nDelegated Autoware/CARLA dry run:\n'
    exec "${REPO_ROOT}/launch/launch_autoware_carla.sh" --dry-run
  fi
  exit 0
fi

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ "${USE_IAP}" == 1 ]]; then
  ub_iap_start redis
  echo "UB-MR Server connection: 127.0.0.1:${UB_IAP_LOCAL_REDIS_PORT:-16390}; enter the remote Redis password in the menu."
fi

start_mr

if [[ "${LOCAL_STACK}" -eq 1 ]]; then
  start_mr_localization
  "${REPO_ROOT}/launch/launch_autoware_carla.sh"
else
  wait_for_mr_exit
fi
