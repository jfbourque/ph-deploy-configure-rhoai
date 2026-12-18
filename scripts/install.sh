#!/usr/bin/env bash
# =============================================================================
# RHOAI 3.5 Deploy & Configure workshop — install/configure runbook for a NEW cluster
# (with NVIDIA GPU support added).
#
# Extracted from content/modules/ROOT/pages/module-0*.adoc of ph-deploy-configure-rhoai
# (RHOAI 3.5 paths only; the Module 2 disconnected/mirror path is not included).
#
# Usage:
#   oc login ...                       # cluster-admin
#   scripts/install.sh                          # list steps
#   scripts/install.sh preflight gpu rhoai      # run selected steps in order
#   scripts/install.sh all                      # run every non-optional step in order
#   scripts/install.sh default                  # full workshop: Granite on CPU + the GPU configuration that
#                                      # matches the detected GPU, incl. MaaS, llm-d and LiteLLM
#   scripts/install.sh clean                    # DELETE everything the workshop installed (asks to confirm;
#                                      # CONFIRM=yes to skip, CLEAN_DRY_RUN=yes to preview,
#                                      # CLEAN_CRDS=yes to also delete the operators' CRDs)
#
# Env overrides:
#   REPO=/path/to/ph-deploy-configure-rhoai
#   GATEWAY_MODE=auto|loadbalancer|clusterip   (auto: cloud platform -> loadbalancer)
#   GPU_MODEL_DIR=manifests/04-vllm/<overlay>  (vllm-gpu; default: gemma-4-26b-h100 on Hopper GPUs,
#                                              gemma-4-26b-gpu otherwise)
#   GPU_MIG_CONFIG=all-3g.40gb   (gpu step, optional) enable MIG on MIG-capable GPUs (H100/H200/A100)
#   GPU_MIG_STRATEGY=single|mixed (default single)
#   GPU_MAAS_MODEL_DIR=manifests/05-maas/model-ministral   (maas-gpu: Ministral 3 14B instead of Gemma)
#                     manifests/05-maas/model-ministral-h100  (same on H100/Hopper: 64K context, nvidia-h100)
#   (vllm-gpu equivalents: GPU_MODEL_DIR=manifests/04-vllm/ministral-3-14b-gpu or ministral-3-14b-h100)
#   LITELLM_DIR=manifests/<variant>   (litellm: use this LiteLLM variant instead of the auto-selected one)
#   CPU_MODEL=granite|qwen   CPU model for Modules 4-6 (default granite = IBM Granite 3.3 2B;
#                            qwen = Qwen2.5-0.5B, smaller/faster). Both can be served side by side.
#   FORCE_DSC=1    apply the workshop DSCI/DSC even if they already exist
#
# Pre-installed operators are respected: existing OperatorGroups/Subscriptions are never
# duplicated or re-applied (see apply_olm).
#
# NOTE: PROJECT is fixed to rhoai-deploy because several manifests hardcode that namespace
# (05-maas/subscription, 06-llmd/service, 06-llmd/maas-subscription, ...).
# =============================================================================
set -euo pipefail

# Repository root: the parent of this script's directory (symlinks resolved).
REPO=${REPO:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)}
CPU_MODEL=${CPU_MODEL:-granite}
set_cpu_model() {
  case "$CPU_MODEL" in
    granite) CPU_NAME=granite-33-2b; CPU_SFX="";     CPU_ISVC_DIR=manifests/04-vllm/granite-33-2b ;;
    qwen)    CPU_NAME=qwen25-05b;    CPU_SFX="-qwen"; CPU_ISVC_DIR=manifests/04-vllm/qwen25-05b ;;
    *) echo "CPU_MODEL must be 'granite' or 'qwen' (got '$CPU_MODEL')" >&2; exit 1 ;;
  esac
}
set_cpu_model
# Resource names derived from CPU_NAME: ${CPU_NAME} (Module 4 InferenceService), ${CPU_NAME}-maas,
# ${CPU_NAME}-demo (Module 5), ${CPU_NAME}-llmd, ${CPU_NAME}-llmd-demo, ${CPU_NAME}-llmd-keda (Module 6).
# Manifest dirs: the Granite defaults, or the same dir with a -qwen suffix.
PROJECT=rhoai-deploy
GATEWAY_MODE=${GATEWAY_MODE:-auto}
cd "$REPO"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }

# Wait for an OLM subscription to install and its CSV to reach Succeeded.
wait_sub() { # <namespace> <subscription>
  local ns=$1 sub=$2 csv=""
  oc wait --for=jsonpath='{.status.state}'=AtLatestKnown subscription/"$sub" -n "$ns" --timeout=10m
  until [ -n "$csv" ]; do
    csv=$(oc get subscription "$sub" -n "$ns" -o jsonpath='{.status.currentCSV}' 2>/dev/null || true)
    [ -n "$csv" ] || sleep 5
  done
  until oc get csv "$csv" -n "$ns" >/dev/null 2>&1; do sleep 5; done
  oc wait --for=jsonpath='{.status.phase}'=Succeeded csv/"$csv" -n "$ns" --timeout=15m
}

gateway_mode() {
  if [ "$GATEWAY_MODE" = auto ]; then
    case "$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.type}')" in
      AWS|Azure|GCP|IBMCloud) echo loadbalancer ;;
      *) echo clusterip ;;
    esac
  else
    echo "$GATEWAY_MODE"
  fi
}

# Lab workaround (ClusterIP mode only): pod network can't reach the external ingress VIP, so
# resolve the gateway hostname straight to the gateway Service ClusterIP.
gateway_host_alias() { # <deployment> <namespace>
  local GW_IP GW_HOST
  GW_IP=$(oc get svc -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
    -o jsonpath='{.items[0].spec.clusterIP}')
  GW_HOST=$(oc get svc -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
    -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')
  oc patch deploy "$1" -n "$2" --type=json \
    -p "[{\"op\":\"add\",\"path\":\"/spec/template/spec/hostAliases\",\"value\":[{\"ip\":\"${GW_IP}\",\"hostnames\":[\"${GW_HOST}\"]}]}]"
  oc rollout status deploy/"$1" -n "$2" --timeout=120s
}

# Replace the ${CLUSTER_DOMAIN} placeholder in rendered manifests (MaaS gateway, LiteLLM config).
# Plain sed, so the script does not need envsubst (gettext). Only ${CLUSTER_DOMAIN} is replaced.
render_domain() {
  sed -e 's|\${CLUSTER_DOMAIN}|'"${CLUSTER_DOMAIN:?CLUSTER_DOMAIN is not set}"'|g'
}

maas_host() {
  echo "https://maas.$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"
}

# -----------------------------------------------------------------------------
step_preflight() {
  log "Preflight"
  for t in oc jq curl openssl; do command -v $t >/dev/null || { echo "missing: $t"; exit 1; }; done
  command -v python3 >/dev/null || warn "python3 not found (needed only for step llmd-load)"
  command -v helm >/dev/null || warn "helm not found (needed only for step external-models)"
  oc whoami
  oc version | grep -i server || true
  oc get nodes -o custom-columns=NAME:.metadata.name,ARCH:.status.nodeInfo.architecture,INSTANCE:.metadata.labels.node\\.kubernetes\\.io/instance-type,GPU:.status.allocatable.nvidia\\.com/gpu
  echo "Gateway mode: $(gateway_mode)"
  warn "The CPU runtime (vllm-cpu-x86) needs x86_64 workers."
}

# Apply OLM manifests safely on clusters that already have operators installed:
#   * skip an OperatorGroup if its namespace already has one (OLM: "multiple operatorgroups")
#   * skip a Subscription that already exists (re-applying resets its channel -> unwanted upgrade)
# Args: kustomize dirs and/or YAML files.
apply_olm() {
  local src json n i item kind name ns
  for src in "$@"; do
    if [ -d "$src" ]; then oc kustomize "$src"; else cat "$src"; echo "---"; fi
  done > /tmp/apply_olm.$$.yaml
  json=$(oc apply --dry-run=client -o json -f /tmp/apply_olm.$$.yaml | jq 'if .kind=="List" then .items else [.] end')
  rm -f /tmp/apply_olm.$$.yaml
  n=$(jq length <<<"$json")
  for ((i=0; i<n; i++)); do
    item=$(jq ".[$i]" <<<"$json")
    kind=$(jq -r .kind <<<"$item"); name=$(jq -r .metadata.name <<<"$item"); ns=$(jq -r '.metadata.namespace // ""' <<<"$item")
    case "$kind" in
      OperatorGroup)
        if oc get operatorgroup -n "$ns" -o name 2>/dev/null | grep -q .; then
          echo "skip OperatorGroup/$name: $ns already has $(oc get operatorgroup -n "$ns" -o name | tr '\n' ' ')"; continue
        fi ;;
      Subscription)
        if oc get subscription "$name" -n "$ns" >/dev/null 2>&1; then
          echo "skip Subscription/$name: already exists in $ns (channel $(oc get subscription "$name" -n "$ns" -o jsonpath='{.spec.channel}'))"; continue
        fi ;;
    esac
    oc apply -f - <<<"$item"
  done
}

