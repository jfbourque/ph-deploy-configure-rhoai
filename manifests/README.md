# Workshop manifests

Kustomize manifests applied by the learner, module by module, with a status gate (a `Verify` step)
after each. Paths are referenced from the AsciiDoc pages and are relative to the repo root.

| Phase | Path | Applied in |
|-------|------|-----------|
| GPU prerequisites (optional): NFD, NVIDIA GPU Operator, ClusterPolicy, CUDA validation pod, MIG patch (H100/A100) | `00-gpu/` | Module 0 |
| GPU hardware profiles (optional): `nvidia-gpu`, `nvidia-h100` — used by the GPU model deployments | `00-gpu/hardware-profiles` | Module 3, Ex6 |
| GPU serving (optional): `granite-33-2b-gpu` (< 20 GB GPUs), `gemma-4-26b-gpu` (NVFP4, 24 GB GPUs), `gemma-4-26b-gpu-large` (FP8, >= 40 GB non-Hopper), `gemma-4-26b-h100` (FP8, H100) | `04-vllm/*-gpu`, `04-vllm/gemma-4-26b-gpu-large`, `04-vllm/gemma-4-26b-h100` | Module 0, Ex6 |
| Install operator | `01-install/operator` | Module 1 & 2 |
| DataScienceCluster | `01-install/dsc` | Module 1 & 2 |
| Disconnected mirror | `02-disconnected/` | Module 2 |
| vLLM runtime + connection | `03-serving-platform/` | Module 3 |
| vLLM model (granite-33-2b; alternative: qwen25-05b) | `04-vllm/` | Module 4 |
| Alternative CPU model (Qwen2.5-0.5B) for Modules 5 & 6 | `05-maas/{model,subscription}-qwen`, `06-llmd/{service,maas-subscription,autoscaling-keda}-qwen` | Modules 5 & 6 (optional) |
| MaaS (postgres, RHCL, connectivity-link, gateway, serving-operators, uwm, observability-operators, observability-datasource, enable, model, subscription, telemetry) | `05-maas/` | Module 5 (TP) |
| llm-d + KEDA/WVA (operators, service, maas-subscription, autoscaling-keda, autoscaling) | `06-llmd/` | Module 6 (TP) |
| Gemma GPU model through MaaS (optional): GPU LLMInferenceService + subscription; variants for >= 40 GB GPUs (FP8, 32K): `-large` (non-Hopper) and `-h100` | `05-maas/{model,subscription}-gemma`, `05-maas/model-gemma-large`, `05-maas/model-gemma-h100` | Module 5, Ex10 |
| Ministral 3 14B (optional, alternative GPU model, FP8, one 24 GB GPU): InferenceService, MaaS model + subscription, LiteLLM component; `-h100` variants for H100 (64K context, `nvidia-h100` profile) | `04-vllm/ministral-3-14b-gpu`, `04-vllm/ministral-3-14b-h100`, `05-maas/{model,subscription}-ministral`, `05-maas/model-ministral-h100`, `07-litellm/components/ministral`, variant `07-litellm-ministral` | Module 5, Ex10 |
| LiteLLM gateway (optional): base (Granite) with config fragments and Qwen/Gemma components | `07-litellm/` | Module 7 |
| LiteLLM variants: + Qwen, + Gemma, + both | `07-litellm-qwen`, `07-litellm-gemma`, `07-litellm-qwen-gemma` | Module 7 |

## Placeholders to fill

- `02-disconnected/` — `REGISTRY_URL`, `QUAY_PROXY_HOST/ORG` (your mirror/cache).
- `03-serving-platform/connection-s3.yaml` — S3 endpoint, bucket, and credentials (`CHANGE_ME`).
- `05-maas/gateway/{clusterip,loadbalancer}/` — `CLUSTER_DOMAIN` (cluster ingress domain), rendered
  via `envsubst`. Use `clusterip/` for RHDP/bare-metal (no LoadBalancer); `loadbalancer/` for cloud.

## Technology Preview

`05-maas/subscription/*` (MaaS CRs) and `06-llmd/autoscaling/variantautoscaling.yaml` (WVA) use
Technology Preview CRDs. Their API groups/fields may differ on your build — validate with
`oc explain <kind>` before applying.

`05-maas/uwm/` enables OpenShift User Workload Monitoring (`enableUserWorkload: true` in the
`cluster-monitoring-config` ConfigMap). This is a prerequisite, not a workaround: UWM scrapes the
served-model ServiceMonitors/PodMonitors in the project namespace and federates them into
`thanos-querier.openshift-monitoring`, which is the default datasource behind the RHOAI dashboard's
model panels *and* the source Module 6's KEDA/WVA autoscaler reads. Without it the dashboard renders
but the vLLM panels stay empty. Applied in Module 5 (Exercise 3).

`05-maas/observability-datasource/` is a workaround for a RHOAI 3.4.3 + Cluster Observability
Operator 1.5.1 version gap: the RHOAI Monitoring controller fails to create the default Perses
`cluster-prometheus-datasource` because its generated CR omits the `caCert.namespace` the newer
COO CRD requires, so dashboard panels error with `No datasource found ... name 'undefined'`. This
manifest recreates the datasource (+ SA, RBAC, token secret) with the required field. It (and the
matching `prometheus-web-tls-ca` ConfigMap→Secret mirror in Module 5, Exercise 3) can be dropped
once RHOAI ships a build aligned with COO 1.5.x. See Module 5 for the full explanation.

`05-maas/connectivity-link/authorino-service-ca-trust.yaml` is a workaround for the MaaS Tech
Preview: Authorino's RHEL9 image does not trust the OpenShift service-serving CA, so its HTTPS
auth callouts to `maas-api:8443` fail TLS verification and `GET /maas-api/v1/models` returns an
empty catalog. The manifest supplies two auto-injected ConfigMaps (trusted root bundle + service
CA) that Module 5 mounts into Authorino's cert directory. It can be dropped once MaaS switches its
subscription/API-key checks to TokenReview + SubjectAccessReview (no service-CA callout). See the
manifest header and Module 5 for the full explanation.
