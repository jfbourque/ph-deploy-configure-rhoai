<!-- GENERATED from content/modules/ROOT/pages/module-04-vllm-serving.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# Module 4: Model Serving with vLLM

vLLM is the default LLM serving runtime in Red Hat OpenShift AI 3.5. In this module you deploy a model
on a **CPU-only** cluster and make OpenAI-compatible inference requests — no GPU required.

## Learning objectives

By the end of this module you will be able to:

- Deploy `Granite-3.3-2B-Instruct` (single-node, no scheduler) on the vLLM runtime
- Expose the model on a token-authenticated external route
- Send an authenticated inference request to the OpenAI-compatible endpoint
- Compare the model access-control options (internal, external, token auth, governed/MaaS)
- Read the `InferenceService` / `ServingRuntime` YAML to understand vLLM arguments

## Prerequisites

- The model-serving platform is configured ([Module 3](module-03-model-serving-platform.md) complete)
- A storage connection or URI for the model

## Choosing the CPU model

The workshop serves **Granite-3.3-2B-Instruct** by default. **Qwen2.5-0.5B-Instruct** is available as an
alternative CPU model: the same manifests exist for both, so pick one and use it in Modules 4, 5,
and 6.

|  | Granite-3.3-2B-Instruct (default) | Qwen2.5-0.5B-Instruct (alternative) |
|---|---|---|
| Provider / licence | IBM (US), Apache-2.0 | Alibaba Cloud, Apache-2.0 |
| Size and resources | 2B parameters, ~5 GB of weights, 4Gi request / 12Gi limit | 0.5B parameters, ~1 GB of weights, 2Gi request / 8Gi limit |
| CPU response time (4 cores) | A few seconds for short answers; long answers approach the 30s route timeout | About 2 seconds for short answers |
| Resource names | `granite-33-2b`, `granite-33-2b-maas`, `granite-33-2b-llmd`, ... | `qwen25-05b`, `qwen25-05b-maas`, `qwen25-05b-llmd`, ... |
| Manifest directories | `04-vllm/granite-33-2b`, `05-maas/model`, `05-maas/subscription`, `06-llmd/service`, `06-llmd/maas-subscription`, `06-llmd/autoscaling-keda` | `04-vllm/qwen25-05b`, and the same Module 5/6 directories with a `-qwen` suffix (for example `05-maas/model-qwen`) |

The commands in this workshop use Granite-3.3-2B-Instruct. To use Qwen instead, apply the `qwen` directories and
replace `granite-33-2b` with `qwen25-05b` in the resource names (for example
`oc wait inferenceservice/qwen25-05b ...` and the `qwen25-05b-demo` subscription). You can also
deploy both models side by side; the MaaS catalog then lists both.

> [!TIP]
> The install runbook (`scripts/install.sh`) selects the model with `CPU_MODEL=granite` (default) or `CPU_MODEL=qwen`.

## Exercise 1: Deploy the CPU model

Deploy `Granite-3.3-2B-Instruct` as an `InferenceService` bound to the vLLM runtime. The manifest requests CPU
only and disables the scheduler for single-node serving. It also exposes the model **securely**:

- `networking.kserve.io/visibility: exposed` — KServe creates a managed external route (the same as
  ticking **Make deployed models available through an external route** in the dashboard).