# -----------------------------------------------------------------------------
# Module 0 (optional) — GPU prerequisites, BEFORE installing RHOAI:
# Node Feature Discovery -> NVIDIA GPU Operator -> ClusterPolicy (driver + toolkit + device plugin).
# Manifests: manifests/00-gpu/. Pre-installed operators/instances are reused, never overwritten.
gpu_total() { # schedulable nvidia.com/gpu across nodes
  oc get nodes -o json | jq '[.items[] | select(.spec.unschedulable != true) | .status.allocatable["nvidia.com/gpu"] // "0" | tonumber] | add // 0'
}
# GPU detection from GPU Feature Discovery labels (available once the gpu step has run). Uses the node
# with the largest GPU. Memory is per device (a MIG slice reports its slice memory). Sets:
#   GPU_COUNT GPU_PRODUCT GPU_MEM_MIB GPU_FAMILY GPU_TIER
#   GPU_ISVC_DIR  InferenceService overlay for the GPU model (vllm-gpu)
#   GPU_MAAS_DIR  MaaS LLMInferenceService overlay for Gemma (maas-gpu), empty if Gemma does not fit
detect_gpu() {
  GPU_COUNT=$(gpu_total 2>/dev/null || echo 0); GPU_PRODUCT=none; GPU_MEM_MIB=0; GPU_FAMILY=none
  if [ "$GPU_COUNT" -gt 0 ]; then
    read -r GPU_PRODUCT GPU_MEM_MIB GPU_FAMILY <<<"$(oc get nodes -l nvidia.com/gpu.present=true -o json | jq -r '
      [.items[] | select(.spec.unschedulable != true) | .metadata.labels
       | {p: (.["nvidia.com/gpu.product"] // "unknown"), m: ((.["nvidia.com/gpu.memory"] // "0") | tonumber),
          f: (.["nvidia.com/gpu.family"] // "unknown")}] | max_by(.m) // {p:"unknown",m:0,f:"unknown"} | "\(.p) \(.m) \(.f)"')"
  fi
  if [ "$GPU_COUNT" -eq 0 ]; then
    GPU_TIER=none;   GPU_ISVC_DIR="";                                   GPU_MAAS_DIR=""
  elif [ "$GPU_MEM_MIB" -eq 0 ]; then
    warn "GPU memory unknown (no nvidia.com/gpu.memory label) — assuming a 24 GB-class GPU"
    GPU_TIER=24gb;   GPU_ISVC_DIR=manifests/04-vllm/gemma-4-26b-gpu;    GPU_MAAS_DIR=manifests/05-maas/model-gemma
  elif [ "$GPU_MEM_MIB" -lt 20000 ]; then
    # Gemma NVFP4 needs ~16 GB of weights plus KV cache: too big. Serve the small Granite model.
    GPU_TIER=small;  GPU_ISVC_DIR=manifests/04-vllm/granite-33-2b-gpu;  GPU_MAAS_DIR=""
  elif [ "$GPU_MEM_MIB" -lt 40000 ]; then
    GPU_TIER=24gb;   GPU_ISVC_DIR=manifests/04-vllm/gemma-4-26b-gpu;    GPU_MAAS_DIR=manifests/05-maas/model-gemma
  elif [ "$GPU_FAMILY" = hopper ]; then
    GPU_TIER=hopper; GPU_ISVC_DIR=manifests/04-vllm/gemma-4-26b-h100;   GPU_MAAS_DIR=manifests/05-maas/model-gemma-h100
  else
    GPU_TIER=large;  GPU_ISVC_DIR=manifests/04-vllm/gemma-4-26b-gpu-large; GPU_MAAS_DIR=manifests/05-maas/model-gemma-large
  fi
}
describe_gpu() {
  local what
  case "$GPU_TIER" in
    none)   what="no NVIDIA GPU — CPU workshop only, GPU model steps skipped" ;;
    small)  what="< 20 GB per GPU — Gemma does not fit; small Granite 3.3 2B GPU model, no Gemma in MaaS" ;;
    24gb)   what="20-39 GB per GPU — Gemma NVFP4, 8K context, nvidia-gpu profile" ;;
    hopper) what="Hopper >= 40 GB — Gemma FP8 (native), 32K context, nvidia-h100 profile" ;;
    large)  what=">= 40 GB, non-Hopper — Gemma FP8, 32K context, nvidia-gpu profile" ;;
  esac
  echo "GPU: count=${GPU_COUNT} product=${GPU_PRODUCT} memory=${GPU_MEM_MIB}MiB family=${GPU_FAMILY} -> tier=${GPU_TIER}"
  echo "     ${what}"
  [ -n "$GPU_ISVC_DIR" ] && echo "     InferenceService overlay: ${GPU_ISVC_DIR}"
  [ -n "$GPU_MAAS_DIR" ] && echo "     MaaS overlay:             ${GPU_MAAS_DIR}"
  return 0
}
step_gpu_detect() { log "GPU detection"; detect_gpu; describe_gpu; }

gpu_nodes() { # nodes NFD labelled with an NVIDIA (vendor 10de) PCI device
  oc get nodes -o json | jq -r '.items[] | select(.metadata.labels | keys | any(test("^feature.node.kubernetes.io/pci-[0-9a-f_]*10de.present$"))) | .metadata.name'
}
driver_pod() {
  oc get pods -n nvidia-gpu-operator -o name 2>/dev/null | grep 'nvidia-driver-daemonset' | head -1
}

step_gpu() {
  log "Module 0 Ex1: Node Feature Discovery operator"
  apply_olm manifests/00-gpu/nfd
  wait_sub openshift-nfd nfd

  log "Module 0 Ex2: NodeFeatureDiscovery instance"
  until oc get crd nodefeaturediscoveries.nfd.openshift.io >/dev/null 2>&1; do sleep 5; done
  if oc get nodefeaturediscovery -n openshift-nfd -o name | grep -q .; then
    echo "Using existing $(oc get nodefeaturediscovery -n openshift-nfd -o name | head -1)"
  else
    oc apply -k manifests/00-gpu/nfd-instance
  fi
  local i nodes=""
  for i in $(seq 1 36); do   # NFD workers label nodes within ~1-2 minutes
    nodes=$(gpu_nodes); [ -n "$nodes" ] && break
    echo "waiting for NFD to label NVIDIA PCI devices..."; sleep 5
  done
  if [ -z "$nodes" ]; then
    warn "NFD found no NVIDIA PCI device on any node — skipping the NVIDIA GPU Operator (CPU-only cluster)."
    return 0
  fi
  echo "NVIDIA GPU nodes: $(echo $nodes)"

  log "Module 0 Ex3: NVIDIA GPU Operator"
  apply_olm manifests/00-gpu/gpu-operator
  wait_sub nvidia-gpu-operator gpu-operator-certified

  log "Module 0 Ex4: ClusterPolicy (driver, toolkit, device plugin, DCGM)"
  until oc get crd clusterpolicies.nvidia.com >/dev/null 2>&1; do sleep 5; done
  local CP
  CP=$(oc get clusterpolicy -o name 2>/dev/null | head -1)
  if [ -n "$CP" ]; then
    echo "Using existing ${CP} — not overwriting it"
    if [ "$(oc get "$CP" -o jsonpath='{.spec.driver.upgradePolicy.podDeletion.deleteEmptyDir}')" != true ]; then
      warn "${CP} has driver.upgradePolicy.podDeletion.deleteEmptyDir=false: a future driver upgrade can get stuck on"
      warn "KServe/vLLM pods (emptyDir) and leave the node cordoned. See Module 0 troubleshooting to set it to true."
    fi
  else
    oc apply -k manifests/00-gpu/clusterpolicy
    CP=clusterpolicy/gpu-cluster-policy
  fi
  # First driver build (Driver Toolkit) + toolkit + device plugin rollout: typically 5-15 min.
  oc wait "$CP" --for=jsonpath='{.status.state}'=ready --timeout=30m
  until oc get nodes -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' | grep -qE '^[1-9]'; do
    echo "waiting for nodes to advertise nvidia.com/gpu..."; sleep 15
  done
  if [ -n "${GPU_MIG_CONFIG:-}" ]; then
    configure_mig "$GPU_MIG_CONFIG" "${GPU_MIG_STRATEGY:-single}"
  fi
  echo "GPU stack ready — run './install gpu-validate' for the full node validation."
}

# Optional MIG (H100/H200/A100): set the ClusterPolicy strategy, label MIG-capable nodes with a
# layout from the operator's default-mig-parted-config, and wait for MIG Manager to apply it.
configure_mig() { # <mig-config> <single|mixed>
  local cfg=$1 strategy=$2 n
  log "Module 0 Ex6: MIG layout ${cfg} (strategy ${strategy})"
  local mig_nodes; mig_nodes=$(oc get nodes -l nvidia.com/mig.capable=true -o name)
  [ -n "$mig_nodes" ] || { warn "No MIG-capable GPU nodes (nvidia.com/mig.capable=true) — skipping MIG"; return 0; }
  oc get cm default-mig-parted-config -n nvidia-gpu-operator -o jsonpath='{.data.config\.yaml}' | grep -q "^  ${cfg}:$" \
    || { warn "MIG config '${cfg}' not found in default-mig-parted-config"; exit 1; }
  oc patch clusterpolicy gpu-cluster-policy --type merge --patch-file manifests/00-gpu/mig/clusterpolicy-mig-patch.yaml
  [ "$strategy" = single ] || oc patch clusterpolicy gpu-cluster-policy --type merge -p "{\"spec\":{\"mig\":{\"strategy\":\"${strategy}\"}}}"
  for n in $mig_nodes; do
    oc label "$n" nvidia.com/mig.config="$cfg" --overwrite
  done
  # MIG Manager evicts GPU pods on the node, repartitions the GPU, then reports success/failed.
  for n in $mig_nodes; do
    until st=$(oc get "$n" -o jsonpath='{.metadata.labels.nvidia\.com/mig\.config\.state}'); [ "$st" = success ] || [ "$st" = failed ]; do
      echo "waiting for MIG Manager on ${n#node/} (state=${st:-pending})..."; sleep 15
    done
    echo "${n#node/}: mig.config.state=${st}"
    [ "$st" = success ] || { warn "MIG reconfiguration failed on ${n#node/}: oc logs -n nvidia-gpu-operator -l app=nvidia-mig-manager"; exit 1; }
  done
}

# RHOAI GPU hardware profiles (nvidia-gpu, nvidia-h100). The GPU model manifests reference them, and
# the odh-model-controller webhook rejects deployments whose profile does not exist — so every GPU
# step applies them first (needs RHOAI installed for the HardwareProfile CRD).
ensure_gpu_profiles() {
  oc get crd hardwareprofiles.infrastructure.opendatahub.io >/dev/null 2>&1 || { warn "HardwareProfile CRD missing (install RHOAI first)"; return 1; }
  oc apply -k manifests/00-gpu/hardware-profiles
}

# Module 0 Ex5 — validate GPU nodes (labels, allocatable, operator validator, nvidia-smi, CUDA sample)
step_gpu_validate() {
  log "Module 0 Ex5: GPU node validation"
  local nodes; nodes=$(gpu_nodes)
  [ -n "$nodes" ] || { warn "No NVIDIA GPU nodes (NFD PCI label) — nothing to validate"; return 0; }
  echo "--- 1. NFD hardware labels"
  oc get nodes -o json | jq -r '.items[] | "\(.metadata.name): \([.metadata.labels | keys[] | select(test("pci-[0-9a-f_]*10de"))] | join(","))"'
  echo "--- 2. GPU Feature Discovery labels + allocatable"
  oc get nodes -l nvidia.com/gpu.present=true -o custom-columns='NODE:.metadata.name,PRODUCT:.metadata.labels.nvidia\.com/gpu\.product,MEMORY_MiB:.metadata.labels.nvidia\.com/gpu\.memory,COUNT:.metadata.labels.nvidia\.com/gpu\.count,DRIVER:.metadata.labels.nvidia\.com/cuda\.driver-version\.full,ALLOCATABLE:.status.allocatable.nvidia\.com/gpu,UPGRADE_STATE:.metadata.labels.nvidia\.com/gpu-driver-upgrade-state,UNSCHEDULABLE:.spec.unschedulable'
  oc get nodes -l nvidia.com/gpu.present=true -o custom-columns='NODE:.metadata.name,FAMILY:.metadata.labels.nvidia\.com/gpu\.family,COMPUTE:.metadata.labels.nvidia\.com/gpu\.compute\.major,MIG_CAPABLE:.metadata.labels.nvidia\.com/mig\.capable,MIG_STRATEGY:.metadata.labels.nvidia\.com/mig\.strategy,MIG_CONFIG:.metadata.labels.nvidia\.com/mig\.config,MIG_STATE:.metadata.labels.nvidia\.com/mig\.config\.state'
  echo "--- 3. ClusterPolicy + operator validator"
  oc get clusterpolicy -o custom-columns=NAME:.metadata.name,STATE:.status.state
  oc get pods -n nvidia-gpu-operator -l app=nvidia-operator-validator -o json | jq -r '.items[] | "\(.metadata.name) [\(.spec.nodeName)]: " + ([.status.initContainerStatuses[]? | "\(.name)=\(if .state.terminated.reason then .state.terminated.reason else (.state|keys[0]) end)"] | join(" "))'
  echo "--- 4. nvidia-smi (driver container)"
  local DRV; DRV=$(driver_pod)
  if [ -n "$DRV" ]; then oc exec -n nvidia-gpu-operator "$DRV" -c nvidia-driver-ctr -- nvidia-smi || warn "nvidia-smi failed"; else warn "driver pod not found"; fi
  # Multi-GPU nodes (e.g. 8x H100 HGX): NVLink/NVSwitch topology and Fabric Manager. On NVSwitch
  # systems the driver container runs nv-fabricmanager; CUDA fails until its state is Completed.
  local maxcount; maxcount=$(oc get nodes -l nvidia.com/gpu.present=true -o json | jq '[.items[].metadata.labels["nvidia.com/gpu.count"] // "0" | tonumber] | max // 0')
  if [ -n "$DRV" ] && [ "$maxcount" -gt 1 ]; then
    echo "--- 4b. GPU interconnect topology (NV# = NVLink, SYS/PHB = PCIe)"
    oc exec -n nvidia-gpu-operator "$DRV" -c nvidia-driver-ctr -- nvidia-smi topo -m || true
    echo "--- 4c. Fabric Manager (NVSwitch systems)"
    oc exec -n nvidia-gpu-operator "$DRV" -c nvidia-driver-ctr -- nvidia-smi -q | grep -A3 -i '^ *Fabric' | head -8 || true
  fi
  echo "--- 5. CUDA vectorAdd sample"
  local total used
  total=$(oc get nodes -o json | jq '[.items[] | select(.spec.unschedulable != true) | .status.allocatable["nvidia.com/gpu"] // "0" | tonumber] | add // 0')
  used=$(oc get pods -A -o json | jq '[.items[] | select(.status.phase=="Running" or .status.phase=="Pending") | .spec.containers[].resources.limits["nvidia.com/gpu"] // "0" | tonumber] | add // 0')
  if [ "$total" -le "$used" ]; then
    warn "All ${total} GPU(s) are allocated — skipping the vectorAdd pod (it would stay Pending)."
    warn "The operator validator above already ran the same CUDA check (cuda-validation=Completed)."
    return 0
  fi
  oc delete -f manifests/00-gpu/validation/cuda-vectoradd.yaml --ignore-not-found >/dev/null
  oc apply -f manifests/00-gpu/validation/cuda-vectoradd.yaml
  oc wait pod/cuda-vectoradd -n nvidia-gpu-operator --for=jsonpath='{.status.phase}'=Succeeded --timeout=5m \
    || { oc describe pod/cuda-vectoradd -n nvidia-gpu-operator | tail -15; }
  oc logs pod/cuda-vectoradd -n nvidia-gpu-operator
  oc delete -f manifests/00-gpu/validation/cuda-vectoradd.yaml --ignore-not-found >/dev/null
}

