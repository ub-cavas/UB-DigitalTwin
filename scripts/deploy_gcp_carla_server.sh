#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: deploy_gcp_carla_server.sh [options]

Creates a GPU VM for the multi-agent CARLA/Redis server from a prepared
machine image, trying each zone that offers the GPU until one has capacity.
Also creates the IAP SSH firewall rule and the region's Cloud NAT if missing.

The VM has no public IP. Clients reach it through IAP with the launchers'
--iap option; this script prints the UB_IAP_* values they need.

Options:
  --project ID          GCP project to deploy into (default: active gcloud project)
  --name NAME           VM name (default: carla)
  --gpu l4|t4           GPU type (default: l4). l4 uses g2-standard-8,
                        t4 uses n1-standard-8.
  --machine-type TYPE   Override the machine type for the selected GPU.
  --zones "Z1 Z2 ..."   Try exactly these zones, in order.
  --zone-prefix PREFIX  Otherwise try every zone offering the GPU whose name
                        starts with PREFIX (default: us-; empty for all).
  --image-family NAME   Image family to boot from (default: ub-carla-server).
  --image-project ID    Project that owns the image (default: --project).
  --disk-size GB        Boot disk size; at least the image size (default: 200).
  --network NAME        VPC network (default: default).
  --dry-run             Run read-only checks and print the commands that
                        would create or change resources, without running them.
  -h, --help            Show this help.

Each option can also be set with an environment variable:
  UB_GCP_PROJECT, UB_GCP_INSTANCE, UB_GCP_GPU, UB_GCP_MACHINE_TYPE,
  UB_GCP_ZONES, UB_GCP_ZONE_PREFIX, UB_GCP_IMAGE_FAMILY, UB_GCP_IMAGE_PROJECT,
  UB_GCP_DISK_SIZE, UB_GCP_NETWORK.
  UB_GCP_IAP_FIREWALL_RULE (default: allow-iap-ssh),
  UB_GCP_NAT_ROUTER (default: nat-router), UB_GCP_NAT_NAME (default: nat-config).

Permissions to deploy, in the target project: Compute Instance Admin (v1),
Compute Network Admin (firewall and NAT, only when they are missing), and
Compute Image User on the image project when it is a different project.
Permissions to connect: roles/iap.tunnelResourceAccessor plus
roles/compute.osAdminLogin (server operators, who need sudo) or
roles/compute.osLogin (clients that only tunnel).

Examples:
  ./scripts/deploy_gcp_carla_server.sh
  ./scripts/deploy_gcp_carla_server.sh --gpu t4 --dry-run
  ./scripts/deploy_gcp_carla_server.sh --project my-proj --image-project lab-proj
  ./scripts/deploy_gcp_carla_server.sh --zones "us-east4-a us-east4-c"
EOF
}

PROJECT="${UB_GCP_PROJECT:-}"
NAME="${UB_GCP_INSTANCE:-carla}"
GPU="${UB_GCP_GPU:-l4}"
MACHINE_TYPE="${UB_GCP_MACHINE_TYPE:-}"
ZONES="${UB_GCP_ZONES:-}"
ZONE_PREFIX="${UB_GCP_ZONE_PREFIX-us-}"
IMAGE_FAMILY="${UB_GCP_IMAGE_FAMILY:-ub-carla-server}"
IMAGE_PROJECT="${UB_GCP_IMAGE_PROJECT:-}"
DISK_SIZE="${UB_GCP_DISK_SIZE:-200}"
NETWORK="${UB_GCP_NETWORK:-default}"
FIREWALL_RULE="${UB_GCP_IAP_FIREWALL_RULE:-allow-iap-ssh}"
NAT_ROUTER="${UB_GCP_NAT_ROUTER:-nat-router}"
NAT_NAME="${UB_GCP_NAT_NAME:-nat-config}"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --project|--name|--gpu|--machine-type|--zones|--zone-prefix|--image-family|--image-project|--disk-size|--network)
      if [[ $# -lt 2 || ( -z "$2" && "$1" != --zone-prefix ) || "$2" == --* ]]; then
        echo "Error: $1 requires a value." >&2
        exit 2
      fi
      case "$1" in
        --project) PROJECT="$2" ;;
        --name) NAME="$2" ;;
        --gpu) GPU="$2" ;;
        --machine-type) MACHINE_TYPE="$2" ;;
        --zones) ZONES="$2" ;;
        --zone-prefix) ZONE_PREFIX="$2" ;;
        --image-family) IMAGE_FAMILY="$2" ;;
        --image-project) IMAGE_PROJECT="$2" ;;
        --disk-size) DISK_SIZE="$2" ;;
        --network) NETWORK="$2" ;;
      esac
      shift 2
      ;;
    *)
      echo "Error: unknown argument: $1 (see --help)" >&2
      exit 2
      ;;
  esac
