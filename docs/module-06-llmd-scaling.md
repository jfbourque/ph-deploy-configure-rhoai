<!-- GENERATED from content/modules/ROOT/pages/module-06-llmd-scaling.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# Module 6: Scaling Distributed Inference (llm-d + KEDA)

Single-replica serving does not scale to real traffic. Red Hat OpenShift AI 3.5 runs distributed
inference with **llm-d**, and this module scales it automatically with the *Custom Metrics
Autoscaler* (KEDA) — adding replicas from an inference signal (queue depth) rather than generic
CPU/memory, and without requiring a GPU. The model is published through the **MaaS gateway** from
[Module 5](module-05-maas-governance.md), so the scaling traffic is governed and its token usage
lands in the same per-subscription telemetry — the autoscaler comes with observability for free.

> [!NOTE]
> **Two autoscalers, one goal.** On GPU clusters Red Hat OpenShift AI 3.5 offers the *Workload Variant
> Autoscaler (WVA)*, which scales llm-d from KV-cache and queue signals and internally creates a KEDA
> `ScaledObject` for you. This CPU-only workshop drives that same KEDA layer directly. WVA is covered
> as GPU reference in [Exercise 6 (Reference): Workload Variant Autoscaler on GPU](#exercise-6-reference-workload-variant-autoscaler-on-gpu).

## Learning objectives

By the end of this module you will be able to:

- Install the Custom Metrics Autoscaler (the llm-d serving operators come from Module 5)
- Deploy a model as an `LLMInferenceService` attached to the MaaS gateway
- Publish it through MaaS with a dedicated high-limit subscription for load testing
- Authorize KEDA to read inference metrics from user-workload monitoring
- Scale the deployment with a KEDA `ScaledObject` driven by vLLM queue depth
- Drive load through the MaaS gateway and observe a replica change, correlating it with the queue
  and KV-cache metrics — and the per-subscription token telemetry — that drove it
- Understand how the Workload Variant Autoscaler provides the same capability on GPU

## Prerequisites

- The model-serving platform is enabled ([Module 3](module-03-model-serving-platform.md))
- Models-as-a-Service enabled with the gateway running ([Module 5](module-05-maas-governance.md)) — this module's
  `LLMInferenceService` attaches to `maas-default-gateway` rather than a dedicated inference
  gateway, so its traffic is governed and metered like every other MaaS model
- User Workload Monitoring enabled, so vLLM metrics reach Thanos
  ([Module 5, Exercise 3](module-05-maas-governance.md)) — KEDA scales on those metrics

## Exercise 1: Install the Custom Metrics Autoscaler

The gateway-native serving operators this module's `LLMInferenceService` needs — *Leader Worker
Set* and **JobSet** — were installed in [Module 5](module-05-maas-governance.md). If you skipped
Module 5, apply them now with `oc apply -k manifests/05-maas/serving-operators` followed by
`oc apply -f manifests/05-maas/serving-operators/operator-config.yaml` (see Module 5, Exercise 4).

Here you add the **Custom Metrics Autoscaler** (KEDA). The manifest creates only a namespace,
operator group, and subscription.

1. Apply the subscription:

   ```bash
   oc apply -k manifests/06-llmd/operators
   ```

1. Wait for the operator CSV to reach `Succeeded`:

   ```bash
   oc wait csv -n openshift-keda \
     -l operators.coreos.com/openshift-custom-metrics-autoscaler-operator.openshift-keda= \
     --for=create --timeout=5m
   oc wait csv -n openshift-keda \
     -l operators.coreos.com/openshift-custom-metrics-autoscaler-operator.openshift-keda= \
     --for=jsonpath='{.status.phase}'=Succeeded --timeout=5m
   ```

1. Activate KEDA by creating the `KedaController` (its Custom Resource Definition (CRD) exists only after the CSV above is
   `Succeeded`, which is why it is applied separately from the subscription):

   ```bash
   oc apply -f manifests/06-llmd/operators/kedacontroller.yaml
   oc rollout status deploy/keda-operator -n openshift-keda --timeout=5m
   ```

### Verify

- The KEDA CSV reports `Succeeded` and the KEDA controller and metrics-apiserver pods are
  `Running`:

  ```bash
  oc get csv -n openshift-keda | grep -Ei 'custom-metrics'
  oc get pods -n openshift-keda
  ```

With KEDA running, let's deploy the model it will scale.

## Exercise 2: Deploy an LLMInferenceService

Deploy the CPU model as an `LLMInferenceService`, which brings up the llm-d Endpoint Picker (EPP)
and vLLM pods. The manifest carries `prometheus.io/scrape` annotations so user-workload monitoring
collects the queue-depth metric KEDA scales on.

The service's `router` attaches to the **existing** `maas-default-gateway` from Module 5
(`scheduler: {}` brings up the EPP and InferencePool, `route: {}` creates the HTTPRoute, and
`gateway.refs` binds it to that gateway) rather than standing up a dedicated `openshift-ai-inference`
gateway. This reuses one Envoy proxy — saving CPU on a single node — and puts the model under MaaS
governance, so you publish it with a subscription in Exercise 3 and its token usage flows into the
Module 5 telemetry.

Review the key fields of the `LLMInferenceService` before applying:

1. Inspect the manifest:

   ```bash
   cat manifests/06-llmd/service/llminferenceservice.yaml
   ```

   ```yaml
   apiVersion: serving.kserve.io/v1alpha1
   kind: LLMInferenceService
   metadata:
     name: granite-33-2b-llmd
   spec:
     model:
       uri: "oci://quay.io/.../granite-3.3-2b-instruct"  # <1>
       name: granite-33-2b-llmd                             # <2>
     # spec.replicas is intentionally OMITTED            <3>
     router:
       scheduler: {}                                    # <4>
       route: {}                                        # <5>
       gateway:
         refs:
           - name: maas-default-gateway                 # <6>
             namespace: openshift-ingress
     template:
       containers:
         - name: main
           args:
             - "--max-model-len=8192"                    # <7>
             - "--max-num-seqs=8"                        # <8>
           resources:
             limits:
               cpu: "4"
               memory: 12Gi                             # <9>
   ```
   - `<1>` OCI modelcar image containing the model weights — pulled at pod start.
   - `<2>` The model name vLLM serves at `/v1/completions` and `/v1/chat/completions`. This is deliberately different from the Module 5 model (`granite-33-2b`) so the two generate distinct `publishers/` aliases and their HTTPRoutes don't collide on the gateway.
   - `<3>` `replicas` is **not set** so KEDA (Exercise 4) can own the replica count. If set, the KServe controller overwrites KEDA's scaling on every reconcile.
   - `<4>` Deploys the llm-d Endpoint Picker (EPP) — the prefix-aware scheduler that routes requests to the optimal vLLM worker.
   - `<5>` Creates an HTTPRoute for the model on the gateway.
   - `<6>` Attaches to the existing MaaS gateway (Module 5) instead of creating a separate one.
   - `<7>` Caps the KV cache context length. Without this, vLLM allocates for the model's full 32K context and OOMs on CPU nodes.
   - `<8>` Limits concurrent sequences to 8 — makes requests queue sooner, giving KEDA a measurable `num_requests_waiting` signal to scale on.
   - `<9>` Memory is bounded by `--max-model-len` + KV cache size. 12Gi fits the 2B model.

1. Apply the `LLMInferenceService` and watch the pods come up:

   ```bash
   oc apply -k manifests/06-llmd/service -n rhoai-deploy
   oc get pods -n rhoai-deploy -w
   ```

   > [!TIP]
   > Using Qwen (see [Choosing the CPU model](module-04-vllm-serving.md#choosing-the-cpu-model))? Apply `manifests/06-llmd/service-qwen` here, then `manifests/06-llmd/maas-subscription-qwen` (Exercise 3) and `manifests/06-llmd/autoscaling-keda-qwen` (Exercise 4). The resources are named `qwen25-05b-llmd`, `qwen25-05b-llmd-demo` and `qwen25-05b-llmd-keda`.

   In the RHOAI dashboard, you can see the model deployed.

   ![LLM Inference Model Deployment](../content/modules/ROOT/assets/images/28-llmd-inference-model.png)

1. Note the Deployment name KServe created — the autoscaler targets it in Exercise 4
   (expected: `granite-33-2b-llmd-kserve`). Export it now so you have it ready:

   ```bash
   oc get deploy -n rhoai-deploy -l app.kubernetes.io/name=granite-33-2b-llmd,kserve.io/component=workload
   export DEPLOY_NAME=$(oc get deploy -n rhoai-deploy \
     -l app.kubernetes.io/name=granite-33-2b-llmd,kserve.io/component=workload \
     -o jsonpath='{.items[0].metadata.name}')
   echo "Target deployment: $DEPLOY_NAME"
   ```

   > [!NOTE]
   > **The `LLMInferenceService` deliberately omits `spec.replicas`** so the KEDA `ScaledObject` in
   > Exercise 4 can own the replica count. KServe's llm-d controller only yields the workload Deployment's
   > replica count to an external autoscaler when `spec.replicas` is unset; the apiserver then defaults the
   > Deployment to `1` on create, and KEDA scales from there. If you **set** `spec.replicas`, the controller
   > rewrites the count on every reconcile and fights KEDA — newly added pods go `Terminating` and the
   > count snaps back to your fixed value (queue depth builds but replicas never hold). *Do not add
   > `spec.replicas` to this manifest.* The GPU-only `spec.scaling.wva` form ([Exercise 6 (Reference): Workload Variant Autoscaler on GPU](#exercise-6-reference-workload-variant-autoscaler-on-gpu)) is the mutually-exclusive alternative.

### Verify

- The llm-d Endpoint Picker (EPP) pod and vLLM pod(s) are `Running`:

  ```bash
  oc get pods -n rhoai-deploy -l app.kubernetes.io/name=granite-33-2b-llmd
  ```

  ![LLM Inference EPP Pod](../content/modules/ROOT/assets/images/29-llmd-epp-pod.png)

- The `LLMInferenceService` reaches `Ready=True` — its HTTPRoute is accepted by
  `maas-default-gateway` (a `WaitingForGateway` status here means the router is not attached to a
  running gateway; confirm Module 5's gateway is `Programmed`):

  ```bash
  oc wait --for=condition=Ready llminferenceservice/granite-33-2b-llmd -n rhoai-deploy --timeout=15m
  oc get llminferenceservice granite-33-2b-llmd -n rhoai-deploy
  ```

The model is serving behind the gateway. Now let's publish it through MaaS so the load test traffic is governed and metered.

## Exercise 3: Publish the scaling model through MaaS

The model now serves behind the MaaS gateway, which **default-denies** — every request needs an API
key bound to a subscription, or it is rejected before it can reach the queue. Publish the model and
grant it a budget so the load test in Exercise 5 can build queue depth freely.

1. Apply the MaaS governance CRs for the llm-d model. The pattern mirrors Module 5 Exercise 5
   but with a deliberately high token limit:

   Review the manifests:

   ```bash
   ls manifests/06-llmd/maas-subscription/
   ```

   ```yaml
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSModelRef
   metadata:
     name: granite-33-2b-llmd
     namespace: rhoai-deploy                # <1>
   spec:
     modelRef:
       kind: LLMInferenceService            # <2>
       name: granite-33-2b-llmd
   ---
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSSubscription
   metadata:
     name: granite-33-2b-llmd-demo
     namespace: models-as-a-service         # <3>
   spec:
     owner:
       groups:
         - name: system:authenticated:oauth
     tokenMetadata:
       costCenter: na                        # <4>
       organizationId: na
     modelRefs:
       - name: granite-33-2b-llmd
         namespace: rhoai-deploy
         tokenRateLimits:
           - limit: 5000000
             window: 1m                      # <5>
   ```
   - `<1>` Same namespace as the `LLMInferenceService` — the `MaaSModelRef` has no namespace field in its `modelRef`, so it must be co-located.
   - `<2>` `kind: LLMInferenceService` — not `InferenceService`. The MaaS catalog resolves the model's gateway path from this.
   - `<3>` `models-as-a-service` — the only namespace `maas-api` reads subscriptions from.
   - `<4>` Placeholder `tokenMetadata` keeps the TelemetryPolicy CEL expressions valid so Limitador records `authorized_hits` (otherwise the Usage dashboard stays empty).
   - `<5>` 5 million tokens / minute — effectively unlimited for a small CPU model. Unlike Module 5's 100-token cap (which demonstrates rate limiting), this lets the load test build a request queue for KEDA to scale on without being throttled.

1. Apply the manifests:

   ```bash
   oc apply -k manifests/06-llmd/maas-subscription
   ```

   In the RHOAI dashboard, you can see the MaaS subscription created.

   ![LLM Inference MaaS Subscription](../content/modules/ROOT/assets/images/30-llmd-maas-subscription.png)

> [!NOTE]
> **Why a separate, high-limit subscription?** Module 5's `granite-33-2b-demo` subscription is capped at
> 100 tokens / 1 minute to **demonstrate** rate limiting (HTTP 429). That cap would throttle this load
> test before a request queue could form. `granite-33-2b-llmd-demo` grants an effectively unlimited
> budget (5,000,000 tokens / 1 minute) so the load generator builds `num_requests_waiting` for KEDA
> to scale on **without** being throttled — while Limitador still meters it, so the token telemetry
> stays populated. Module 5's rate-limit demo is left untouched.

### Verify

- All three MaaS custom resources are `Active`/`Ready`, and the model's gateway endpoint is
  published:

  ```bash
  oc get maasmodelref granite-33-2b-llmd -n rhoai-deploy
  # Query both kinds in one command with the type/name form; a bare
  # `oc get maassubscription NAME1 NAME2` would treat every argument as a MaaSSubscription name.
  oc get maassubscription/granite-33-2b-llmd-demo maasauthpolicy/granite-33-2b-llmd-auth -n models-as-a-service
  ```

With a high-limit subscription in place, let's wire KEDA to the queue-depth metric and set the scaling bounds.

## Exercise 4: Autoscale with KEDA

Grant KEDA read access to user-workload monitoring, then create a `ScaledObject` that scales the
vLLM Deployment on queue depth (`vllm:num_requests_waiting`) pulled from Thanos.

Review the `ScaledObject` — this is what tells KEDA **when** and **how far** to scale:

1. Inspect the manifest:

   ```bash
   cat manifests/06-llmd/autoscaling-keda/scaledobject.yaml
   ```

   ```yaml
   apiVersion: keda.sh/v1alpha1
   kind: ScaledObject
   metadata:
     name: granite-33-2b-llmd-keda
   spec:
     scaleTargetRef:
       kind: Deployment
       name: granite-33-2b-llmd-kserve              # <1>
     minReplicaCount: 1                           # <2>
     maxReplicaCount: 4                           # <3>
     pollingInterval: 15                          # <4>
     cooldownPeriod: 60                           # <5>
     triggers:
       - type: prometheus
         metadata:
           serverAddress: https://thanos-querier  # <6>
           query: >-
             sum(vllm:num_requests_waiting
             {namespace="rhoai-deploy"})           # <7>
           threshold: "5"                          # <8>
         authenticationRef:
           name: ai-inference-keda-thanos          # <9>
   ```
   - `<1>` The Deployment KServe creates for the `LLMInferenceService` (`<name>-kserve`).
   - `<2>` Never scale below 1 — keeps the model warm for instant response.
   - `<3>` Maximum 4 replicas (each needs up to 4 CPU + 12Gi — size the node accordingly).
   - `<4>` KEDA polls the metric every 15 seconds.
   - `<5>` After the metric drops below the threshold, KEDA waits 60s before scaling down — prevents flapping on bursty traffic.
   - `<6>` In-cluster Thanos querier (port 9091, role-based access control (RBAC) gated).
   - `<7>` Sum of `vllm:num_requests_waiting` across all vLLM pods in the namespace — this is the inference queue depth. Requests queue when `--max-num-seqs` (8) is saturated.
   - `<8>` Scale when the average queue depth per replica exceeds 5. With `--max-num-seqs=8` and concurrency 16, ~8 requests queue → `ceil(8/5) = 2` replicas.
   - `<9>` `ClusterTriggerAuthentication` that supplies a ServiceAccount token with `cluster-monitoring-view` RBAC — lets KEDA read from Thanos.

1. Apply the autoscaling resources:

   ```bash
   oc apply -k manifests/06-llmd/autoscaling-keda
   ```

This creates, in one apply:

- a `keda-metrics-reader` ServiceAccount (bound to `cluster-monitoring-view`) and a token Secret,
  in `openshift-keda`;
- a `ClusterTriggerAuthentication` (`ai-inference-keda-thanos`) that hands that token to KEDA; and
- a `ScaledObject` (`granite-33-2b-llmd-keda`) targeting the `granite-33-2b-llmd-kserve` Deployment,
  `minReplicaCount: 1`, `maxReplicaCount: 4`.

> [!NOTE]
> The `ScaledObject` targets `granite-33-2b-llmd-kserve`. If `$DEPLOY_NAME` from Exercise 2 differs, patch the manifest before applying: `sed -i "s/granite-33-2b-llmd-kserve/$DEPLOY_NAME/g" manifests/06-llmd/autoscaling-keda/scaledobject.yaml`

### Verify

- The `ScaledObject` reports `READY=True` and creates an underlying Horizontal Pod Autoscaler (HPA):

  ```bash
  oc get scaledobject -n rhoai-deploy
  oc get hpa -n rhoai-deploy
  ```

  ![LLM Inference KEDA ScaledObject](../content/modules/ROOT/assets/images/31-llmd-scaled-object.png)

  In the console, you can see the HPA created.

  ![KEDA Scale HPA](../content/modules/ROOT/assets/images/32-llmd-scale-hpa.png)

> [!NOTE]
> **Give the HPA a minute to populate.** The `ScaledObject` becomes `READY=True` almost immediately, but
> the HPA it creates first shows `TARGETS` as `<unknown>/5` and `REPLICAS 0` — KEDA's metrics adapter
> has not yet fetched the queue-depth metric from Thanos. Within ~30–60 seconds it reports a numeric
> target (`0/5` on an idle model) and applies `minReplicaCount`, so `REPLICAS` becomes `1`. A lingering
> `<unknown>` is normal during this warm-up; if it never resolves, confirm the
> `ClusterTriggerAuthentication` and user-workload monitoring from the previous steps. Wait for the
> target to become numeric before driving load:
>
> ```bash
> oc get hpa keda-hpa-granite-33-2b-llmd-keda -n rhoai-deploy -w
> ```

KEDA is watching the queue. Let's give it something to watch.

## Exercise 5: Drive load and observe scaling

Load goes through the MaaS gateway, so first mint an API key bound to the high-limit subscription
from Exercise 3, then discover the model's gateway path — the same flow as
[Module 5, Exercise 6](module-05-maas-governance.md), but selecting the `granite-33-2b-llmd` model.

1. Mint an API key and resolve the model's gateway path:

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
   export HOST="https://maas.${CLUSTER_DOMAIN}"
   export API_KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
     -H "Authorization: Bearer $(oc whoami -t)" \
     -H "Content-Type: application/json" \
     -d '{"name":"llmd-scale-key","expiresIn":"1h","subscription":"granite-33-2b-llmd-demo"}' | jq -r .key)
   # The gateway/maas-api may still be warming up, so the first /models call can return a transient
   # non-JSON body (jq errors with "Invalid numeric literal"). Retry until the llm-d model appears.
   # Use owned_by to pick the llm-d entry from the catalog.
   for attempt in $(seq 1 10); do
     MODEL_JSON=$(curl -sSk "${HOST}/maas-api/v1/models" -H "Authorization: Bearer ${API_KEY}")
     echo "$MODEL_JSON" | jq -e '[.data[]? | select(.owned_by | test("granite-33-2b-llmd"))][0]' >/dev/null 2>&1 && break
     echo "llm-d model not in catalog yet (attempt ${attempt}); retrying..."; sleep 3
   done
   # owned_by is "namespace/model-name"; the gateway path prefix is /namespace/model-name.
   # MODEL_NAME comes from the id field (publishers/.../models/<name>), which is the name
   # vLLM serves the model under.
   export MODEL_OWNED=$(echo "$MODEL_JSON" | jq -re '[.data[] | select(.owned_by | test("granite-33-2b-llmd"))][0].owned_by')
   export MODEL_NAME=$(echo "$MODEL_JSON" | jq -re '[.data[] | select(.owned_by | test("granite-33-2b-llmd"))][0].id' | sed 's|.*/||')
   export MODEL_PATH="/${MODEL_OWNED}"
   echo "Model: $MODEL_NAME  ->  ${HOST}${MODEL_PATH}"
   ```

   > [!NOTE]
   > **The first request after the model starts is slow — this is expected.** A freshly started (or
   > freshly scaled-up) vLLM replica has cold caches, so its **first** completion can take ~30 seconds and
   > may even hit the gateway's default 30s route timeout and return `504`/`500`. This is a one-time
   > warm-up, not a failure: once the engine is warm, completions return in ~2 seconds. If your first
   > call times out, simply run it again — subsequent requests (and the load loop below) are fast.

   > [!TIP]
   > Use **sustained** load, not a burst. A one-shot burst fires all requests at once and drains before the ~30s UWM scrape and 15s KEDA poll can observe the queue — so the metric never crosses the threshold and nothing scales. The generator below holds a fixed number of requests in flight for the full duration, keeping `num_requests_waiting` above the `ScaledObject` threshold long enough for KEDA to react. With concurrency `16` against `--max-num-seqs=8`, roughly 8 requests stay queued → the deployment scales to 2 replicas (`ceil(8 / threshold 5)`). Raise concurrency to `-c 32` to push toward `maxReplicaCount` (4).

1. Generate sustained concurrent load through the gateway. We run the load script with 32 workers for 300s. The script reads `HOST`, `MODEL_PATH`, `MODEL_NAME`, and `API_KEY` from the environment you exported above (standard-library Python, no `pip install`):

   ```bash
   python3 manifests/06-llmd/load/load-test.py -c 32 -d 300 > /tmp/llmd-load.log 2>&1 &
   ```

1. Watch the HPA drive the replica count. As `num_requests_waiting` crosses the threshold, the HPA's
   `TARGETS` climbs above `5` and `REPLICAS` rises (to `2` at `-c 16`), then settles back to
   `minReplicaCount` (`1`) after the load stops and the 60s cooldown elapses. Watch the HPA and the
   Deployment together (tail `/tmp/llmd-load.log` in another terminal for the generator's
   `ok`/`throttled`/`other` tally):

   ```bash
   oc get hpa keda-hpa-granite-33-2b-llmd-keda -n rhoai-deploy -w
   ```

   or watch the Deployment's replica count directly:

   ```bash
   oc get deploy granite-33-2b-llmd-kserve -n rhoai-deploy -w
   ```

   ![KEDA Scale HPA](../content/modules/ROOT/assets/images/32-llmd-scale-hpa.png)

1. Correlate the scale event with the metrics that drove it. In the OpenShift Container Platform console under
   **Observe -> Metrics** (https://console-openshift-console.apps.cluster.example.com/monitoring), overlay the queue depth and KV-cache utilization
   with the replica count over the same time window:

   ```promql
   kserve_vllm:num_requests_waiting
   ```

   ```promql
   kserve_vllm:kv_cache_usage_perc
   ```

   These are the same user-workload metrics KEDA reads from Thanos (enabled in
   [Module 5, Exercise 3](module-05-maas-governance.md)); the replica count rises after
   `num_requests_waiting` crosses the `ScaledObject` threshold.

1. Because the traffic ran through the MaaS gateway, the load also shows up in the per-subscription
   token telemetry from [Module 5, Exercise 8](module-05-maas-governance.md) — no extra wiring. Run
   this against the llm-d subscription (`limited_calls` stays 0 here, since the high limit is never
   exceeded):

   ```promql
   increase(authorized_hits{subscription="granite-33-2b-llmd-demo"}[5m])
   ```

   ![KEDA Number of Waiting Requests](../content/modules/ROOT/assets/images/33-llmd-num-wait-requests.png)

### Verify

- The replica count increases under load (up to `maxReplicaCount`) and scales back down once the
  queue drains. It may take 5-10 minutes for the replica count to decrease to one after the load is stopped.
- You can point to the `kserve_vllm:num_requests_waiting` threshold crossing that triggered the
  scale-up.
- `authorized_hits{subscription="granite-33-2b-llmd-demo"}` is non-zero — the scaling traffic was
  governed and metered by MaaS, and the llm-d model now appears in the Module 5 telemetry panels.

## Exercise 6 (Reference): Workload Variant Autoscaler on GPU

> [!NOTE]
> **This exercise is reference-only — it cannot be run on this CPU-only cluster.** The `VariantAutoscaling` CRD is not registered here (`spec.components.wva` is absent from this cluster's `DataScienceCluster`). Read it as guidance for GPU-enabled environments; Exercises 1–5 above are the hands-on path.

On a GPU-enabled Red Hat OpenShift AI 3.5 cluster, the **Workload Variant Autoscaler (WVA)** is the
recommended way to scale llm-d. It reads KV-cache utilization and queue depth and creates a KEDA
`ScaledObject` for you — the same engine you drove directly in Exercises 3–4.

WVA is **not runnable on this CPU build**: the `DataScienceCluster` here has no `spec.components.wva`
field, so the `VariantAutoscaling` CRD is never registered, and WVA targets accelerated hardware.
The manifests are kept as GPU guidance:

- `manifests/06-llmd/autoscaling/dsc-wva-patch.yaml` — enables WVA in the `DataScienceCluster`
  (`spec.components.wva.managementState: Managed`).
- `manifests/06-llmd/autoscaling/variantautoscaling.yaml` — a `VariantAutoscaling` CR, and (in
  comments) the preferred `LLMInferenceService.spec.scaling.wva.keda` form with a GPU
  `vllm-cuda-rhel9` image and an accelerator label.

On such a cluster the flow would be: enable WVA in the DSC → deploy the `LLMInferenceService` with
`spec.scaling.wva` (or apply a `VariantAutoscaling` CR) → WVA creates the `ScaledObject`
automatically. No `ScaledObject`, RBAC, or `ClusterTriggerAuthentication` are authored by hand.

## Module summary

**What you accomplished:**

- Installed the Custom Metrics Autoscaler (KEDA) and deployed `Granite-3.3-2B-Instruct` as an `LLMInferenceService` attached to `maas-default-gateway`
- Published the model through MaaS with a high-limit subscription and authorized KEDA to read queue-depth metrics from user-workload monitoring
- Drove sustained concurrent load through the gateway, watched replicas scale, and correlated the scale event with vLLM queue-depth and per-subscription token telemetry

**Key takeaways:**

- KEDA scales on inference signals (queue depth) rather than generic CPU/memory — `spec.replicas` must be **unset** in the `LLMInferenceService` or the llm-d controller fights KEDA and replicas never hold
- Sustained load is required: a one-shot burst drains before the ~30s UWM scrape and 15s KEDA poll can observe the queue — nothing scales
- Publishing the scaling model through MaaS gives autoscaling and governance together — the load test traffic lands in the same per-subscription telemetry built in Module 5

**Next steps:**

Proceed to [Conclusion](07-conclusion.md) for a recap of the full platform you've built, and [Cleanup](08-cleanup.md) to tear it down when you're done.

## References

- Red Hat product documentation:
  - [Deploy models using Distributed Inference with llm-d](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/deploy_models_using_distributed_inference_with_llm-d/index) (Chapter 7 — autoscaling)
  - [OpenShift Container Platform 4.22 — AI workloads](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/ai_workloads/index) (Leader Worker Set)
  - [Custom Metrics Autoscaler Operator](https://docs.redhat.com/en/documentation/red_hat_openshift_container_platform/4.22/html/nodes/automatically-scaling-pods-with-the-custom-metrics-autoscaler-operator)
- Reference code:
  - [llm-d/llm-d](https://github.com/llm-d/llm-d) (workload-autoscaling guide)


---

[← Module 5a: External Models](module-05a-external-models.md) | [Index](README.md) | [Module 7: LiteLLM Gateway (Optional) →](module-07-litellm-gateway.md)
