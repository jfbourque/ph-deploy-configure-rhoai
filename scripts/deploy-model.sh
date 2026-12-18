#!/usr/bin/env bash
# =============================================================================
# Deploy (or remove) one workshop model, as single serving or through MaaS.
# Uses the steps and helpers of scripts/install.sh; the platform must already be installed.
#
# Usage:
#   scripts/deploy-model.sh <model> <mode> [--gpu] [--litellm]
#   scripts/deploy-model.sh delete <model> <mode> [--gpu]
#   scripts/deploy-model.sh status
#
#   model  granite    IBM Granite 3.3 2B          CPU (default) or GPU (--gpu, single only)
#          qwen       Qwen2.5-0.5B                CPU
#          gemma      Gemma 4 26B-A4B             GPU, >= 20 GB (build picked from the detected GPU)
#          ministral  Ministral 3 14B (FP8)       GPU, >= 20 GB (64K context + nvidia-h100 profile on Hopper)
#   mode   single     KServe InferenceService, OpenShift token auth (Module 4)
#          maas       LLMInferenceService behind the MaaS gateway, API keys + rate limits (Module 5)
#   --litellm  also refresh the LiteLLM gateway (Module 7) and call every model through it
#
# Examples:
#   scripts/deploy-model.sh qwen single
#   scripts/deploy-model.sh ministral maas --litellm
#   scripts/deploy-model.sh delete gemma single
#
# Prerequisites (scripts/install.sh steps): rhoai, serving; gpu for GPU models; maas for maas mode.
# Single GPU: one GPU model at a time — deploying one frees the GPU from the other workshop GPU
# models (deleted; a single-serving model taken over by a MaaS model is only stopped).
# =============================================================================
set -euo pipefail
# shellcheck source=install.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/install.sh"

die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

usage() { sed -n '3,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

ACTION=deploy MODEL="" MODE="" GPU=no LITELLM=no
POS=()
for a in "$@"; do
  case "$a" in
    --gpu) GPU=yes ;;
    --litellm) LITELLM=yes ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option: $a" ;;
    *) POS+=("$a") ;;
  esac
done
set -- "${POS[@]+"${POS[@]}"}"
[ $# -gt 0 ] || { usage; exit 0; }
case "$1" in
  status) ACTION=status ;;
  delete) ACTION=delete; shift ;;
esac
if [ "$ACTION" != status ]; then
  [ $# -eq 2 ] || { usage; exit 1; }
  MODEL=$1 MODE=$2
  case "$MODEL" in granite|qwen|gemma|ministral) ;; *) die "model must be granite, qwen, gemma or ministral (got '$MODEL')" ;; esac
  case "$MODE" in single|maas) ;; *) die "mode must be single or maas (got '$MODE')" ;; esac
fi

oc whoami >/dev/null 2>&1 || die "not logged in to a cluster (oc login ...)"

# -----------------------------------------------------------------------------
status() {
  log "Models in ${PROJECT}"
  echo "Single serving (InferenceService):"
  oc get inferenceservice -n "$PROJECT" -o json 2>/dev/null | jq -r '.items[] |
    "  \(.metadata.name)\t ready=\([.status.conditions[]? | select(.type=="Ready")][0].status // "Unknown")\(if .metadata.annotations["serving.kserve.io/stop"]=="true" then " (stopped)" else "" end)"' | column -t -s $'\t'
  echo "MaaS (LLMInferenceService):"
  oc get llminferenceservice -n "$PROJECT" -o json 2>/dev/null | jq -r '.items[] |
    "  \(.metadata.name)\t ready=\([.status.conditions[]? | select(.type=="Ready")][0].status // "Unknown")"' | column -t -s $'\t'
  echo "GPUs: $(gpu_total) schedulable; pods holding one:"
  oc get pods -A -o json | jq -r '.items[] | select(.status.phase=="Running" or .status.phase=="Pending")
    | select([.spec.containers[].resources.limits["nvidia.com/gpu"] // empty] | length > 0) | "  \(.metadata.namespace)/\(.metadata.name)"'
}
[ "$ACTION" = status ] && { status; exit 0; }

# -----------------------------------------------------------------------------
# Resolve the overlays: SINGLE_DIR (InferenceService) or MAAS_DIR + SUB_DIR (LLMInferenceService +
# subscription), and whether the model needs a GPU.
NEEDS_GPU=no SINGLE_DIR="" MAAS_DIR="" SUB_DIR=""
need_20gb() { # detect the GPU; Gemma and Ministral need >= 20 GB
  detect_gpu; describe_gpu
  case "$GPU_TIER" in
    none)  die "${MODEL} needs an NVIDIA GPU (run scripts/install.sh gpu first)" ;;
    small) die "${MODEL} needs a GPU with >= 20 GB (this one has ${GPU_MEM_MIB} MiB) — try: granite single --gpu" ;;
  esac
}
case "$MODEL:$MODE" in
  granite:single|qwen:single)
    if [ "$GPU" = yes ]; then
      [ "$MODEL" = granite ] || die "qwen has no GPU overlay — it runs on CPU only"
      NEEDS_GPU=yes; SINGLE_DIR=manifests/04-vllm/granite-33-2b-gpu
    else
      CPU_MODEL=$MODEL; set_cpu_model; SINGLE_DIR=$CPU_ISVC_DIR
    fi ;;
  granite:maas|qwen:maas)
    [ "$GPU" = no ] || die "$MODEL is published through MaaS on CPU only (no --gpu)"
    CPU_MODEL=$MODEL; set_cpu_model
    MAAS_DIR=manifests/05-maas/model${CPU_SFX}; SUB_DIR=manifests/05-maas/subscription${CPU_SFX} ;;
  gemma:single)
    NEEDS_GPU=yes
    if [ "$ACTION" = delete ]; then SINGLE_DIR=manifests/04-vllm/gemma-4-26b-gpu   # same names in every build
    else need_20gb; SINGLE_DIR=$GPU_ISVC_DIR; fi ;;
  gemma:maas)
    NEEDS_GPU=yes; SUB_DIR=manifests/05-maas/subscription-gemma
    if [ "$ACTION" = delete ]; then MAAS_DIR=manifests/05-maas/model-gemma
    else need_20gb; MAAS_DIR=$GPU_MAAS_DIR; fi ;;
  ministral:*)
    NEEDS_GPU=yes; SUB_DIR=manifests/05-maas/subscription-ministral
    # Hopper (H100/H200): same build with a 64K context and the nvidia-h100 profile; same object names,
    # so delete works with either overlay.
    sfx=gpu msfx=""
    if [ "$ACTION" != delete ]; then need_20gb; [ "$GPU_TIER" = hopper ] && sfx=h100 msfx=-h100; fi
    SINGLE_DIR=manifests/04-vllm/ministral-3-14b-$sfx
    MAAS_DIR=manifests/05-maas/model-ministral$msfx ;;