done

case "${GPU}" in
  l4) ACCELERATOR=nvidia-l4; DEFAULT_MACHINE_TYPE=g2-standard-8 ;;
  t4) ACCELERATOR=nvidia-tesla-t4; DEFAULT_MACHINE_TYPE=n1-standard-8 ;;
  *) echo "Error: --gpu must be l4 or t4, got '${GPU}'." >&2; exit 2 ;;
esac
MACHINE_TYPE="${MACHINE_TYPE:-${DEFAULT_MACHINE_TYPE}}"

if [[ ! "${DISK_SIZE}" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: --disk-size must be a whole number of GB, got '${DISK_SIZE}'." >&2
  exit 2
fi

# GCE resource names: lowercase letter first, then letters, digits, hyphens.
for pair in "--name:${NAME}" "--network:${NETWORK}" "UB_GCP_IAP_FIREWALL_RULE:${FIREWALL_RULE}" \
    "UB_GCP_NAT_ROUTER:${NAT_ROUTER}" "UB_GCP_NAT_NAME:${NAT_NAME}" "--image-family:${IMAGE_FAMILY}"; do
  if [[ ! "${pair#*:}" =~ ^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$ ]]; then
    echo "Error: ${pair%%:*} must be a valid resource name (lowercase letters, digits, hyphens), got '${pair#*:}'." >&2
    exit 2
  fi
done

if ! command -v gcloud >/dev/null 2>&1; then
  echo "Error: gcloud is not installed. See https://cloud.google.com/sdk/docs/install" >&2
  exit 1
fi

if [[ -z "${PROJECT}" ]]; then
  PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
fi
if [[ -z "${PROJECT}" ]]; then
  echo "Error: no project set. Use --project ID or 'gcloud config set project ID'." >&2
  exit 1
fi
IMAGE_PROJECT="${IMAGE_PROJECT:-${PROJECT}}"
ACCOUNT="$(gcloud config get-value account 2>/dev/null || true)"
if [[ -z "${ACCOUNT}" ]]; then
  echo "Error: gcloud is not signed in. Run 'gcloud auth login' first." >&2
  exit 1
fi

# Print a command; run it unless this is a dry run.
run() {
  if (( DRY_RUN )); then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

echo "Account:  ${ACCOUNT}"
echo "Project:  ${PROJECT}"
echo "VM:       ${NAME} (${MACHINE_TYPE} + ${ACCELERATOR})"

# Enable only the APIs that are missing; listing may be denied to non-owners.
if enabled="$(gcloud services list --enabled --project="${PROJECT}" \
    --format='value(config.name)' 2>/dev/null)"; then
  for api in compute.googleapis.com iap.googleapis.com; do
    if ! grep -qx "${api}" <<<"${enabled}"; then
      run gcloud services enable "${api}" --project="${PROJECT}"
    fi
  done
else
  echo "Note: could not list enabled APIs; assuming Compute Engine and IAP are enabled."
fi

existing_zone="$(gcloud compute instances list --project="${PROJECT}" --verbosity=error \
  --filter="name~^${NAME}\$" --format='value(zone.basename())' | head -n 1)"
if [[ -n "${existing_zone}" ]]; then
  echo "Error: VM '${NAME}' already exists in ${existing_zone}." >&2
  echo "Connect:  gcloud compute ssh ${NAME} --project=${PROJECT} --zone=${existing_zone} --tunnel-through-iap" >&2
  echo "Or delete it first, or pick another name with --name." >&2
  exit 1
fi

if ! IMAGE="$(gcloud compute images describe-from-family "${IMAGE_FAMILY}" \
    --project="${IMAGE_PROJECT}" --format='value(name)')" || [[ -z "${IMAGE}" ]]; then
  echo "Error: no image in family '${IMAGE_FAMILY}' in project '${IMAGE_PROJECT}' that ${ACCOUNT} can use." >&2
  echo "If the image belongs to someone else's project, pass --image-project and ask its owner" >&2
  echo "to grant you roles/compute.imageUser on that project." >&2
  exit 1
fi
echo "Image:    ${IMAGE_PROJECT}/${IMAGE} (family ${IMAGE_FAMILY})"

if [[ -z "$(gcloud compute firewall-rules list --project="${PROJECT}" \
    --filter="name~^${FIREWALL_RULE}\$" --format='value(name)')" ]]; then
  run gcloud compute firewall-rules create "${FIREWALL_RULE}" --project="${PROJECT}" \
    --network="${NETWORK}" --direction=INGRESS --action=allow \
    --rules=tcp:22 --source-ranges=35.235.240.0/20
fi

if [[ -z "${ZONES}" ]]; then
  ZONES="$(gcloud compute accelerator-types list --project="${PROJECT}" \
    --filter="name~^${ACCELERATOR}\$" --format='value(zone.basename())' \
    | awk -v prefix="${ZONE_PREFIX}" 'index($0, prefix) == 1' | sort -u | tr '\n' ' ')"
fi
read -r -a zone_list <<<"${ZONES}"
if (( ${#zone_list[@]} == 0 )); then
  echo "Error: no zones offer ${ACCELERATOR} with prefix '${ZONE_PREFIX}'." >&2
  exit 1
fi
echo "Zones:    ${zone_list[*]}"
echo

create_args=(
  --project="${PROJECT}"
  --machine-type="${MACHINE_TYPE}"
  --accelerator="type=${ACCELERATOR},count=1"
  --maintenance-policy=TERMINATE
  --image="${IMAGE}" --image-project="${IMAGE_PROJECT}"
  --boot-disk-size="${DISK_SIZE}GB" --boot-disk-type=pd-balanced
  --network="${NETWORK}" --no-address
  --no-service-account --no-scopes
  --metadata=enable-oslogin=TRUE
  --labels=app=ub-carla-server
)

if (( DRY_RUN )); then
  run gcloud compute instances create "${NAME}" --zone="${zone_list[0]}" "${create_args[@]}"
  echo "[dry-run] On no capacity, would try next: ${zone_list[*]:1}"
  ZONE="${zone_list[0]}"
else
  ZONE=""
  quota_zones=()
  errors="$(mktemp)"
  trap 'rm -f "${errors}"' EXIT
  for zone in "${zone_list[@]}"; do
    printf 'Trying %s... ' "${zone}"
    if gcloud compute instances create "${NAME}" --zone="${zone}" "${create_args[@]}" \
        >/dev/null 2>"${errors}"; then
      echo "created."
      ZONE="${zone}"
      break
    fi
    if grep -q 'GPUS_ALL_REGIONS' "${errors}"; then
      echo "quota."
      echo "Error: project GPU quota (GPUS_ALL_REGIONS) is exhausted or 0." >&2
      echo "Request an increase in Console > IAM & Admin > Quotas." >&2
      exit 1
    elif grep -qiE 'PERMISSION_DENIED|Required .compute\.|does not have permission' "${errors}"; then
      echo "permission denied."
      sed -n '1,20p' "${errors}" >&2
      echo "Ask a project owner for roles/compute.instanceAdmin.v1 on ${PROJECT}." >&2
      exit 1
    elif grep -qE 'ZONE_RESOURCE_POOL_EXHAUSTED|does not have enough resources' "${errors}"; then
      echo "no capacity."
    elif grep -qiE 'QUOTA_EXCEEDED|quota' "${errors}"; then
      metric="$(grep -oE "Quota '?[A-Z0-9_]+" "${errors}" | head -n 1 | sed -E "s/^Quota '?//")"
      metric="${metric:-unknown}"
      echo "quota ${metric}."
      quota_zones+=("${zone}: ${metric}")
    else
      echo "failed: $(grep -m1 -E 'message:|ERROR' "${errors}" | sed 's/^ *//')"
    fi
  done
  if [[ -z "${ZONE}" ]]; then
    echo >&2
    echo "No zone could create the VM. Try again later, or try --gpu $([[ ${GPU} == l4 ]] && echo t4 || echo l4)." >&2
    if (( ${#quota_zones[@]} )); then
      echo "Zones that hit a regional quota:" >&2
      printf '  %s\n' "${quota_zones[@]}" >&2
      echo "Request an increase for that quota in one of those regions in Console > IAM & Admin > Quotas." >&2
    fi
    exit 1
  fi
fi

# Cloud NAT lets the VM reach GitHub and package mirrors without a public IP.
REGION="${ZONE%-*}"
if ! gcloud compute routers describe "${NAT_ROUTER}" --project="${PROJECT}" \
    --region="${REGION}" >/dev/null 2>&1; then
  run gcloud compute routers create "${NAT_ROUTER}" --project="${PROJECT}" \
    --network="${NETWORK}" --region="${REGION}" \
    || echo "Warning: could not create router ${NAT_ROUTER}; the VM will have no outbound internet." >&2
fi
if ! gcloud compute routers nats describe "${NAT_NAME}" --router="${NAT_ROUTER}" \
    --project="${PROJECT}" --region="${REGION}" >/dev/null 2>&1; then
  run gcloud compute routers nats create "${NAT_NAME}" --project="${PROJECT}" \
    --router="${NAT_ROUTER}" --region="${REGION}" \
    --auto-allocate-nat-external-ips --nat-all-subnet-ip-ranges \
    || echo "Warning: could not create Cloud NAT; the VM will have no outbound internet." >&2
fi

cat <<EOF

$( (( DRY_RUN )) && echo "Dry run complete; nothing was created." || echo "VM ${NAME} is ready in ${ZONE}." )

Connect (-A forwards your GitHub SSH key for git pull):
  gcloud compute ssh ${NAME} --project=${PROJECT} --zone=${ZONE} --tunnel-through-iap -- -A

Update and start the server on the VM. Run git with sudo too, so every
operator's OS Login account can update the shared checkout; the forwarded
GitHub key is passed through with SSH_AUTH_SOCK:
  cd /opt/UB-DigitalTwin
  sudo git config --global --add safe.directory /opt/UB-DigitalTwin   # once per VM
  sudo --preserve-env=SSH_AUTH_SOCK GIT_SSH_COMMAND='ssh -o StrictHostKeyChecking=accept-new' \\
    sh -c 'git pull && git submodule update --init UB-MR'
  tmux new -s carla
  sudo UB_REDIS_PASSWORD='your-password' bash launch/launch_carla_redis_server.sh

Clients (UB-MR or manual driving) need roles/iap.tunnelResourceAccessor and
roles/compute.osLogin, export these, then use --iap:
  export UB_IAP_INSTANCE=${NAME} UB_IAP_PROJECT=${PROJECT} UB_IAP_ZONE=${ZONE}

Stop when idle (disk kept, GPU not guaranteed on restart):
  gcloud compute instances stop ${NAME} --project=${PROJECT} --zone=${ZONE}
Delete (image kept; redeploy with this script):
  gcloud compute instances delete ${NAME} --project=${PROJECT} --zone=${ZONE}
EOF