# -----------------------------------------------------------------------------
# Module 1 — install RHOAI operator + DSCI/DSC (3.5)
step_rhoai() {
  log "Module 1: RHOAI operator (stable-3.5)"
  apply_olm manifests/01-install/operator/namespace.yaml \
            manifests/01-install/operator/operatorgroup.yaml \
            manifests/01-install/operator/subscription-35.yaml
  oc get subscription rhods-operator -n redhat-ods-operator -o jsonpath='RHOAI channel: {.spec.channel}{"\n"}'
  oc wait csv -n redhat-ods-operator -l operators.coreos.com/rhods-operator.redhat-ods-operator \
    --for=create --timeout=5m
  oc wait csv -n redhat-ods-operator -l operators.coreos.com/rhods-operator.redhat-ods-operator \
    --for=jsonpath='{.status.phase}'=Succeeded --timeout=15m

  log "Module 1: DSCInitialization + DataScienceCluster"
  # The DSCI/DSC CRDs are registered by the operator; wait for them before applying.
  until oc get crd datascienceclusters.datasciencecluster.opendatahub.io >/dev/null 2>&1; do sleep 5; done
  # Don't overwrite a DSCI/DSC that already exists (e.g. pre-provisioned clusters).
  # FORCE_DSC=1 applies the workshop versions anyway; review `oc diff -k manifests/01-install/dsc` first.
  if oc get dscinitialization default-dsci >/dev/null 2>&1 || oc get datasciencecluster default-dsc >/dev/null 2>&1; then
    local later
    later=$(oc get datasciencecluster default-dsc -o json 2>/dev/null | jq -r '[
        (if .spec.components.aigateway.modelsAsAService.managementState == "Managed" then "aigateway.modelsAsAService" else empty end),
        (if .spec.components.ogx.managementState == "Managed" then "ogx" else empty end)] | join(", ")')
    if [ -n "$later" ]; then
      # The Module 1 DSC sets these back to Removed (and is a v1 manifest, which the webhook
      # rejects once v2-only components are Managed). Never roll back what later steps enabled.
      warn "DSC already has components enabled by later steps (${later}) — not re-applying the Module 1 DSC (FORCE_DSC ignored)"
    elif [ "${FORCE_DSC:-0}" = 1 ]; then
      oc apply -k manifests/01-install/dsc
    else
      warn "DSCInitialization/DataScienceCluster already exist — leaving them unchanged (FORCE_DSC=1 to apply the workshop versions)"
    fi
  else
    oc apply -k manifests/01-install/dsc
  fi
  # Pre-provisioned DSCIs may have monitoring Managed but `metrics: {}` — then RHOAI builds no
  # MonitoringStack and Module 5's observability step waits forever. Add the workshop's metrics
  # config (from manifests/01-install/dsc/dscinitialization.yaml) if it's missing.
  if [ "$(oc get dscinitialization default-dsci -o json | jq -r '.spec.monitoring.metrics // {} | length')" = 0 ]; then
    warn "DSCI has no metrics configuration — adding the workshop's monitoring.metrics (replicas 1, 90d, 5Gi)"
    oc patch dscinitialization default-dsci --type merge \
      -p '{"spec":{"monitoring":{"alerting":{},"metrics":{"replicas":1,"storage":{"retention":"90d","size":"5Gi"}}}}}'
  fi
  oc wait datasciencecluster/default-dsc --for=condition=Ready --timeout=15m
  oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}{"\n"}'
  oc get route rhods-dashboard -n redhat-ods-applications -o jsonpath='Dashboard: https://{.spec.host}{"\n"}'
  oc get ns redhat-ods-operator redhat-ods-applications rhods-notebooks
}

# -----------------------------------------------------------------------------
# Module 3 — project + serving runtimes (CPU from the workshop, CUDA added for GPU)
instantiate_runtime() { # <template>
  local tmpl=$1 name display
  oc get template "$tmpl" -n redhat-ods-applications >/dev/null
  name=$(oc process -n redhat-ods-applications "$tmpl" -o json | jq -r '.items[0].metadata.name')
  display=$(oc get template "$tmpl" -n redhat-ods-applications -o jsonpath='{.metadata.annotations.openshift\.io/display-name}')
  oc process -n redhat-ods-applications "$tmpl" | oc apply -n "$PROJECT" -f -
  oc annotate servingruntime "$name" -n "$PROJECT" \
    opendatahub.io/template-name="$tmpl" "opendatahub.io/template-display-name=${display}" --overwrite
  oc get servingruntime "$name" -n "$PROJECT"
  echo "$name"
}

step_serving() {
  log "Module 3: project ${PROJECT}"
  oc new-project "$PROJECT" 2>/dev/null || oc project "$PROJECT"
  oc label namespace "$PROJECT" opendatahub.io/dashboard=true --overwrite
  oc get datasciencecluster default-dsc -o jsonpath='KServe: {.spec.components.kserve.managementState}{"\n"}'
  oc get template -n redhat-ods-applications | grep -i vllm || true

  log "Module 3: vLLM CPU runtime"
  instantiate_runtime vllm-cpu-x86-runtime-template

  if [ -n "$(gpu_nodes 2>/dev/null)" ]; then
    log "Module 3: GPU hardware profiles"
    ensure_gpu_profiles
  fi
  log "GPU: vLLM CUDA runtime"
  local rt; rt=$(instantiate_runtime vllm-cuda-runtime-template | tail -1)
  [ "$rt" = vllm-cuda-runtime ] || warn "CUDA runtime is named '$rt' — update spec.predictor.model.runtime in manifests/04-vllm/*-gpu/inferenceservice.yaml"
  # Optional (skipped in the workshop): S3 connection — edit CHANGE_ME values first:
  #   oc apply -f manifests/03-serving-platform/connection-s3.yaml -n "$PROJECT"
}