- `security.opendatahub.io/enable-auth: "true"` — that route **requires a bearer token** (the
  dashboard's **Require token authentication**). ODH injects a `kube-rbac-proxy` sidecar in front of
  vLLM. The manifest also creates a `ServiceAccount` (`granite-33-2b-caller`) plus a `Role`/`RoleBinding`
  granting it the one permission the proxy checks — `get` on this `InferenceService` — so you have an
  identity to call as.

You will see all of these in Exercise 3. Review the key fields before applying:

1. Inspect the manifest:

   ```bash
   cat manifests/04-vllm/granite-33-2b/inferenceservice.yaml
   ```

   ```yaml
   apiVersion: serving.kserve.io/v1beta1
   kind: InferenceService
   metadata:
     name: granite-33-2b
     annotations:
       serving.kserve.io/deploymentMode: RawDeployment  # <1>
       security.opendatahub.io/enable-auth: "true"      # <2>
     labels:
       networking.kserve.io/visibility: exposed          # <3>
   spec:
     predictor:
       minReplicas: 1
       maxReplicas: 1
       model:
         modelFormat:
           name: vLLM
         runtime: vllm-cpu-x86-runtime                  # <4>
         storageUri: "oci://quay.io/.../granite-3.3-2b-instruct"  # <5>
         args:
           - "--max-model-len=8192"                      # <6>
           - "--max-num-seqs=8"                          # <7>
         env:
           - name: OMP_NUM_THREADS
             value: "4"                                  # <8>
           - name: VLLM_CPU_OMP_THREADS_BIND
             value: "0-3"                                # <9>
         resources:
           limits:
             cpu: "4"
             memory: 12Gi                                # <10>
   ```
   - `<1>` Raw Deployment mode — KServe creates a standard Deployment (no Knative).
   - `<2>` Injects a `kube-rbac-proxy` sidecar; every request must carry a ServiceAccount token authorized to `get` this InferenceService.
   - `<3>` KServe creates and owns an edge-terminated external Route.
   - `<4>` References the pre-installed `vllm-cpu-x86-runtime` ServingRuntime template.
   - `<5>` OCI modelcar image containing the model weights — no S3 or PVC needed.
   - `<6>` Caps context length. Without this, vLLM allocates a KV cache for 32K tokens and OOMs.
   - `<7>` Limits concurrent sequences — keeps memory bounded and makes requests queue sooner (visible in KEDA queue-depth metrics in Module 6).
   - `<8>` Pin OpenMP threads to match the CPU limit — prevents thrashing across all host cores.
   - `<9>` Bind threads to cores 0-3 (single NUMA node) for fast memory access.
   - `<10>` Memory is bounded by `--max-model-len` + KV cache; 12Gi fits the 2B model (~5 GB of bf16 weights plus KV cache).

1. Apply the manifest:

   ```bash
   oc apply -k manifests/04-vllm/granite-33-2b -n rhoai-deploy
   ```

   > [!TIP]
   > Using Qwen? Apply `manifests/04-vllm/qwen25-05b` instead, and use `qwen25-05b` in the commands that follow.

1. Wait for the model to become ready:

   ```bash
   oc wait inferenceservice/granite-33-2b -n rhoai-deploy --for=condition=Ready --timeout=15m
   ```

### Verify

- The `InferenceService` reports `READY=True`:

  ```bash
  oc get inferenceservice granite-33-2b -n rhoai-deploy
  ```

The model is deployed and listening. Now let's make your first authenticated inference request.

![Serving CPU Model](../content/modules/ROOT/assets/images/06-serving-cpu-model.png)

## Exercise 2: Query the OpenAI-compatible API

1. Because the model is exposed (Exercise 1), `.status.url` is the **external** HTTPS route, reachable
   from the bastion. It requires a token, so mint one for the `granite-33-2b-caller` ServiceAccount and
   send it as a bearer token:

   ```bash
   URL=$(oc get inferenceservice granite-33-2b -n rhoai-deploy -o jsonpath='{.status.url}')
   # -> https://granite-33-2b-rhoai-deploy.apps.<cluster-domain>
   TOKEN=$(oc create token granite-33-2b-caller -n rhoai-deploy --duration=1h)
   curl -sk $URL/v1/completions \
     -H "Authorization: Bearer ${TOKEN}" \
     -H "Content-Type: application/json" \
     -d '{"model":"granite-33-2b","prompt":"Red Hat OpenShift AI is","max_tokens":16}' | jq .
   ```

   > [!TIP]
   > For the **internal** (in-cluster) endpoint instead, use `.status.address.url` — it resolves to
   > `http://granite-33-2b-predictor.rhoai-deploy.svc.cluster.local:8080` and only works from a pod or
   > in-cluster terminal, not the bastion.

   The successful request returns the model's completion:

   ![Query CPU Model](../content/modules/ROOT/assets/images/07-query-cpu-model.png)

> [!NOTE]
> The **first** request after the pod starts warms up vLLM and can take ~30s; if it times out, just run
> it again. Steady-state responses take a few seconds. (The manifest pins `OMP_NUM_THREADS` to
> the CPU limit — without that, vLLM oversubscribes every host core, gets throttled to ~0.5 tok/s, and
> every reply trips the route's 30s timeout.)

### Verify

- The authenticated call returns HTTP 200 with generated text in `choices[0].text`.
- The **same** request with no `Authorization` header returns **HTTP 401**:

  ```bash
  curl -sk -o /dev/null -w "%{http_code}\n" $URL/v1/models
  ```

Now that you've called the model successfully, let's map exactly where this deployment sits on the access-control spectrum — and why that matters before you move to production.

## Exercise 3: Understand the access-control options

The way you deployed the model in Exercise 1 is one point on a spectrum. Access is controlled by two
independent settings on the `InferenceService` — **visibility** (internal vs. external route) and **token auth** (unauthenticated vs. RBAC-protected) — so you can mix them per model:

> [!NOTE]
> These two settings are orthogonal. You can expose a model externally without requiring a token, or keep an authenticated model internal-only. The combination you choose in Exercise 1 — external **and** token-authenticated — is the right default for any model you wouldn't want wide-open.

| Level | How | Reachable by |
|---|---|---|
| **Internal only** | Omit the `networking.kserve.io/visibility` label. Only the in-cluster headless Service exists. | Pods / in-cluster terminals (via `.status.address.url`) |
| **External, unauthenticated** | `networking.kserve.io/visibility: exposed` only. | **Anyone** who can reach cluster ingress — no credentials |
| **External + token auth** (what you deployed) | `visibility: exposed` **and** `security.opendatahub.io/enable-auth: "true"`. | Callers with a valid, RBAC-authorized ServiceAccount bearer token |
| **Governed (MaaS)** — [Module 5](module-05-maas-governance.md) | Republish as an `LLMInferenceService` behind the MaaS gateway. | Users with a self-service **API key**, subject to **rate limits** |

1. Inspect what the manifest created. KServe owns the external `Route` (you never write it yourself),
   and enabling auth injected a `kube-rbac-proxy` sidecar plus wired in the caller identity:

   ```bash
   # KServe-managed edge route + the external URL it points at
   oc get route -n rhoai-deploy -l inferenceservice-name=granite-33-2b
   oc get inferenceservice granite-33-2b -n rhoai-deploy -o jsonpath='{.status.url}{"\n"}'
   ```

   > [!NOTE]
   > The cluster's `data-science-gateway` fronts the RHOAI dashboard UI and OAuth login — it is
   > **not** an inference gateway. MaaS provisions its own `maas-default-gateway` for governed model
   > traffic.

1. Check the pod containers

   ```bash
   # The auth proxy runs alongside the vLLM container
   oc get pod -n rhoai-deploy -l serving.kserve.io/inferenceservice=granite-33-2b \
     -o jsonpath='{.items[0].spec.containers[*].name}{"\n"}'   # -> kserve-container kube-rbac-proxy ...
   ```

   > [!NOTE]
   > The proxy authorizes each request with a SubjectAccessReview for
   > `get inferenceservices/granite-33-2b`. That is why the caller needs the `Role`/`RoleBinding` — a token
   > alone (authenticated but unauthorized) returns **HTTP 403**, not 200. To expose the model **without**
   > auth instead, set `security.opendatahub.io/enable-auth` to `"false"` (or remove it); to make it
   > internal-only, drop the `visibility` label.

1. Check the ServiceAccount and RoleBinding

   ```bash
   # The identity + RBAC that make a token acceptable
   oc get sa granite-33-2b-caller -n rhoai-deploy
   oc get rolebinding granite-33-2b-caller-inference-get -n rhoai-deploy
   ```

   > [!WARNING]
   > Token auth protects the endpoint, but it is still **per-model, self-managed** security: you hand out
   > ServiceAccount tokens and there is no rate limiting or usage accounting. For shared or production
   > use you want **governed** access — self-service API keys, subscriptions, and token rate limits across
   > many models behind one gateway. That is exactly what [Module 5](module-05-maas-governance.md) adds
   > with Models-as-a-Service, and it is where external access should ultimately be centralised.

### Verify

- The route exists, the pod lists a `kube-rbac-proxy` container, and the `ServiceAccount` and
  `RoleBinding` are present — i.e. the model is externally reachable **and** token-protected.

## Exercise 4 (Optional): Inspect the vLLM runtime arguments

1. Inspect the `InferenceService` manifest:

   ```bash
   oc get inferenceservice granite-33-2b -n rhoai-deploy -o yaml | less
   ```

1. Inspect the `ServingRuntime` manifest:

   ```bash
   oc get servingruntime -n rhoai-deploy -o yaml | less
   ```

Notice the vLLM `args` (for example `--max-model-len`, `--dtype`) and how the CPU profile omits GPU
resource requests.

![vLLM CPU Runtime Args](../content/modules/ROOT/assets/images/08-vllm-cpu-runtime-args.png)

You can find upstream documentation for the available **vLLM engine arguments** [here](https://docs.vllm.ai/en/stable/configuration/engine_args/).

## Module summary

**What you accomplished:**

- Deployed `Granite-3.3-2B-Instruct` on vLLM CPU and confirmed the `InferenceService` reached `Ready`
- Sent an authenticated inference request to the OpenAI-compatible `/v1/completions` endpoint
- Inspected the full access-control spectrum from internal-only to token auth to governed MaaS

**Key takeaways:**

- KServe creates and manages the external `Route` — you configure it with annotations on the `InferenceService`, not a separate Route resource
- The `kube-rbac-proxy` sidecar enforces authorization per request via SubjectAccessReview — a valid token alone is not enough; the ServiceAccount needs the matching RBAC `Role`
- Token-per-model auth works for isolated deployments, but governed access (Module 5) is the right destination for shared or production endpoints

**Next steps:**

Token auth protects the endpoint but leaves rate limits and usage accounting to you. Continue to [Module 5](module-05-maas-governance.md) to layer on Models-as-a-Service: self-service API keys, per-subscription rate limits, and centralized telemetry across all your models.

## References

- Red Hat product documentation:
  - [Deploying models](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/deploying_models/index) (making inference requests)
  - [Managing and monitoring models](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/managing_and_monitoring_models/index)
  - [Configuring your model-serving platform](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/configuring_your_model-serving_platform/index) (vLLM ServingRuntime)
- Reference code:
  - [vllm-project/vllm](https://github.com/vllm-project/vllm)


---

[← Module 3: Model-Serving Platform](module-03-model-serving-platform.md) | [Index](README.md) | [Module 5: MaaS Governance →](module-05-maas-governance.md)