esac

# Name of the first object of <kind> in a kustomize overlay.
overlay_name() { # <dir> <kind>
  oc kustomize "$1" | oc apply --dry-run=client -o json -f - \
    | jq -r --arg k "$2" '[(if .kind=="List" then .items[] else . end) | select(.kind==$k)][0].metadata.name'
}

# -----------------------------------------------------------------------------
if [ "$ACTION" = delete ]; then
  if [ "$MODE" = single ]; then
    log "Removing InferenceService $(overlay_name "$SINGLE_DIR" InferenceService) (${SINGLE_DIR})"
    oc delete -k "$SINGLE_DIR" -n "$PROJECT" --ignore-not-found --wait=true
  else
    log "Removing MaaS model $(overlay_name "$MAAS_DIR" LLMInferenceService) (${MAAS_DIR}, ${SUB_DIR})"
    oc delete -k "$SUB_DIR" --ignore-not-found
    oc delete -k "$MAAS_DIR" -n "$PROJECT" --ignore-not-found --wait=true
  fi
  if oc get ns litellm >/dev/null 2>&1; then
    echo "If LiteLLM listed this model, refresh it with: scripts/install.sh litellm"
  fi
  log "Done: delete ${MODEL} ${MODE}"
  exit 0
fi

# -----------------------------------------------------------------------------
# Prerequisites
oc get datasciencecluster default-dsc >/dev/null 2>&1 || die "RHOAI is not installed — run: scripts/install.sh rhoai"
if [ "$NEEDS_GPU" = yes ] && [ "$(gpu_total)" -eq 0 ]; then
  die "no schedulable NVIDIA GPU — run: scripts/install.sh gpu (or use a CPU model)"
fi
if [ "$MODE" = single ]; then
  rt=vllm-cpu-x86-runtime; [ "$NEEDS_GPU" = yes ] && rt=vllm-cuda-runtime
  oc get servingruntime "$rt" -n "$PROJECT" >/dev/null 2>&1 || step_serving
else
  oc get ns models-as-a-service >/dev/null 2>&1 && oc get gateway maas-default-gateway -n openshift-ingress >/dev/null 2>&1 \
    || die "MaaS is not set up — run: scripts/install.sh maas (it also publishes Granite through MaaS)"
fi

# -----------------------------------------------------------------------------
# Deploy
case "$MODE:$NEEDS_GPU" in
  single:no)  step_vllm_cpu ;;
  single:yes)
    GPU_MODEL_DIR=$SINGLE_DIR step_vllm_gpu
    isvc=$(overlay_name "$SINGLE_DIR" InferenceService)
    oc get inferenceservice "$isvc" -n "$PROJECT" >/dev/null 2>&1 || die "${isvc} was not deployed (see the warnings above)" ;;
  maas:yes)
    MAAS_GPU_OK=no
    GPU_MAAS_MODEL_DIR=$MAAS_DIR step_maas_gpu
    [ "$MAAS_GPU_OK" = yes ] || die "$(overlay_name "$MAAS_DIR" LLMInferenceService) did not answer through MaaS" ;;
  maas:no)
    log "Module 5 Ex4-5: LLMInferenceService ${CPU_NAME}-maas (CPU) + subscription"
    oc apply -k "$MAAS_DIR" -n "$PROJECT"
    oc wait --for=condition=Ready llminferenceservice/"${CPU_NAME}-maas" -n "$PROJECT" --timeout=15m
    oc apply -k "$SUB_DIR"
    maas_try_model "${CPU_NAME}-maas" "$CPU_NAME" "$(overlay_name "$SUB_DIR" MaaSSubscription)" \
      || die "${CPU_NAME} did not answer through MaaS" ;;
esac

if [ "$LITELLM" = yes ]; then
  step_litellm
  step_litellm_test
elif oc get ns litellm >/dev/null 2>&1; then
  echo "LiteLLM is deployed: add this model to it with scripts/install.sh litellm (or --litellm)"
fi
log "Done: ${MODEL} ${MODE}"