# -----------------------------------------------------------------------------
# Module 4 — vLLM InferenceService (CPU) + query
test_isvc() { # <isvc-name>
  local isvc=$1 URL TOKEN
  URL=$(oc get inferenceservice "$isvc" -n "$PROJECT" -o jsonpath='{.status.url}')
  TOKEN=$(oc create token "${isvc}-caller" -n "$PROJECT" --duration=1h)
  echo "Endpoint: $URL"
  # First request warms vLLM up; retry a few times.
  for i in 1 2 3; do
    curl -sk --max-time 60 "$URL/v1/completions" -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" \
      -d "{\"model\":\"${isvc}\",\"prompt\":\"Red Hat OpenShift AI is\",\"max_tokens\":32}" | jq . && break
    sleep 10
  done
  curl -sk "$URL/v1/chat/completions" -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" \
    -w '\nHTTP %{http_code}  total %{time_total}s\n' \
    -d "{\"model\":\"${isvc}\",\"messages\":[{\"role\":\"user\",\"content\":\"Why is the sky blue?\"}],\"max_tokens\":200}"
  echo -n "Unauthenticated (expect 401): "; curl -sk -o /dev/null -w "%{http_code}\n" "$URL/v1/models"
}

step_vllm_cpu() {
  log "Module 4: ${CPU_NAME} on vLLM CPU (CPU_MODEL=${CPU_MODEL})"
  oc apply -k "$CPU_ISVC_DIR" -n "$PROJECT"
  oc wait inferenceservice/"$CPU_NAME" -n "$PROJECT" --for=condition=Ready --timeout=15m
  oc get inferenceservice "$CPU_NAME" -n "$PROJECT"
  test_isvc "$CPU_NAME"
}

# GPUs requested by running/pending pods other than InferenceService <isvc>'s.
gpu_used_except() { # <isvc>
  oc get pods -A -o json | jq --arg i "$1" '[.items[] | select(.status.phase=="Running" or .status.phase=="Pending") | select(.metadata.labels["serving.kserve.io/inferenceservice"] != $i) | .spec.containers[].resources.limits["nvidia.com/gpu"] // "0" | tonumber] | add // 0'
}

# GPU — model on the vLLM CUDA runtime. Default: Gemma 4 26B-A4B (NVFP4).
#   GPU_MODEL_DIR=manifests/04-vllm/granite-33-2b-gpu ./install vllm-gpu   # small Granite 3.3 2B instead
step_vllm_gpu() {
  local dir=${GPU_MODEL_DIR:-} isvc
  if [ "$(gpu_total)" -eq 0 ]; then
    warn "No schedulable NVIDIA GPU — skipping the GPU model (vllm-gpu)"; return 0
  fi
  if [ -z "$dir" ]; then
    detect_gpu; describe_gpu
    dir=$GPU_ISVC_DIR
  fi
  isvc=$(oc kustomize "$dir" | oc apply --dry-run=client -o json -f - | jq -r '[(if .kind=="List" then .items[] else . end) | select(.kind=="InferenceService")][0].metadata.name')
  log "GPU: ${isvc} on vLLM CUDA (${dir})"
  # Remove the other GPU InferenceServices from this repo so they don't hold the GPU.
  local other
  for other in $GPU_ISVCS; do
    [ "$other" = "$isvc" ] && continue
    oc delete inferenceservice "$other" -n "$PROJECT" --ignore-not-found --wait=true
    # The predictor pod keeps the GPU until it has fully terminated.
    oc wait --for=delete pod -l serving.kserve.io/inferenceservice="$other" -n "$PROJECT" --timeout=5m 2>/dev/null || true
  done
  local total used
  total=$(oc get nodes -o json | jq '[.items[] | select(.spec.unschedulable != true) | .status.allocatable["nvidia.com/gpu"] // "0" | tonumber] | add // 0')
  used=$(gpu_used_except "$isvc")
  echo "Schedulable GPUs: ${total}, already requested by other pods: ${used}"
  if [ "$total" -le "$used" ]; then
    # Free the GPU from the workshop's MaaS GPU models (maas-gpu does the reverse).
    local o
    for o in $GPU_LLMISVCS; do
      if oc get llminferenceservice "$o" -n "$PROJECT" >/dev/null 2>&1; then
        warn "No free GPU — deleting the MaaS GPU model ${o}"
        oc delete llminferenceservice "$o" -n "$PROJECT" --wait=true
        # The model pod keeps the GPU until it has fully terminated.
        oc wait --for=delete pod -l app.kubernetes.io/name="$o" -n "$PROJECT" --timeout=5m 2>/dev/null || true
      fi
    done
    used=$(gpu_used_except "$isvc")
  fi
  if [ "$total" -le "$used" ]; then
    warn "No free GPU — ${isvc} will stay Pending. GPU pods currently holding them:"
    oc get pods -A -o json | jq -r '.items[] | select([.spec.containers[].resources.limits["nvidia.com/gpu"] // empty] | length > 0) | "  \(.metadata.namespace)/\(.metadata.name)"'
    warn "Free one (e.g. oc annotate inferenceservice <name> serving.kserve.io/stop=true) or add GPU capacity, then re-run."
    warn "Skipping vllm-gpu."
    return 0
  fi
  ensure_gpu_profiles
  oc apply -k "$dir" -n "$PROJECT"
  # maas-gpu may have stopped this InferenceService to free the GPU: start it again.
  oc annotate inferenceservice "$isvc" -n "$PROJECT" serving.kserve.io/stop- >/dev/null 2>&1 || true
  # Large models: first pull of a ~16 GB modelcar (Gemma NVFP4) plus model load takes several minutes.
  oc wait inferenceservice/"$isvc" -n "$PROJECT" --for=condition=Ready --timeout=40m
  oc get inferenceservice "$isvc" -n "$PROJECT"
  local POD; POD=$(oc get pod -n "$PROJECT" -l serving.kserve.io/inferenceservice="$isvc" -o name | head -1)
  oc get "$POD" -n "$PROJECT" -o jsonpath='Node: {.spec.nodeName}  GPU limit: {.spec.containers[?(@.name=="kserve-container")].resources.limits.nvidia\.com/gpu}{"\n"}'
  oc exec -n "$PROJECT" "$POD" -c kserve-container -- nvidia-smi || warn "nvidia-smi not available in the container"
  oc logs -n "$PROJECT" "$POD" -c kserve-container | grep -iE 'quantiz|marlin|fp4|KV cache|Maximum concurrency' | head -20 || true
  test_isvc "$isvc"
}

# -----------------------------------------------------------------------------
# Module 5 — MaaS (Tech Preview)
step_maas() {
  local MODE; MODE=$(gateway_mode)

  log "Module 5 Ex1: PostgreSQL"
  if ! oc get secret postgres-creds -n redhat-ods-applications >/dev/null 2>&1; then
    local POSTGRES_PASSWORD; POSTGRES_PASSWORD=$(openssl rand -base64 16 | tr -d '=+/')
    oc create secret generic postgres-creds -n redhat-ods-applications \
      --from-literal=POSTGRESQL_USER=maas \
      --from-literal=POSTGRESQL_PASSWORD="${POSTGRES_PASSWORD}" \
      --from-literal=POSTGRESQL_DATABASE=maas
    oc create secret generic maas-db-config -n redhat-ods-applications \
      --from-literal=DB_CONNECTION_URL="postgresql://maas:${POSTGRES_PASSWORD}@postgres:5432/maas?sslmode=disable"
  fi
  oc apply -k manifests/05-maas/postgres -n redhat-ods-applications
  oc rollout status deploy/postgres -n redhat-ods-applications

  log "Module 5 Ex2: Connectivity Link + cert-manager"
  apply_olm manifests/05-maas/connectivity-link
  wait_sub openshift-operators rhcl-operator
  wait_sub cert-manager-operator openshift-cert-manager-operator
  oc apply -f manifests/05-maas/connectivity-link/kuadrant.yaml
  oc wait --for=condition=Ready kuadrant/kuadrant -n kuadrant-system --timeout=5m
  # Authorino service-CA trust workaround
  oc apply -f manifests/05-maas/connectivity-link/authorino-service-ca-trust.yaml
  oc wait --for=jsonpath='{.data.service-ca\.crt}' configmap/authorino-service-ca -n kuadrant-system --timeout=2m
  oc patch authorino authorino -n kuadrant-system --type=merge \
    -p '{"spec":{"volumes":{"items":[{"name":"ca-trust","mountPath":"/etc/pki/tls/certs","configMaps":["authorino-trusted-ca-bundle","authorino-service-ca"]}]}}}'
  oc rollout status deploy/authorino -n kuadrant-system --timeout=5m
  # Not in the workshop: if another gateway in openshift-ingress (e.g. a provisioned
  # openshift-ai-inference llm-d gateway) has an odh-model-controller EnvoyFilter that makes
  # Envoy call Authorino over TLS, that TLS cluster also overrides the MaaS gateway's plaintext
  # one -> every MaaS request fails with HTTP 500 ("gRPC status code is not OK"). In that case
  # give Authorino a service-CA cert and enable listener TLS (RHOAI's llm-d auth configuration).
  if oc get envoyfilter -n openshift-ingress -o json | jq -e '[.items[].spec.configPatches[]? | select(.applyTo=="CLUSTER") | .patch.value | select(.name=="kuadrant-auth-service" and .transport_socket.name=="envoy.transport_sockets.tls")] | length > 0' >/dev/null; then
    warn "TLS EnvoyFilter for kuadrant-auth-service found — enabling Authorino listener TLS"
    oc annotate svc authorino-authorino-authorization -n kuadrant-system \
      service.beta.openshift.io/serving-cert-secret-name=authorino-server-cert --overwrite
    until oc get secret authorino-server-cert -n kuadrant-system >/dev/null 2>&1; do sleep 2; done
    oc patch authorino authorino -n kuadrant-system --type merge \
      -p '{"spec":{"listener":{"tls":{"enabled":true,"certSecretRef":{"name":"authorino-server-cert"}}}}}'
    sleep 5; oc rollout status deploy/authorino -n kuadrant-system --timeout=5m
  fi

  log "Module 5 Ex2: MaaS gateway (${MODE})"
  export CLUSTER_DOMAIN; CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')
  oc kustomize manifests/05-maas/gateway/"$MODE" | render_domain | oc apply -f -
  if [ "$MODE" = clusterip ]; then
    local SVC
    SVC=$(oc get svc -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
      -o jsonpath='{.items[0].metadata.name}')
    oc patch svc "${SVC}" -n openshift-ingress --subresource=status --type=merge \
      -p "{\"status\":{\"loadBalancer\":{\"ingress\":[{\"hostname\":\"maas.${CLUSTER_DOMAIN}\"}]}}}"
  fi
  oc wait --for=condition=Programmed gateway/maas-default-gateway -n openshift-ingress --timeout=5m
  if oc get deploy maas-ui -n redhat-ods-applications >/dev/null 2>&1; then
    oc rollout restart deploy/maas-ui -n redhat-ods-applications
    oc rollout status deploy/maas-ui -n redhat-ods-applications --timeout=120s
    if [ "$MODE" = clusterip ]; then gateway_host_alias maas-ui redhat-ods-applications; fi
  fi
  # Enable the Kuadrant console plugin (optional, idempotent)
  local PLUGINS; PLUGINS=$(oc get console.operator.openshift.io cluster -o jsonpath='{.spec.plugins}')
  if ! grep -q kuadrant-console-plugin <<<"$PLUGINS"; then
    if [ -z "$PLUGINS" ]; then
      oc patch console.operator.openshift.io cluster --type=json -p '[{"op":"add","path":"/spec/plugins","value":["kuadrant-console-plugin"]}]'
    else
      oc patch console.operator.openshift.io cluster --type=json -p '[{"op":"add","path":"/spec/plugins/-","value":"kuadrant-console-plugin"}]'
    fi
  fi

  log "Module 5 Ex3a: User Workload Monitoring"
  if oc get cm cluster-monitoring-config -n openshift-monitoring >/dev/null 2>&1; then
    if ! oc get cm cluster-monitoring-config -n openshift-monitoring -o jsonpath='{.data.config\.yaml}' | grep -q 'enableUserWorkload: true'; then
      warn "cluster-monitoring-config already exists and would be OVERWRITTEN by manifests/05-maas/uwm."
      warn "Add 'enableUserWorkload: true' to its config.yaml manually, then re-run this step."
      exit 1
    fi
  else
    oc apply -k manifests/05-maas/uwm
  fi
  until oc get statefulset prometheus-user-workload -n openshift-user-workload-monitoring >/dev/null 2>&1; do
    echo "waiting for the user-workload monitoring stack..."; sleep 5
  done
  oc rollout status statefulset/prometheus-user-workload -n openshift-user-workload-monitoring --timeout=5m

  log "Module 5 Ex3b: LWS + JobSet + COO + OpenTelemetry operators"
  apply_olm manifests/05-maas/serving-operators
  wait_sub openshift-lws-operator leader-worker-set
  wait_sub openshift-jobset-operator job-set
  oc apply -f manifests/05-maas/serving-operators/operator-config.yaml
  apply_olm manifests/05-maas/observability-operators
  wait_sub openshift-cluster-observability-operator cluster-observability-operator
  wait_sub openshift-opentelemetry-operator opentelemetry-product
  until oc get configmap prometheus-web-tls-ca -n redhat-ods-monitoring >/dev/null 2>&1; do
    echo "waiting for the RHOAI operator to build the MonitoringStack..."; sleep 10
  done
  # (The 3.4-only COO workaround — 05-maas/observability-datasource — is not needed on 3.5.)

  log "Module 5 Ex3c: enable MaaS + Gen AI studio in DSC and dashboard"
  oc patch datasciencecluster default-dsc --type merge --patch-file manifests/05-maas/enable/dsc-maas-patch-35.yaml
  # NOTE: the 3.5 doc applies dsc-genai-patch.yaml (3.4 llamastackoperator) here; the 3.5
  # Gen AI backend is OGX, enabled by dsc-genai-patch-35.yaml — used here instead.
  oc patch datasciencecluster default-dsc --type merge --patch-file manifests/05-maas/enable/dsc-genai-patch-35.yaml
  oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type merge \
    --patch-file manifests/05-maas/enable/dashboard-maas-patch.yaml
  oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type merge \
    --patch-file manifests/05-maas/enable/dashboard-genai-patch.yaml
  oc rollout restart deploy/rhods-dashboard -n redhat-ods-applications
  oc rollout status deploy/rhods-dashboard -n redhat-ods-applications --timeout=3m
  until oc get deploy maas-ui -n redhat-ods-applications >/dev/null 2>&1; do echo "waiting for maas-ui..."; sleep 10; done
  oc rollout restart deploy/maas-ui -n redhat-ods-applications
  oc rollout status deploy/maas-ui -n redhat-ods-applications --timeout=2m
  if [ "$MODE" = clusterip ]; then gateway_host_alias maas-ui redhat-ods-applications; fi
  oc wait --for=condition=OGXReady datasciencecluster/default-dsc --timeout=10m || \
    warn "OGXReady=False — if the message mentions an immutable spec.selector: oc delete deployment ogx-k8s-operator-controller-manager -n redhat-ods-applications"
  oc get monitoring default-monitoring -o jsonpath='Monitoring Ready: {.status.conditions[?(@.type=="Ready")].status}{"\n"}'

  # Default MaaS tenant: RHOAI 3.5 does not create it; without it there is no models-as-a-service
  # namespace and the subscriptions below fail. Pre-provisioned clusters may already have one.
  until oc get crd aitenants.maas.opendatahub.io >/dev/null 2>&1; do sleep 5; done
  if [ -z "$(oc get aitenants.maas.opendatahub.io -A -o name 2>/dev/null)" ]; then
    log "Module 5 Ex3c: default MaaS tenant"
    oc apply -k manifests/05-maas/tenant
  fi
  until oc get ns models-as-a-service >/dev/null 2>&1; do echo "waiting for the models-as-a-service tenant namespace..."; sleep 10; done
  oc wait --for=condition=ModelsAsAServiceReady datasciencecluster/default-dsc --timeout=10m

  log "Module 5 Ex4: LLMInferenceService ${CPU_NAME}-maas (CPU image)"
  oc apply -k manifests/05-maas/model${CPU_SFX} -n "$PROJECT"
  oc wait --for=condition=Ready llminferenceservice/"${CPU_NAME}-maas" -n "$PROJECT" --timeout=15m
  # If the DSC reports AdminAckRequired after a z-stream update:
  #   oc patch configmap odh-upgrade-acks -n redhat-ods-operator --type=merge -p '{"data":{"ack-3.5-kserve":"true"}}'

  log "Module 5 Ex5: subscription + telemetry"
  oc apply -k manifests/05-maas/subscription${CPU_SFX}
  oc apply -k manifests/05-maas/telemetry
  oc get maasmodelref -n "$PROJECT"
  oc get maassubscription,maasauthpolicy -n models-as-a-service
  oc get aitenant -A || true
  oc get telemetry,telemetrypolicy -n openshift-ingress
}

# Module 5 Ex6/7 — API key, call model, rate limiting
step_maas_test() {
  local HOST API_KEY MODEL_JSON MODEL_ID MODEL_NAME MODEL_PATH
  HOST=$(maas_host)
  log "Module 5 Ex6: API key + inference via ${HOST}"
  API_KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
    -H "Authorization: Bearer $(oc whoami -t)" -H "Content-Type: application/json" \
    -d "{\"name\":\"workshop-key\",\"expiresIn\":\"1h\",\"subscription\":\"${CPU_NAME}-demo\"}" | jq -r .key)
  echo "API key: ${API_KEY:0:12}..."
  for attempt in $(seq 1 20); do
    MODEL_JSON=$(curl -sSk "${HOST}/maas-api/v1/models" -H "Authorization: Bearer ${API_KEY}")
    echo "$MODEL_JSON" | jq -e --arg o "${PROJECT}/${CPU_NAME}-maas" '[.data[]? | select(.ready==true and .owned_by==$o)][0]' >/dev/null 2>&1 && break
    echo "models catalog not ready yet (attempt ${attempt}/20)"; sleep 5
  done
  # Select this CPU model's entry (the catalog may also list the other model / the llm-d model).
  MODEL_ID=$(echo "$MODEL_JSON" | jq -re --arg o "${PROJECT}/${CPU_NAME}-maas" '[.data[] | select(.ready==true and .owned_by==$o)][0].id')
  MODEL_NAME=$(echo "$MODEL_ID" | sed 's|.*/||')
  MODEL_PATH=$(echo "$MODEL_JSON" | jq -re --arg o "${PROJECT}/${CPU_NAME}-maas" '[.data[] | select(.ready==true and .owned_by==$o)][0] | ((.url | gsub("^https?://[^/]+"; "")) | if length > 1 then . else null end) // ("/"+.owned_by)')
  echo "Model ID: $MODEL_ID  name: $MODEL_NAME  path: ${HOST}${MODEL_PATH}"
  curl -sSk "${HOST}/v1/chat/completions" -H "Authorization: Bearer ${API_KEY}" -H "Content-Type: application/json" \
    -d "{\"model\":\"${MODEL_ID}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}],\"max_tokens\":50}" | jq .
  curl -sSk "${HOST}${MODEL_PATH}/v1/chat/completions" -H "Authorization: Bearer ${API_KEY}" -H "Content-Type: application/json" \
    -d "{\"model\":\"${MODEL_NAME}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}],\"max_tokens\":50}" | jq .

  log "Module 5 Ex7: rate limiting (expect some 429)"
  for i in $(seq 1 16); do
    curl -sSk -o /dev/null -w "%{http_code}\n" "${HOST}/v1/chat/completions" \
      -H "Authorization: Bearer ${API_KEY}" -H "Content-Type: application/json" \
      -d "{\"model\":\"${MODEL_ID}\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":32}"
  done | sort | uniq -c
}

# Module 5 Ex9 — run AFTER creating the playground in the dashboard (Gen AI studio -> Playground).
step_playground_fix() {
  [ "$(gateway_mode)" = clusterip ] || { echo "LoadBalancer mode: no hostAliases patch needed"; return; }
  gateway_host_alias lsd-genai-playground "$PROJECT"
}

# -----------------------------------------------------------------------------
# Module 5a — external models via llm-katan simulator (3.5 path, needs helm)
step_external_models() {
  log "Module 5a: llm-katan simulator"
  helm template sim manifests/05-maas/llm-katan-simulator --skip-crds \
    | oc apply --server-side --force-conflicts -f -
  for model in openai anthropic azure-openai bedrock; do
    oc patch externalproviders.inference.opendatahub.io sim-${model} -n llm-katan \
      --type=merge -p '{"spec":{"endpoint":"sim.simulator"}}'
  done
  oc rollout status deployment/sim -n llm-katan --timeout=180s
  oc get pod,externalmodel,maasmodelref -n llm-katan
  oc apply -f manifests/05-maas/perses-dashboard-external-models.yaml

  local HOST SIM_KEY; HOST=$(maas_host)
  SIM_KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
    -H "Authorization: Bearer $(oc whoami -t)" -H "Content-Type: application/json" \
    -d '{"name":"sim-key","expiresIn":"1h","subscription":"sim-models-subscription"}' | jq -r .key)
  for model in sim-openai sim-anthropic sim-azure-openai sim-bedrock sim-vertex-openai; do
    echo "--- ${model} ---"
    curl -sSk "${HOST}/v1/chat/completions" -H "Authorization: Bearer ${SIM_KEY}" -H "Content-Type: application/json" \
      -d "{\"model\":\"${model}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}]}" \
      | jq -Rr '(fromjson? | .choices[0].message.content // .content[0].text) // .'
  done
}

# -----------------------------------------------------------------------------
# Module 6 — llm-d + KEDA (CPU image; WVA/GPU autoscaling is reference-only in the workshop)
step_llmd() {
  log "Module 6 Ex1: Custom Metrics Autoscaler (KEDA)"
  apply_olm manifests/06-llmd/operators
  oc wait csv -n openshift-keda -l operators.coreos.com/openshift-custom-metrics-autoscaler-operator.openshift-keda= \
    --for=create --timeout=5m
  oc wait csv -n openshift-keda -l operators.coreos.com/openshift-custom-metrics-autoscaler-operator.openshift-keda= \
    --for=jsonpath='{.status.phase}'=Succeeded --timeout=5m
  oc apply -f manifests/06-llmd/operators/kedacontroller.yaml
  until oc get deploy keda-operator -n openshift-keda >/dev/null 2>&1; do sleep 5; done
  oc rollout status deploy/keda-operator -n openshift-keda --timeout=5m

  log "Module 6 Ex2: llm-d LLMInferenceService"
  oc apply -k manifests/06-llmd/service${CPU_SFX} -n "$PROJECT"
  oc wait --for=condition=Ready llminferenceservice/"${CPU_NAME}-llmd" -n "$PROJECT" --timeout=15m

  log "Module 6 Ex3/4: MaaS subscription + KEDA ScaledObject"
  oc apply -k manifests/06-llmd/maas-subscription${CPU_SFX}
  oc apply -k manifests/06-llmd/autoscaling-keda${CPU_SFX}
  oc get scaledobject,hpa -n "$PROJECT"
}

# Module 6 Ex5 — sustained load; watch: oc get hpa keda-hpa-${CPU_NAME}-llmd-keda -n rhoai-deploy -w
step_llmd_load() {
  export HOST API_KEY MODEL_JSON MODEL_OWNED MODEL_NAME MODEL_PATH
  HOST=$(maas_host)
  API_KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
    -H "Authorization: Bearer $(oc whoami -t)" -H "Content-Type: application/json" \
    -d "{\"name\":\"llmd-scale-key\",\"expiresIn\":\"1h\",\"subscription\":\"${CPU_NAME}-llmd-demo\"}" | jq -r .key)
  for attempt in $(seq 1 10); do
    MODEL_JSON=$(curl -sSk "${HOST}/maas-api/v1/models" -H "Authorization: Bearer ${API_KEY}")
    echo "$MODEL_JSON" | jq -e --arg m "${CPU_NAME}-llmd" '[.data[]? | select(.owned_by | test($m))][0]' >/dev/null 2>&1 && break
    sleep 3
  done
  MODEL_OWNED=$(echo "$MODEL_JSON" | jq -re --arg m "${CPU_NAME}-llmd" '[.data[] | select(.owned_by | test($m))][0].owned_by')
  MODEL_NAME=$(echo "$MODEL_JSON" | jq -re --arg m "${CPU_NAME}-llmd" '[.data[] | select(.owned_by | test($m))][0].id' | sed 's|.*/||')
  MODEL_PATH="/${MODEL_OWNED}"
  log "Load test against ${HOST}${MODEL_PATH} (log: /tmp/llmd-load.log)"
  command -v python3 >/dev/null || { warn "python3 is required for the llm-d load generator (manifests/06-llmd/load/load-test.py)"; return 1; }
  python3 manifests/06-llmd/load/load-test.py -c 32 -d 300 > /tmp/llmd-load.log 2>&1 &
  echo "Load test PID $! — watch: oc get hpa keda-hpa-${CPU_NAME}-llmd-keda -n ${PROJECT} -w"
}

# -----------------------------------------------------------------------------
# Module 5 (optional, GPU) — publish Gemma 4 26B-A4B through MaaS as a GPU LLMInferenceService.
# On a single-GPU cluster this stops the Gemma InferenceService (vllm-gpu step) to free the GPU.
# GPU models the workshop can put on the GPU (InferenceServices and MaaS LLMInferenceServices).
GPU_ISVCS="granite-33-2b-gpu gemma-4-26b-a4b ministral-3-14b"
GPU_LLMISVCS="gemma-4-26b-a4b-maas ministral-3-14b-maas"

# Mint a MaaS API key for subscription <sub>, wait for <llmis> in the catalog, and ask model <served>
# one question through the gateway (retries 401/403 while a new subscription's policies are applied).
# Returns non-zero if the call does not succeed.
maas_try_model() { # <llmis> <served> <sub>
  local llmis=$1 served=$2 sub=$3
  local HOST KEY
  HOST=$(maas_host)
  KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" -H "Authorization: Bearer $(oc whoami -t)" \
    -H "Content-Type: application/json" -d "{\"name\":\"${served}-key\",\"expiresIn\":\"1h\",\"subscription\":\"${sub}\"}" | jq -r .key)
  for i in $(seq 1 20); do
    curl -sSk "${HOST}/maas-api/v1/models" -H "Authorization: Bearer ${KEY}" \
      | jq -e --arg o "${PROJECT}/${llmis}" '[.data[]? | select(.ready==true and .owned_by==$o)][0]' >/dev/null 2>&1 && break
    echo "waiting for ${served} in the MaaS catalog (${i}/20)..."; sleep 5
  done
  # A new subscription's auth and rate-limit policies can take a minute or two to apply: retry 401/403.
  local out code start=$SECONDS
  for i in $(seq 1 60); do
    out=$(curl -sSk "${HOST}/${PROJECT}/${llmis}/v1/chat/completions" -H "Authorization: Bearer ${KEY}" \
      -H "Content-Type: application/json" -w '\nHTTP %{http_code} %{time_total}s' \
      -d "{\"model\":\"${served}\",\"messages\":[{\"role\":\"user\",\"content\":\"Why is the sky blue? One sentence.\"}],\"max_tokens\":60}")
    code=$(echo "$out" | tail -1 | awk '{print $2}')
    case "$code" in
      401|403) [ $((i % 6)) -eq 1 ] && echo "gateway returned ${code}: subscription policies not applied yet ($((SECONDS - start))s)..."; sleep 5 ;;
      *) break ;;
    esac
  done
  [ "$code" = 200 ] || { echo "$out"; return 1; }
  echo "$out" | sed -E 's/.*"content":"([^"]*)".*/answer: \1/'
  echo "(policies ready after $((SECONDS - start))s)"
}

step_maas_gpu() {
  local total used
  total=$(gpu_total)
  [ "$total" -gt 0 ] || { warn "No schedulable NVIDIA GPU — skipping maas-gpu (run the gpu step first)"; return 0; }
  # Pick the model: GPU_MAAS_MODEL_DIR (e.g. manifests/05-maas/model-ministral), else the Gemma
  # build for the detected GPU; skip if Gemma does not fit.
  local mdir=${GPU_MAAS_MODEL_DIR:-}
  if [ -z "$mdir" ]; then
    detect_gpu; describe_gpu
    mdir=$GPU_MAAS_DIR
    [ -n "$mdir" ] || { warn "GPU too small for Gemma (tier ${GPU_TIER}) — skipping maas-gpu"; return 0; }
  fi
  # Names come from the overlay: LLMInferenceService, served model id, and its subscription directory.
  local llmis served subdir sub
  read -r llmis served <<<"$(oc kustomize "$mdir" | oc apply --dry-run=client -o json -f - \
    | jq -r '[(if .kind=="List" then .items[] else . end) | select(.kind=="LLMInferenceService")][0] | "\(.metadata.name) \(.spec.model.name)"')"
  case "$mdir" in
    *ministral*) subdir=manifests/05-maas/subscription-ministral ;;
    *)         subdir=manifests/05-maas/subscription-gemma ;;
  esac
  sub=$(oc kustomize "$subdir" | oc apply --dry-run=client -o json -f - | jq -r '[(if .kind=="List" then .items[] else . end) | select(.kind=="MaaSSubscription")][0].metadata.name')
  log "Module 5 Ex10: GPU LLMInferenceService ${llmis} (${mdir})"

  # Free the GPU if every GPU is taken: delete the other workshop MaaS GPU models, stop the workshop
  # GPU InferenceServices (restore with: oc annotate inferenceservice <name> serving.kserve.io/stop-).
  used=$(oc get pods -A -o json | jq --arg l "$llmis" '[.items[] | select(.status.phase=="Running" or .status.phase=="Pending") | select((.metadata.name | startswith($l)) | not) | .spec.containers[].resources.limits["nvidia.com/gpu"] // "0" | tonumber] | add // 0')
  if [ "$total" -le "$used" ]; then
    local o
    for o in $GPU_LLMISVCS; do
      [ "$o" = "$llmis" ] && continue
      if oc get llminferenceservice "$o" -n "$PROJECT" >/dev/null 2>&1; then
        warn "No free GPU — deleting the MaaS GPU model ${o}"; oc delete llminferenceservice "$o" -n "$PROJECT" --wait=true
      fi
    done
    for o in $GPU_ISVCS; do
      if oc get inferenceservice "$o" -n "$PROJECT" >/dev/null 2>&1; then
        warn "No free GPU — stopping the InferenceService ${o} (restore: oc annotate inferenceservice ${o} -n ${PROJECT} serving.kserve.io/stop-)"
        oc annotate inferenceservice "$o" -n "$PROJECT" serving.kserve.io/stop=true --overwrite
        oc wait --for=delete pod -l serving.kserve.io/inferenceservice="$o" -n "$PROJECT" --timeout=5m || true
      fi
    done
  fi
  ensure_gpu_profiles
  oc apply -k "$mdir" -n "$PROJECT"
  # Single GPU: a changed LLMInferenceService cannot roll (the old pod keeps the GPU until the new
  # one is Ready, and there is no update-strategy field). Drop the older ReplicaSets so the new pod
  # gets the GPU.
  if [ "$total" -le 1 ]; then
    sleep 10
    oc get rs -n "$PROJECT" -o json | jq -r --arg re "^${llmis}-kserve-[a-z0-9]+$" '[.items[] | select(.metadata.name | test($re))] | sort_by(.metadata.creationTimestamp) | .[:-1][] | .metadata.name' \
      | while read -r rs; do oc delete rs "$rs" -n "$PROJECT"; done
  fi
  oc wait --for=condition=Ready llminferenceservice/"$llmis" -n "$PROJECT" --timeout=30m
  # The Ready condition can still reflect the previous pod after a change: wait for the rollout too.
  until oc get deploy "${llmis}-kserve" -n "$PROJECT" >/dev/null 2>&1; do sleep 5; done
  oc rollout status deploy/"${llmis}-kserve" -n "$PROJECT" --timeout=30m
  oc apply -k "$subdir"
  MAAS_GPU_OK=no
  if maas_try_model "$llmis" "$served" "$sub"; then MAAS_GPU_OK=yes
  else warn "${served} did not answer through MaaS (see above)"; fi
}

# -----------------------------------------------------------------------------
# Module 7 (optional) — LiteLLM gateway in front of the workshop's models
step_litellm() {
  log "Module 7 Ex1-2: LiteLLM namespace + secrets"
  export CLUSTER_DOMAIN; CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')
  oc apply -f manifests/07-litellm/namespace.yaml
  local HOST; HOST=$(maas_host)
  # MaaS API keys (max lifetime 90 days) for the governed entries; empty if MaaS/subscription absent.
  maas_key() {
    oc get maassubscription "$1" -n models-as-a-service >/dev/null 2>&1 || return 0
    curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" -H "Authorization: Bearer $(oc whoami -t)" \
      -H "Content-Type: application/json" \
      -d "{\"name\":\"litellm-$1\",\"expiresIn\":\"720h\",\"subscription\":\"$1\"}" | jq -r '.key // empty'
  }
  # PostgreSQL credentials for the admin UI database (kept across re-runs: the data lives on a PVC).
  if ! oc get secret litellm-db -n litellm >/dev/null 2>&1; then
    local dbpw; dbpw=$(openssl rand -hex 16)
    oc create secret generic litellm-db -n litellm \
      --from-literal=POSTGRESQL_USER=litellm --from-literal=POSTGRESQL_PASSWORD="$dbpw" \
      --from-literal=POSTGRESQL_DATABASE=litellm \
      --from-literal=DATABASE_URL="postgresql://litellm:${dbpw}@litellm-db.litellm.svc.cluster.local:5432/litellm"
  fi
  if ! oc get secret litellm-secrets -n litellm >/dev/null 2>&1; then
    oc create secret generic litellm-secrets -n litellm --from-literal=LITELLM_MASTER_KEY="sk-litellm-$(openssl rand -hex 16)"
  fi
  # Fill in any MaaS key that is missing or empty (e.g. a model published after LiteLLM was set up).
  local var sub cur new
  for pair in MAAS_API_KEY:granite-33-2b-demo MAAS_QWEN_API_KEY:qwen25-05b-demo MAAS_GEMMA_API_KEY:gemma-4-26b-a4b-demo \
              MAAS_MINISTRAL_API_KEY:ministral-3-14b-demo; do
    var=${pair%%:*}; sub=${pair#*:}
    cur=$(oc get secret litellm-secrets -n litellm -o jsonpath="{.data.${var}}" | base64 -d 2>/dev/null || true)
    if [ -z "$cur" ]; then
      new=$(maas_key "$sub")
      oc patch secret litellm-secrets -n litellm --type merge -p "{\"stringData\":{\"${var}\":\"${new}\"}}" >/dev/null
      echo "${var}: $([ -n "$new" ] && echo "created for ${sub}" || echo "empty (${sub} not published)")"
    else
      echo "${var}: kept"
    fi
  done

  # Include the optional models only if they are deployed (InferenceService or MaaS model).
  local qwen=no gemma=no ministral=no dir=manifests/07-litellm
  { oc get inferenceservice qwen25-05b -n "$PROJECT" || oc get llminferenceservice qwen25-05b-maas -n "$PROJECT"; } >/dev/null 2>&1 && qwen=yes
  { oc get inferenceservice gemma-4-26b-a4b -n "$PROJECT" || oc get llminferenceservice gemma-4-26b-a4b-maas -n "$PROJECT"; } >/dev/null 2>&1 && gemma=yes
  { oc get inferenceservice ministral-3-14b -n "$PROJECT" || oc get llminferenceservice ministral-3-14b-maas -n "$PROJECT"; } >/dev/null 2>&1 && ministral=yes
  [ "$qwen" = yes ] && dir=${dir}-qwen
  [ "$gemma" = yes ] && dir=${dir}-gemma
  if [ "$ministral" = yes ]; then
    if [ "$qwen" = no ] && [ "$gemma" = no ]; then
      dir=manifests/07-litellm-ministral
    elif [ -z "${LITELLM_DIR:-}" ]; then
      warn "Ministral 3 14B is deployed too, but there is no ready-made variant for this combination:"
      warn "add ../07-litellm/components/ministral to ${dir}'s components (or a copy) and set LITELLM_DIR"
    fi
  fi
  # LITELLM_DIR overrides the choice (any variant directory under manifests/).
  dir=${LITELLM_DIR:-$dir}
  log "Module 7 Ex3: deploy LiteLLM (${dir}; qwen=${qwen} gemma=${gemma} ministral=${ministral})"
  oc kustomize "$dir" | render_domain | oc apply -f -
  oc rollout status deploy/litellm-db -n litellm --timeout=5m
  # oc apply does not prune: drop the RoleBindings of models no longer included.
  [ "$qwen" = yes ] || oc delete rolebinding litellm-qwen25-05b -n "$PROJECT" --ignore-not-found
  [ "$gemma" = yes ] || oc delete rolebinding litellm-gemma-4-26b-a4b -n "$PROJECT" --ignore-not-found
  case "$dir" in *ministral*) ;; *) oc delete rolebinding litellm-ministral-3-14b -n "$PROJECT" --ignore-not-found ;; esac
  # ConfigMap left over from the pre-generator layout (the config name now carries a hash).
  oc delete configmap litellm-config -n litellm --ignore-not-found
  oc rollout status deploy/litellm -n litellm --timeout=5m
  echo "LiteLLM endpoint: https://$(oc get route litellm -n litellm -o jsonpath='{.spec.host}')"
  echo "Admin UI:         https://$(oc get route litellm -n litellm -o jsonpath='{.spec.host}')/ui"
  echo "  username: admin   password: the master key ->"
  echo "  oc get secret litellm-secrets -n litellm -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d"
}

# Module 7 Ex4-5 — call every deployed model through LiteLLM
step_litellm_test() {
  local URL KEY m code
  URL=https://$(oc get route litellm -n litellm -o jsonpath='{.spec.host}')
  KEY=$(oc get secret litellm-secrets -n litellm -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)
  log "Module 7 Ex4: models behind ${URL}"
  curl -sS "${URL}/v1/models" -H "Authorization: Bearer ${KEY}" | jq -r '.data[].id'
  echo -n "Without the master key (expect 401): "; curl -sS -o /dev/null -w "%{http_code}\n" "${URL}/v1/models"
  # Test exactly the models LiteLLM is configured with (Qwen only appears with 07-litellm-qwen).
  for m in $(curl -sS "${URL}/v1/models" -H "Authorization: Bearer ${KEY}" | jq -r '.data[].id'); do
    # skip models whose back end is not deployed
    case "$m" in
      *-maas) oc get llminferenceservice "$m" -n "$PROJECT" >/dev/null 2>&1 || { echo "[$m] not deployed — skipped"; continue; } ;;
      *)      oc get inferenceservice "$m" -n "$PROJECT" >/dev/null 2>&1 || { echo "[$m] not deployed — skipped"; continue; } ;;
    esac
    code=$(curl -sS -m 120 -o /tmp/litellm-r.json -w '%{http_code} %{time_total}s' "${URL}/v1/chat/completions" \
      -H "Authorization: Bearer ${KEY}" -H "Content-Type: application/json" \
      -d "{\"model\":\"${m}\",\"messages\":[{\"role\":\"user\",\"content\":\"In one sentence, what is OpenShift?\"}],\"max_tokens\":40}")
    echo "[$m] HTTP ${code} -> $(jq -r '(.choices[0].message.content // .error.message) | tostring' /tmp/litellm-r.json 2>/dev/null | tr '\n' ' ' | cut -c1-100)"
  done
  rm -f /tmp/litellm-r.json
}

# -----------------------------------------------------------------------------
# clean — remove EVERYTHING the workshop installs: workloads, LiteLLM, MaaS stack and operators,
# KEDA, RHOAI, the GPU stack and the hardware profiles. Best effort and re-runnable.
#   CONFIRM=yes         skip the confirmation prompt
#   CLEAN_DRY_RUN=yes   print what would be deleted, change nothing
#   CLEAN_CRDS=yes      also delete the CRDs of the removed operators (shared CRDs are left alone)
run() { # execute (or print in dry-run) a command; never abort the clean on failure
  if [ "${CLEAN_DRY_RUN:-}" = yes ]; then echo "  [dry-run] $*"; return 0; fi
  # Safety net: a delete that waits on an object a controller keeps recreating would hang forever.
  timeout "${CLEAN_CMD_TIMEOUT:-300}" "$@" || warn "failed or timed out after ${CLEAN_CMD_TIMEOUT:-300}s (continuing): $*"
}
remove_operator() { # <namespace> <subscription> [delete-namespace: yes|no]
  local ns=$1 sub=$2 delns=${3:-no} csv
  csv=$(oc get subscription "$sub" -n "$ns" -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)
  run oc delete subscription "$sub" -n "$ns" --ignore-not-found
  [ -n "$csv" ] && run oc delete csv "$csv" -n "$ns" --ignore-not-found
  [ "$delns" = yes ] && run oc delete namespace "$ns" --ignore-not-found --wait=false
  return 0
}
# Namespaces created by the workshop / RHOAI (used by clean and by the default pre-check).
WORKSHOP_NAMESPACES="litellm rhoai-deploy llm-katan kuadrant-system redhat-ods-applications redhat-ods-monitoring
  redhat-ods-operator rhods-notebooks rhoai-model-registries models-as-a-service ai-tenants redhat-ai-gateway-infra
  openshift-keda openshift-lws-operator openshift-jobset-operator openshift-cluster-observability-operator
  openshift-opentelemetry-operator cert-manager-operator cert-manager nvidia-gpu-operator openshift-nfd"
existing_ns() { local n out=""; for n in "$@"; do oc get ns "$n" >/dev/null 2>&1 && out="$out $n"; done; echo $out; }
terminating_ns() { local n out=""; for n in "$@"; do [ "$(oc get ns "$n" -o jsonpath='{.status.phase}' 2>/dev/null)" = Terminating ] && out="$out $n"; done; echo $out; }
# Clear finalizers on every object left in a namespace (only used when its controllers are gone and the
# namespace is stuck Terminating).
force_finalize_ns() { # <namespace>
  local ns=$1 r o
  warn "namespace ${ns} is stuck terminating — clearing finalizers of objects whose controllers are gone"
  for r in $(oc api-resources --verbs=list --namespaced -o name 2>/dev/null); do
    for o in $(oc get "$r" -n "$ns" -o json 2>/dev/null | jq -r '.items[]? | select((.metadata.finalizers // []) | length > 0) | "\(.kind)/\(.metadata.name)"'); do
      run oc patch "$r" "${o#*/}" -n "$ns" --type merge -p '{"metadata":{"finalizers":null}}'
    done
  done
}
# Wait until the namespaces are gone; after <timeout> seconds, force-finalize the ones still terminating.
wait_ns_gone() { # <timeout-seconds> <namespace>...
  local timeout=$1; shift
  [ "${CLEAN_DRY_RUN:-}" = yes ] && { echo "  [dry-run] wait for namespaces to be deleted: $*"; return 0; }
  local t=0 left n
  while left=$(existing_ns "$@"); [ -n "$left" ] && [ "$t" -lt "$timeout" ]; do
    echo "  waiting for namespaces to be deleted:${left:+ }${left}"; sleep 15; t=$((t+15))
  done
  [ -z "$left" ] && return 0
  remove_stale_webhooks   # a webhook pointing into a terminating namespace would reject the patches below
  for n in $(terminating_ns $left); do force_finalize_ns "$n"; done
  t=0; while left=$(existing_ns "$@"); [ -n "$left" ] && [ "$t" -lt 120 ]; do sleep 10; t=$((t+10)); done
  [ -z "$left" ] || warn "namespaces still present: ${left} (check: oc get ns <name> -o yaml)"
}
# Delete webhook configurations whose services live only in workshop namespaces that are gone or
# terminating (left behind by operators; with failurePolicy Fail they block API calls and namespace
# deletion). Webhooks for services in Active or non-workshop namespaces are kept.
remove_stale_webhooks() {
  local k name svcns alive ns
  for k in validatingwebhookconfiguration mutatingwebhookconfiguration; do
    oc get "$k" -o json 2>/dev/null | jq -r '.items[] | "\(.metadata.name) \([.webhooks[]?.clientConfig.service.namespace | select(.)] | unique | join(","))"' \
      | while read -r name svcns; do
          [ -n "$svcns" ] || continue
          alive=no
          for ns in ${svcns//,/ }; do
            case " $(echo $WORKSHOP_NAMESPACES) " in *" $ns "*) ;; *) alive=yes ;; esac   # not ours: keep
            [ "$(oc get ns "$ns" -o jsonpath='{.status.phase}' 2>/dev/null)" = Active ] && alive=yes
          done
          [ "$alive" = yes ] || run oc delete "$k" "$name" --ignore-not-found
        done
  done
}
# default/install pre-check: a namespace still terminating from a previous clean blocks RHOAI.
wait_terminating_workshop_ns() {
  local left t=0
  left=$(terminating_ns $WORKSHOP_NAMESPACES)
  [ -n "$left" ] || return 0
  warn "namespaces from a previous clean are still terminating:${left}"
  while left=$(terminating_ns $WORKSHOP_NAMESPACES); [ -n "$left" ] && [ "$t" -lt 600 ]; do
    echo "  waiting:${left}"; sleep 15; t=$((t+15))
  done
  if [ -n "$left" ]; then
    warn "still terminating after 10 min:${left} — run 'scripts/install.sh clean' again to finish the cleanup"
    exit 1
  fi
}

step_clean() {
  log "CLEAN: delete everything installed by the workshop on $(oc whoami --show-server)"
  cat <<EOF
This removes: the workshop project and models (rhoai-deploy), LiteLLM, llm-katan, the MaaS gateway,
PostgreSQL and Kuadrant, the operators the workshop uses (Connectivity Link + Authorino/Limitador/DNS,
cert-manager, LeaderWorkerSet, JobSet, Cluster Observability, OpenTelemetry, Custom Metrics
Autoscaler/KEDA), Red Hat OpenShift AI (DataScienceCluster, operator and namespaces), the GPU stack
(ClusterPolicy, NVIDIA GPU Operator, Node Feature Discovery) and the GPU hardware profiles.
Workloads in other projects that depend on these (e.g. models in my-first-model) stop working.
EOF
  if [ "${CLEAN_DRY_RUN:-}" != yes ] && [ "${CONFIRM:-}" != yes ]; then
    if [ -t 0 ]; then
      read -r -p "Type 'delete everything' to continue: " ans
      [ "$ans" = "delete everything" ] || { echo "Aborted."; exit 1; }
    else
      echo "Refusing to run non-interactively without CONFIRM=yes." >&2; exit 1
    fi
  fi
  export CLUSTER_DOMAIN; CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)

  log "clean 1/8: LiteLLM (Module 7) + its MaaS keys"
  if oc get crd maassubscriptions.maas.opendatahub.io >/dev/null 2>&1 && [ "${CLEAN_DRY_RUN:-}" != yes ]; then
    local HOST id; HOST=$(maas_host)
    for id in $(curl -sSk -m 20 -X POST "${HOST}/maas-api/v1/api-keys/search" -H "Authorization: Bearer $(oc whoami -t)" \
        -H "Content-Type: application/json" -d '{}' 2>/dev/null | jq -r '.data[]? | select(.status=="active") | .id' 2>/dev/null); do
      curl -sSk -m 20 -X DELETE "${HOST}/maas-api/v1/api-keys/${id}" -H "Authorization: Bearer $(oc whoami -t)" >/dev/null || true
    done
  fi
  run oc delete rolebinding litellm-granite-33-2b litellm-qwen25-05b litellm-gemma-4-26b-a4b litellm-ministral-3-14b -n "$PROJECT" --ignore-not-found
  run oc delete namespace litellm --ignore-not-found --wait=false

  log "clean 2/8: workshop models and governance (Modules 4-6, GPU)"
  local d
  for d in 06-llmd/autoscaling-keda 06-llmd/autoscaling-keda-qwen 06-llmd/maas-subscription 06-llmd/maas-subscription-qwen \
           05-maas/subscription 05-maas/subscription-qwen 05-maas/subscription-gemma 05-maas/subscription-ministral \
           05-maas/telemetry; do
    run oc delete -k "manifests/$d" --ignore-not-found
  done
  run oc delete clustertriggerauthentication ai-inference-keda-thanos --ignore-not-found
  run oc delete namespace "$PROJECT" llm-katan --ignore-not-found --wait=false
  run oc delete -f manifests/05-maas/perses-dashboard-external-models.yaml --ignore-not-found

  log "clean 3/8: MaaS platform (gateway, PostgreSQL, Kuadrant, console plugin, UWM)"
  run oc delete gateway maas-default-gateway -n openshift-ingress --ignore-not-found --timeout=3m
  run oc delete route maas-gateway-route -n openshift-ingress --ignore-not-found
  run oc delete configmap maas-default-gateway-config -n openshift-ingress --ignore-not-found
  # openshift-default is OpenShift's standard Gateway API class name: remove it only if no other
  # Gateway still uses it.
  if [ -z "$(oc get gateway -A -o json 2>/dev/null | jq -r '.items[] | select(.spec.gatewayClassName=="openshift-default" and .metadata.name!="maas-default-gateway") | .metadata.name')" ]; then
    run oc delete gatewayclass openshift-default --ignore-not-found
  else
    warn "GatewayClass openshift-default is used by other Gateways — keeping it"
  fi
  run oc delete -k manifests/05-maas/postgres -n redhat-ods-applications --ignore-not-found
  run oc delete secret postgres-creds maas-db-config -n redhat-ods-applications --ignore-not-found
  run oc delete -f manifests/05-maas/connectivity-link/authorino-service-ca-trust.yaml --ignore-not-found
  run oc delete kuadrant kuadrant -n kuadrant-system --ignore-not-found --timeout=3m
  run oc delete namespace kuadrant-system --ignore-not-found --wait=false
  local plugins; plugins=$(oc get console.operator.openshift.io cluster -o json 2>/dev/null | jq -c '[.spec.plugins[]? | select(. != "kuadrant-console-plugin")]')
  [ -n "$plugins" ] && run oc patch console.operator.openshift.io cluster --type merge -p "{\"spec\":{\"plugins\":${plugins}}}"
  # UWM: delete the ConfigMap only if it is exactly the workshop's (enableUserWorkload: true only).
  if [ "$(oc get cm cluster-monitoring-config -n openshift-monitoring -o jsonpath='{.data.config\.yaml}' 2>/dev/null | tr -d ' \n')" = "enableUserWorkload:true" ]; then
    run oc delete -k manifests/05-maas/uwm --ignore-not-found
  else
    warn "cluster-monitoring-config has other settings (or is absent) — leaving it; set enableUserWorkload: false yourself if wanted"
  fi

  # RHOAI goes BEFORE the operators below: its controllers (MaaS, KServe) and the Cluster Observability
  # Operator must still be running to process the finalizers of the objects they manage.
  log "clean 4/8: Red Hat OpenShift AI (while its controllers and the observability operators still run)"
  run oc delete -k manifests/00-gpu/hardware-profiles --ignore-not-found
  if oc get crd aitenants.maas.opendatahub.io >/dev/null 2>&1; then
    run oc delete aitenants.maas.opendatahub.io --all -A --ignore-not-found --timeout=3m
  fi
  if oc get crd maastenantconfigs.maas.opendatahub.io >/dev/null 2>&1; then
    run oc delete maastenantconfigs.maas.opendatahub.io --all -A --ignore-not-found --timeout=3m
  fi
  run oc delete datasciencecluster --all --ignore-not-found --timeout=10m
  run oc delete dscinitialization --all --ignore-not-found --timeout=10m
  local rhoai_ns="redhat-ods-applications redhat-ods-monitoring rhods-notebooks rhoai-model-registries
    models-as-a-service ai-tenants redhat-ai-gateway-infra"
  run oc delete namespace $rhoai_ns --ignore-not-found --wait=false
  # Deleting the DSC removes the KServe/ODH webhook pods, but RHOAI's webhook configurations stay and
  # (failurePolicy Fail) reject the deletion of the remaining objects: remove them before waiting.
  remove_stale_webhooks
  wait_ns_gone 300 $rhoai_ns
  remove_operator redhat-ods-operator rhods-operator no
  run oc delete namespace redhat-ods-operator --ignore-not-found --wait=false
  # RHOAI creates webhook configurations at runtime; OLM does not remove them with the operator.
  remove_stale_webhooks

  log "clean 5/8: KEDA, LeaderWorkerSet, JobSet, observability operators"
  run oc delete kedacontroller keda -n openshift-keda --ignore-not-found --timeout=3m
  remove_operator openshift-keda openshift-custom-metrics-autoscaler-operator yes
  run oc delete -f manifests/05-maas/serving-operators/operator-config.yaml --ignore-not-found --timeout=3m
  remove_operator openshift-lws-operator leader-worker-set yes
  remove_operator openshift-jobset-operator job-set yes
  remove_operator openshift-cluster-observability-operator cluster-observability-operator yes
  remove_operator openshift-opentelemetry-operator opentelemetry-product yes

  log "clean 6/8: Connectivity Link (+ Authorino, Limitador, DNS) and cert-manager operators"
  remove_operator openshift-operators rhcl-operator no
  local s
  for s in $(oc get subscription -n openshift-operators -o json 2>/dev/null | jq -r '.items[] | select(.spec.name | test("^(authorino-operator|limitador-operator|dns-operator)$")) | .metadata.name'); do
    remove_operator openshift-operators "$s" no
  done
  remove_operator cert-manager-operator openshift-cert-manager-operator yes
  run oc delete namespace cert-manager --ignore-not-found --wait=false

  log "clean 7/8: GPU stack (ClusterPolicy, NVIDIA GPU Operator, Node Feature Discovery)"
  run oc delete -f manifests/00-gpu/validation/cuda-vectoradd.yaml --ignore-not-found
  run oc delete clusterpolicy --all --ignore-not-found --timeout=10m
  for s in $(oc get subscription -n nvidia-gpu-operator -o name 2>/dev/null); do remove_operator nvidia-gpu-operator "${s#*/}" no; done
  run oc delete namespace nvidia-gpu-operator --ignore-not-found --wait=false
  run oc delete nodefeaturediscovery --all -n openshift-nfd --ignore-not-found --timeout=5m
  remove_operator openshift-nfd nfd yes

  log "clean 8/8: CRDs (only with CLEAN_CRDS=yes)"
  if [ "${CLEAN_CRDS:-}" = yes ]; then
    # Groups owned by the removed operators. Gateway API, cert-manager and Argo CRDs are left alone
    # (other cluster components or operators may use them).
    local crds
    crds=$(oc get crd -o name | grep -E '\.(opendatahub\.io|kserve\.io|kuadrant\.io|nvidia\.com|nfd\.openshift\.io|nfd\.k8s-sigs\.io|keda\.sh|leaderworkerset\.x-k8s\.io|jobset\.x-k8s\.io|llmd\.ai|monitoring\.rhobs|perses\.dev|opentelemetry\.io|inference\.networking\.x-k8s\.io)$' || true)
    for d in $crds; do run oc delete "$d" --ignore-not-found --wait=false; done
  else
    echo "  CRDs kept (set CLEAN_CRDS=yes to remove them)."
  fi

  log "clean: waiting for the workshop namespaces to be deleted"
  wait_ns_gone 300 $WORKSHOP_NAMESPACES
  remove_stale_webhooks
  [ "${CLEAN_DRY_RUN:-}" = yes ] || { left=$(existing_ns $WORKSHOP_NAMESPACES); echo "  remaining workshop namespaces: ${left:-none}"; }
}

# -----------------------------------------------------------------------------
# default — the full workshop: Granite on CPU, plus the GPU configuration that matches the detected GPU.
# The GPU stack is installed first, because GPU type and memory are only known (as GPU Feature
# Discovery node labels) once the driver stack runs.
step_default() {
  CPU_MODEL=granite; set_cpu_model
  step_preflight
  wait_terminating_workshop_ns
  step_gpu
  log "default: GPU detection"
  detect_gpu; describe_gpu
  [ "$GPU_TIER" = none ] || step_gpu_validate
  step_rhoai
  step_serving
  step_vllm_cpu
  case "$GPU_TIER" in
    none) ;;
    small)
      GPU_MODEL_DIR=$GPU_ISVC_DIR step_vllm_gpu ;;
    *)
      if [ "$GPU_COUNT" -ge 2 ]; then
        GPU_MODEL_DIR=$GPU_ISVC_DIR step_vllm_gpu
      else
        # One GPU cannot hold both Gemma deployments: serve it through MaaS (also reachable via LiteLLM).
        warn "default: single GPU — Gemma is served through MaaS only; skipping the Gemma InferenceService"
      fi ;;
  esac
  step_maas
  step_maas_test
  if [ -n "$GPU_MAAS_DIR" ]; then GPU_MAAS_MODEL_DIR=$GPU_MAAS_DIR step_maas_gpu; fi
  step_llmd
  step_litellm
  step_litellm_test
}

# -----------------------------------------------------------------------------
STEPS_ALL=(preflight gpu gpu-validate rhoai serving vllm-gpu vllm-cpu maas maas-test llmd)
usage() {
  cat <<EOF
Steps (run in this order):
  preflight         check tools, login, nodes/GPUs, gateway mode
  gpu               Module 0: NFD + NVIDIA GPU Operator + ClusterPolicy (skipped if no NVIDIA GPU;
                    GPU_MIG_CONFIG=<layout> also partitions MIG-capable GPUs such as H100)
  gpu-validate      Module 0: GPU node validation (labels, allocatable, validator, nvidia-smi, CUDA vectorAdd)
  rhoai             Module 1: RHOAI 3.5 operator, DSCI, DSC
  serving           Module 3: project, vLLM CPU runtime + vLLM CUDA runtime
  vllm-gpu          deploy + test Gemma 4 26B-A4B on vLLM CUDA (FP8/32K on H100, NVFP4/8K otherwise)
  vllm-cpu          Module 4: deploy + test the CPU model on vLLM CPU (x86 nodes)
                    CPU_MODEL=granite (default, Granite 3.3 2B) | qwen (Qwen2.5-0.5B) — also used by maas/llmd
  maas              Module 5 Ex1-5: Postgres, RHCL, gateway, UWM, operators, MaaS, model, subscription
  maas-test         Module 5 Ex6-7: API key, inference, rate limiting
  playground-fix    Module 5 Ex9: hostAliases on the playground (after creating it in the UI; ClusterIP only)
  external-models   Module 5a: llm-katan simulator external models (optional, needs helm)
  llmd              Module 6 Ex1-4: KEDA, llm-d LLMInferenceService, MaaS subscription, ScaledObject
  llmd-load         Module 6 Ex5: background load test to trigger scaling (optional)
  maas-gpu          Module 5 Ex10: Gemma GPU LLMInferenceService + MaaS subscription (optional; on a
                    single-GPU cluster it stops the Gemma InferenceService)
  litellm           Module 7: LiteLLM gateway (namespace, secrets incl. MaaS keys, deployment, Route) (optional;
                    includes Qwen and/or Gemma entries only if those models are deployed)
  litellm-test      Module 7: call every deployed model through LiteLLM (optional)
  all               ${STEPS_ALL[*]}
  default           full workshop: Granite on CPU + the GPU configuration for the detected GPU
                    (none -> CPU only; <20GB -> small Granite GPU model; 20-39GB -> Gemma NVFP4 8K;
                    >=40GB Hopper -> Gemma FP8 32K + nvidia-h100; >=40GB other -> Gemma FP8 32K)
  gpu-detect        show the detected GPU and the configuration default would apply (read-only)
  clean             DELETE everything the workshop installed (CONFIRM=yes, CLEAN_DRY_RUN=yes, CLEAN_CRDS=yes)
EOF
}

# Run the steps only when executed; when sourced (scripts/deploy-model.sh) just define the functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  [ $# -eq 0 ] && { usage; exit 0; }
  [ "$1" = all ] && set -- "${STEPS_ALL[@]}"
  for s in "$@"; do
    fn="step_${s//-/_}"
    declare -F "$fn" >/dev/null || { echo "unknown step: $s"; usage; exit 1; }
    "$fn"
  done
  log "Done: $*"
fi
