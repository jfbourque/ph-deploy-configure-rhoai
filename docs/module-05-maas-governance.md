<!-- GENERATED from content/modules/ROOT/pages/module-05-maas-governance.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# Module 5: Governing Access with Models-as-a-Service (MaaS)

Serving a model is not enough for shared environments — access must be governed. Models-as-a-Service adds a
subscription and rate-limit layer over model serving, backed by an API gateway
(Red Hat Connectivity Link / Kuadrant) and a PostgreSQL-backed API-key store.

## Learning objectives

By the end of this module you will be able to:

- Enable Models-as-a-Service in the `DataScienceCluster` and dashboard
- Provision the MaaS PostgreSQL database and `maas-db-config` secret
- Install Red Hat Connectivity Link, register Kuadrant, and bootstrap the gateway
- Install the gateway-native serving operators (Leader Worker Set, JobSet) and deploy a model as an
  `LLMInferenceService` attached to the MaaS gateway
- Publish and govern it with `MaaSModelRef`, `MaaSSubscription`, and `MaaSAuthPolicy` custom resources
- Mint an API key, call the model through the gateway, and demonstrate token rate limiting (HTTP 429)
- Enable User Workload Monitoring so served-model metrics reach the dashboard, then view vLLM engine
  metrics and MaaS per-subscription token telemetry

## Prerequisites

- [Module 4](module-04-vllm-serving.md) complete (KServe single-model serving working)
- Cluster-admin to enable Models-as-a-Service in the `DataScienceCluster`; Red Hat Connectivity Link and cert-manager installable

## Exercise 1: Provision PostgreSQL and secrets

The MaaS API needs its database **before** it is enabled, or `maas-api` will crash-loop.

1. Create the database credentials and connection secret:

   ```bash
   POSTGRES_PASSWORD=$(openssl rand -base64 16 | tr -d '=+/')
   # The Red Hat rhel9/postgresql-15 image reads POSTGRESQL_* env vars (not POSTGRES_*)
   # to create the user, password, and database on first start.
   oc create secret generic postgres-creds -n redhat-ods-applications \
     --from-literal=POSTGRESQL_USER=maas \
     --from-literal=POSTGRESQL_PASSWORD="${POSTGRES_PASSWORD}" \
     --from-literal=POSTGRESQL_DATABASE=maas
   oc create secret generic maas-db-config -n redhat-ods-applications \
     --from-literal=DB_CONNECTION_URL="postgresql://maas:${POSTGRES_PASSWORD}@postgres:5432/maas?sslmode=disable"
   ```

1. Deploy PostgreSQL:

   ```bash
   oc apply -k manifests/05-maas/postgres -n redhat-ods-applications
   oc rollout status deploy/postgres -n redhat-ods-applications
   ```

### Verify

- The `postgres` deployment is `Available` and both secrets exist in `redhat-ods-applications`.

With the database running, let's install the API gateway layer that MaaS uses to enforce subscriptions.

![MaaS PostgreSQL Deployment](../content/modules/ROOT/assets/images/09-maas-postgres-deployment.png)

## Exercise 2: Install Red Hat Connectivity Link and bootstrap the gateway

The order matters here. The Kuadrant custom resource and the gateway both depend on
resources that do not exist until the operators have finished installing, so each step
below waits for its prerequisite before moving on.

1. Install the Red Hat Connectivity Link and cert-manager operators (subscriptions only). The RHCL subscription
   includes a timeout tuning for Authorino's ext_authz service:

1. Inspect the Red Hat Connectivity Link subscription manifest:

   ```bash
   cat manifests/05-maas/connectivity-link/connectivity-link-subscription.yaml
   ```

   ```yaml
   apiVersion: operators.coreos.com/v1alpha1
   kind: Subscription
   metadata:
     name: rhcl-operator
     namespace: openshift-operators
   spec:
     channel: stable
     name: rhcl-operator
     source: redhat-operators
     sourceNamespace: openshift-marketplace
     config:
       env:
         - name: AUTH_SERVICE_TIMEOUT    # <1>
           value: "10s"
   ```
   - `<1>` Increases the Authorino ext_authz timeout from the default (200ms) to 10s. Under load the default timeout is too tight — Authorino can't validate the API key in time, and the gateway returns an intermittent HTTP 500 instead of retrying.

   ```bash
   oc apply -k manifests/05-maas/connectivity-link
   ```

1. Wait for both operator CSVs to reach `Succeeded` — the Kuadrant CRD is not registered
   until the Red Hat Connectivity Link operator install completes:

   ```bash
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/rhcl-operator -n openshift-operators --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription rhcl-operator -n openshift-operators -o jsonpath='{.status.currentCSV}') \
     -n openshift-operators --timeout=5m
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/openshift-cert-manager-operator -n cert-manager-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription openshift-cert-manager-operator -n cert-manager-operator -o jsonpath='{.status.currentCSV}') \
     -n cert-manager-operator --timeout=5m
   ```

   In the OpenShift console, you can see the operators installed.

   ![RHCL Operator](../content/modules/ROOT/assets/images/10-rhcl-operator.png)

1. Register Kuadrant now that its CRD exists. The `Kuadrant` CR bootstraps Authorino
   (authentication) and Limitador (rate limiting) in the `kuadrant-system` namespace:

1. Inspect the Kuadrant manifest:

   ```bash
   cat manifests/05-maas/connectivity-link/kuadrant.yaml
   ```

   ```yaml
   apiVersion: kuadrant.io/v1beta1
   kind: Kuadrant
   metadata:
     name: kuadrant
     namespace: kuadrant-system
   spec:
     observability:
       enable: true   # <1>
   ```
   - `<1>` Creates ServiceMonitors/PodMonitors that scrape Limitador and Authorino metrics into the data-science MonitoringStack. Without this, the **Usage** tab in the Observability dashboard has no token consumption data.

   ```bash
   oc apply -f manifests/05-maas/connectivity-link/kuadrant.yaml
   oc wait --for=condition=Ready kuadrant/kuadrant -n kuadrant-system --timeout=5m
   ```

1. Let Authorino trust the cluster service CA — without this, Authorino cannot verify the
   `maas-api` TLS certificate and every API key request returns a gateway 500 error.

   > [!WARNING]
   > This step adds trusted CA material only. Do **not** enable Authorino's `listener` or `oidcServer` TLS and do **not** set `mtls.authorino: true` on the Kuadrant CR — the `kuadrant-system` namespace has no Istio sidecars, so the Kuadrant `ext_authz` filter speaks plaintext gRPC on `:50051`. Enabling either form of TLS makes the gateway unable to reach Authorino and turns every request into a `500`.

   ```bash
   oc apply -f manifests/05-maas/connectivity-link/authorino-service-ca-trust.yaml
   # Give the service-ca / network operators a moment to populate the ConfigMaps, then mount them.
   oc wait --for=jsonpath='{.data.service-ca\.crt}' configmap/authorino-service-ca \
     -n kuadrant-system --timeout=2m
   oc patch authorino authorino -n kuadrant-system --type=merge -p '{"spec":{"volumes":{"items":[{"name":"ca-trust","mountPath":"/etc/pki/tls/certs","configMaps":["authorino-trusted-ca-bundle","authorino-service-ca"]}]}}}'
   oc rollout status deploy/authorino -n kuadrant-system --timeout=5m
   ```

1. Create the MaaS gateway. The manifests carry a `${CLUSTER_DOMAIN}` placeholder, so they are
   built with `oc kustomize` and rendered through `envsubst` before applying — the gateway name,
   namespace, and `GatewayClass` are fixed values the MaaS controller expects and must not be changed.

   There are two modes; pick the one that matches your cluster:

   **ClusterIP + Route (default — RHDP, bare-metal, on-prem, disconnected).** These clusters have no
   LoadBalancer provider, so the gateway `Service` is created as `ClusterIP` and exposed by an OpenShift
   `Route` that re-encrypts to it (the same pattern the built-in `data-science-gateway` uses):

   > [!IMPORTANT]
   > Using a `ClusterIP` service type with the Gateway API is not currently a supported configuration.
   > A support exception is required — see
   > [RFE-9734](https://redhat.atlassian.net/browse/RFE-9734) for status and to track when this
   > becomes fully supported.

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')
   oc kustomize manifests/05-maas/gateway/clusterip | envsubst '${CLUSTER_DOMAIN}' | oc apply -f -
   # On clusters without a LoadBalancer provider, the gateway Service is type LoadBalancer
   # but stays <pending> externally. Manually set the service status with the Route hostname
   # so the gateway reports the external URL and the maas-api can discover it.
   SVC=$(oc get svc -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].metadata.name}')
   oc patch svc "${SVC}" -n openshift-ingress --subresource=status --type=merge \
     -p "{\"status\":{\"loadBalancer\":{\"ingress\":[{\"hostname\":\"maas.${CLUSTER_DOMAIN}\"}]}}}"
   oc wait --for=condition=Programmed gateway/maas-default-gateway \
     -n openshift-ingress --timeout=5m
   # The maas-ui pod caches the gateway URL at startup. Restart it so it
   # re-discovers the gateway through the new Route.
   oc rollout restart deploy/maas-ui -n redhat-ods-applications
   oc rollout status deploy/maas-ui -n redhat-ods-applications --timeout=60s
   ```

   Patch `maas-ui` so the pod reaches the gateway's external hostname. On this cluster the pod
   network cannot route to the external ingress VIP — patch the deployment with a `hostAliases` entry
   so the pod resolves the gateway hostname directly to the gateway service:

   ```bash
   GW_IP=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].spec.clusterIP}')
   GW_HOST=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')

   oc patch deploy maas-ui -n redhat-ods-applications --type=json \
     -p "[{\"op\":\"add\",\"path\":\"/spec/template/spec/hostAliases\",\"value\":[{\"ip\":\"${GW_IP}\",\"hostnames\":[\"${GW_HOST}\"]}]}]"

   oc rollout status deploy/maas-ui -n redhat-ods-applications --timeout=60s
   ```

   > [!NOTE]
   > This step is specific to this lab environment where the pod network cannot route to the cluster's external ingress VIP. In production the `maas-ui` pod would resolve the gateway hostname normally.

   **LoadBalancer (cloud — AWS/ROSA/OSD, or on-prem with MetalLB). DO NOT USE THIS IN THIS LAB** Only use this if your cluster has a
   LoadBalancer provider; otherwise the gateway `Service` stays `<pending>` and the gateway never reaches
   `Programmed=True`:

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')
   oc kustomize manifests/05-maas/gateway/loadbalancer | envsubst '${CLUSTER_DOMAIN}' | oc apply -f -
   oc wait --for=condition=Programmed gateway/maas-default-gateway \
     -n openshift-ingress --timeout=5m
   ```

### Verify

- Both operator CSVs report `Succeeded`, `kuadrant/kuadrant` is `Ready`, and
  `gateway/maas-default-gateway` in `openshift-ingress` reports `Programmed=True`.
- In ClusterIP mode, the gateway route is `Admitted` and the `maas-gw-service-tls` secret has been
  provisioned by the service-ca operator:

  ```bash
  oc get route maas-gateway-route -n openshift-ingress
  ```

> [!TIP]
> The `maas-default-gateway` is now your single entry point for all governed model traffic. Every model published through MaaS shares this gateway, which enforces API-key authentication, subscription rate limits, and telemetry at the network layer — before a request reaches vLLM.

With the gateway programmed, let's prepare the observability stack and then enable MaaS itself.

> [!TIP]
> **Enable the Connectivity Link console plugin (optional, handy for debugging).** Red Hat Connectivity Link ships a
> `kuadrant-console-plugin` `ConsolePlugin` that is **present but not enabled** after install. Enabling
> it adds a **Connectivity Link** section to the OpenShift Container Platform console with an Overview dashboard — gateway
> health, per-gateway traffic analysis, policies, `HTTPRoutes`, and API keys — which makes it much
> easier to see why a gateway is `Unknown`/unhealthy or a policy is not `Enforced` later in this
> module.
>
> Enable it in the console: *Administration -> Cluster Settings -> Configuration -> Console
> (operator.openshift.io) -> Console plugins*, then set `kuadrant-console-plugin` to **Enabled**. Or
> from the CLI (appends to the existing plugin list):
>
> ```bash
> oc patch console.operator.openshift.io cluster --type=json \
>   -p '[{"op":"add","path":"/spec/plugins/-","value":"kuadrant-console-plugin"}]'
> ```
>
> The console reloads after a few seconds; you may need to login again;
> the **Connectivity Link** and **Connectivity Link API Catalog** menus then appear in the left nav.

![RHCL Dashboard](../content/modules/ROOT/assets/images/11-rhcl-dashboard.png)

## Exercise 3a: Enable User Workload Monitoring

RHOAI creates `ServiceMonitor` / `PodMonitor` resources next to each served model. User Workload Monitoring (UWM) scrapes them and federates the metrics into the cluster Thanos Querier that the dashboard reads. Enable it now, before any model is serving, so the stack is ready when you need it.

> [!NOTE]
> Without UWM, the **Observe & monitor** dashboard renders but every model panel stays empty. The Module 6 KEDA autoscaler also reads from UWM — so this is a prerequisite for autoscaling, not just observability.

1. Enable UWM:

   ```bash
   oc apply -k manifests/05-maas/uwm
   ```

1. Wait for the user-workload monitoring stack to come up:

   ```bash
   until oc get statefulset prometheus-user-workload -n openshift-user-workload-monitoring >/dev/null 2>&1; do
     echo "waiting for the user-workload monitoring stack to be created..."; sleep 5
   done
   oc rollout status statefulset/prometheus-user-workload -n openshift-user-workload-monitoring --timeout=5m
   ```

### Verify

- The `prometheus-user-workload` StatefulSet is `Ready` in `openshift-user-workload-monitoring`:

  ```bash
  oc get statefulset prometheus-user-workload -n openshift-user-workload-monitoring
  ```

Now that metrics will flow, let's install the serving-path and observability operators that MaaS depends on.

## Exercise 3b: Install serving-path and observability operators

> [!IMPORTANT]
> Install the serving-path operators **before** enabling MaaS in the `DataScienceCluster`. Enabling MaaS while Leader Worker Set or JobSet are missing causes the DSC to report a `LeaderWorkerSet not installed` warning and the `maas-controller` will not start cleanly.

1. Install **Leader Worker Set** and **JobSet** — the serving-path operators the `LLMInferenceService`
   depends on. (These are also the llm-d prerequisites reused in [Module 6](module-06-llmd-scaling.md).):

   ```bash
   oc apply -k manifests/05-maas/serving-operators
   ```

1. Wait for both operator CSVs to reach `Succeeded`:

   ```bash
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/leader-worker-set -n openshift-lws-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription leader-worker-set -n openshift-lws-operator -o jsonpath='{.status.currentCSV}') \
     -n openshift-lws-operator --timeout=5m
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/job-set -n openshift-jobset-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription job-set -n openshift-jobset-operator -o jsonpath='{.status.currentCSV}') \
     -n openshift-jobset-operator --timeout=5m
   ```

1. Activate both operators by creating their singleton `cluster` CRs. Their CRDs are not registered until the CSVs above report `Succeeded`, which is why this step is separate from the subscriptions:

   ```bash
   oc apply -f manifests/05-maas/serving-operators/operator-config.yaml
   ```

1. Install the observability backend operators — **Cluster Observability Operator** (COO) and
   **Red Hat build of OpenTelemetry**. These provide the Perses / `MonitoringStack` backend behind
   the dashboard's **Observe & monitor -> Dashboard** tab; without them the tab loads but reports
   **Service Unavailable**:

   ```bash
   oc apply -k manifests/05-maas/observability-operators
   ```

1. Wait for both operator CSVs to reach `Succeeded`, then wait for the RHOAI operator to build the `MonitoringStack`:

   ```bash
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/cluster-observability-operator -n openshift-cluster-observability-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription cluster-observability-operator -n openshift-cluster-observability-operator -o jsonpath='{.status.currentCSV}') \
     -n openshift-cluster-observability-operator --timeout=5m
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/opentelemetry-product -n openshift-opentelemetry-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription opentelemetry-product -n openshift-opentelemetry-operator -o jsonpath='{.status.currentCSV}') \
     -n openshift-opentelemetry-operator --timeout=5m
   until oc get configmap prometheus-web-tls-ca -n redhat-ods-monitoring >/dev/null 2>&1; do
     echo "waiting for the RHOAI operator to build the MonitoringStack..."; sleep 10
   done
   ```

### Verify

- LWS and JobSet CSVs report `Succeeded`:

  ```bash
  oc get csv -n openshift-lws-operator
  oc get csv -n openshift-jobset-operator
  ```
- The `data-science-monitoringstack` is `Available` and Prometheus is running:

  ```bash
  oc get monitoringstack data-science-monitoringstack -n redhat-ods-monitoring
  oc get pod -l app.kubernetes.io/name=prometheus -n redhat-ods-monitoring
  ```

With the observability stack healthy, let's enable MaaS in the platform and surface it in the dashboard.

## Exercise 3c: Enable MaaS in the DSC and dashboard

1. Enable MaaS in the `DataScienceCluster` and the dashboard. The DSC patch flips on the
   MaaS subsystem that was intentionally left `Removed` at install time:

1. Inspect the DSC MaaS patch manifest:

   ```bash
   cat manifests/05-maas/enable/dsc-maas-patch-35.yaml
   ```

   ```yaml
   # dsc-maas-patch-35.yaml (3.5)
   spec:
     components:
       aigateway:
         managementState: Managed         # <1>
         modelsAsAService:
           managementState: Managed       # <2>
   ```
   - `<1>` AI Gateway component — manages the gateway infrastructure (Envoy, IPP, routing).
   - `<2>` MaaS subsystem — deploys the MaaS controller, `maas-api`, and subscription/auth machinery. It was `Removed` in Module 1 because enabling it before RHCL and the gateway exist blocks the DSC with `AIGatewayReady=False`.

   ```bash
   oc patch datasciencecluster default-dsc --type merge \
     --patch-file manifests/05-maas/enable/dsc-maas-patch-35.yaml
   oc patch datasciencecluster default-dsc --type merge \
     --patch-file manifests/05-maas/enable/dsc-genai-patch.yaml
   oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type merge \
     --patch-file manifests/05-maas/enable/dashboard-maas-patch.yaml
   oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type merge \
     --patch-file manifests/05-maas/enable/dashboard-genai-patch.yaml
   ```

   This enables `aigateway.modelsAsAService` in the DSC and turns on `modelAsService`,
   `observabilityDashboard`, and `genAiStudio` dashboard feature flags. The Gen AI Studio
   features (including **AI asset endpoints**) are part of the core MaaS workflow in
   RHOAI 3.5.

1. Restart the dashboard to pick up the new feature flags. The dashboard pods started before MaaS was enabled, so without this the **Models as a Service** view and the **Observe & monitor** nav do not appear:

   ```bash
   oc rollout restart deploy/rhods-dashboard -n redhat-ods-applications
   oc rollout status deploy/rhods-dashboard -n redhat-ods-applications --timeout=3m
   ```
1. On ClusterIP clusters, restart the `maas-ui` pod so it re-discovers the gateway URL now
   that the gateway and MaaS are both active. Without this restart the **API keys** page shows
   "maas-api is not available":

   ```bash
   oc rollout restart deploy/maas-ui -n redhat-ods-applications
   oc rollout status deploy/maas-ui -n redhat-ods-applications --timeout=2m
   ```

1. Re-apply the `hostAliases` patch so the `maas-ui` pod can reach the gateway hostname
   (the restart above resets the deployment spec):

   ```bash
   GW_IP=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].spec.clusterIP}')
   GW_HOST=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')

   oc patch deploy maas-ui -n redhat-ods-applications --type=json \
     -p "[{\"op\":\"add\",\"path\":\"/spec/template/spec/hostAliases\",\"value\":[{\"ip\":\"${GW_IP}\",\"hostnames\":[\"${GW_HOST}\"]}]}]"

   oc rollout status deploy/maas-ui -n redhat-ods-applications --timeout=60s
   ```

   > [!NOTE]
   > This step is specific to this lab environment where the pod network cannot route to the cluster's external ingress VIP. In production the `maas-ui` pod would resolve the gateway hostname normally.

1. Create the default MaaS tenant if the cluster does not have one yet. Models-as-a-Service needs an `AITenant`:
   from it, the controller creates the `models-as-a-service` namespace (where subscriptions live),
   the `default-tenant` configuration, and the tenant's API service. Until it exists, the DSC reports
   `default AITenant not yet created`:

   ```bash
   oc get aitenant -A
   # Only if the command above returns nothing:
   oc apply -k manifests/05-maas/tenant
   oc wait --for=condition=ModelsAsAServiceReady datasciencecluster/default-dsc --timeout=10m
   ```

### Verify

- Monitoring is ready — `default-monitoring` reports `True`, and the `data-science-monitoringstack`
  is `Available` with its Prometheus pod `3/3 Running`:

  ```bash
  oc get monitoring default-monitoring -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
  oc get monitoringstack data-science-monitoringstack -n redhat-ods-monitoring
  ```
- After a browser refresh, the RHOAI dashboard shows the **Models as a Service** view (AI
  asset endpoints, API keys) and an **Observe & monitor -> Dashboard** nav item.
- On the **Observe & monitor -> Dashboard**, the **Cluster** tab renders live data. The **Usage** tab
  should also render (no `No datasource found` errors) thanks to the `PersesGlobalDatasource`
  created in Exercise 3b.
- The Settings menu no longer contains MaaS items directly. Subscriptions and auth policies
  are managed through the standalone MaaS UI. Deployed models appear in *Gen AI studio -> AI
  asset endpoints* after Exercise 4-5.

With the MaaS backend active and the dashboard refreshed, let's deploy a model under governed access.

![MaaS Observability Dashboard](../content/modules/ROOT/assets/images/12-maas-observability-dashboard.png)

## Exercise 4: Deploy the model as an LLMInferenceService

> [!NOTE]
> An `LLMInferenceService` is MaaS's gateway-native serving object — a superset of the `InferenceService` you used in Module 4. The key difference: it registers directly with `maas-default-gateway`, so every request flows through rate-limit enforcement before reaching vLLM. The `MaaSModelRef` CR only accepts an `LLMInferenceService` or an `ExternalModel`; the plain `InferenceService` from Module 4 remains serving under its own token-auth route and is unchanged.

Publish `Granite-3.3-2B-Instruct` in `LLMInferenceService` form, wired to the MaaS gateway.

1. Deploy the model as an `LLMInferenceService` wired to the MaaS gateway:

   ```bash
   oc apply -k manifests/05-maas/model -n rhoai-deploy
   oc wait --for=condition=Ready llminferenceservice/granite-33-2b-maas -n rhoai-deploy --timeout=15m
   ```

   > [!TIP]
   > Using Qwen (see [Choosing the CPU model](module-04-vllm-serving.md#choosing-the-cpu-model))? Apply `manifests/05-maas/model-qwen` and, in Exercise 5, `manifests/05-maas/subscription-qwen`. The resources are named `qwen25-05b-maas` and `qwen25-05b-demo`.

### Verify

- The `LLMInferenceService` reports `Ready=True`; the model loads from the OCI modelcar
  (`oci://quay.io/redhat-ai-services/modelcar-catalog:granite-3.3-2b-instruct`) on the supported CPU
  vLLM image and attaches its route to `maas-default-gateway`:

  ```bash
  oc get llminferenceservice granite-33-2b-maas -n rhoai-deploy
  ```

> [!NOTE]
> **Acknowledge the kserve upgrade gate (z-stream updates only). YOU DO NOT NEED DO THIS IN THIS LAB.** When a z-stream update is available
> (e.g. 3.5.0 → 3.5.1), the operator's upgrade-gate mechanism detects `LLMInferenceService` workloads
> and checks whether Authorino has application-level TLS enabled on its gRPC listener. In the Kuadrant
> architecture, the `kuadrant-system` namespace has no Istio sidecars and Authorino's listener TLS is
> intentionally disabled — the Kuadrant `ext_authz` EnvoyFilter connects to Authorino over plaintext
> gRPC. The gate writes `Authorino TLS readiness blocking llm-d workloads` into the `ack-3.5-kserve`
> key and the DSC reports `AdminAckRequired`, blocking all component reconciliation. If you see this,
> acknowledge the gate:
>
> ```bash
> oc patch configmap odh-upgrade-acks -n redhat-ods-operator --type=merge \
>   -p '{"data":{"ack-3.5-kserve":"true"}}'
> ```
>
> This is safe: MaaS API-key authentication and rate limiting are enforced by the Kuadrant
> `AuthPolicy` / `TokenRateLimitPolicy` pipeline, not by the `odh-model-controller` EnvoyFilter the
> gate checks for.

The model is serving through the gateway. We can see the deployed model in the RHOAI dashboard.

![Serving CPU Model as a Service](../content/modules/ROOT/assets/images/13-serving-cpu-model-maas.png)

Now let's wire up the governance layer: subscription, auth policy, and telemetry.

## Exercise 5: Publish and govern the model

Publish the `LLMInferenceService` through MaaS and govern it with a subscription and a token rate
limit.

1. Apply the governance CRs. Three resources work together to publish the model through the
   gateway with authentication and rate limiting:

1. Review the governance CR manifests:

   ```bash
   ls manifests/05-maas/subscription/
   ```

   ```yaml
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSModelRef                      # <1>
   metadata:
     name: granite-33-2b-maas
     namespace: rhoai-deploy             # <2>
   spec:
     modelRef:
       kind: LLMInferenceService
       name: granite-33-2b-maas
   ---
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSSubscription                  # <3>
   metadata:
     name: granite-33-2b-demo
     namespace: models-as-a-service        # <4>
   spec:
     owner:
       groups:
         - name: system:authenticated:oauth  # <5>
     tokenMetadata:
       costCenter: na                       # <6>
       organizationId: na
     modelRefs:
       - name: granite-33-2b-maas
         namespace: rhoai-deploy
         tokenRateLimits:
           - limit: 100
             window: 1m                     # <7>
   ---
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSAuthPolicy                    # <8>
   metadata:
     name: granite-33-2b-auth
     namespace: models-as-a-service
   spec:
     subjects:
       groups:
         - name: system:authenticated:oauth
     modelRefs:
       - name: granite-33-2b-maas
         namespace: rhoai-deploy
   ```
   - `<1>` Publishes the model through MaaS — makes it appear in `/maas-api/v1/models`.
   - `<2>` Must live in the **same namespace** as the `LLMInferenceService` it references.
   - `<3>` Grants a token budget and rate limit to callers.
   - `<4>` Must live in `models-as-a-service` — the only namespace `maas-api` reads subscriptions from. A subscription in any other namespace is silently ignored.
   - `<5>` `system:authenticated:oauth` — the group OpenShift OAuth users present. Plain `system:authenticated` never matches the generated AuthPolicy and every call gets 403.
   - `<6>` Placeholder values for `tokenMetadata`. RHCL 1.4.2 evaluates CEL label expressions strictly: without these, Limitador never records `authorized_hits` and the Usage dashboard token panels stay empty.
   - `<7>` 100 tokens per minute — intentionally low to demonstrate rate limiting (HTTP 429) in Exercise 7.
   - `<8>` Binds API-key authentication (Authorino) to the published model. Subjects must match the subscription's `owner.groups`.

   ```bash
   oc apply -k manifests/05-maas/subscription
   ```

   > [!NOTE]
   > Each manifest pins its own namespace, so the command has **no** `-n` flag. The `MaaSModelRef` lands
   > in the workshop project (`rhoai-deploy`, where the `LLMInferenceService` lives), while the
   > `MaaSSubscription` and `MaaSAuthPolicy` land in `models-as-a-service` — the only namespace
   > `maas-api` reads subscriptions from (its `MAAS_SUBSCRIPTION_NAMESPACE`).

   We can see the subscription and auth policy in the RHOAI dashboard.

   ![MaaS Subscription and MaaS Model](../content/modules/ROOT/assets/images/14-maas-subscription-maas-model.png)

1. Wire up per-subscription telemetry so gateway token usage is broken out by subscription. Both
   CRs target `maas-default-gateway` and build on the `MaaSAuthPolicy` you just created, so they are
   applied after governance. You **view** these metrics in Exercise 8, after generating traffic:

1. Review the telemetry manifests:

   ```bash
   ls manifests/05-maas/telemetry/
   ```

   ```yaml
   apiVersion: extensions.kuadrant.io/v1alpha1
   kind: TelemetryPolicy                  # <1>
   metadata:
     name: maas-telemetry
     namespace: openshift-ingress
   spec:
     metrics:
       default:
         labels:
           model: responseBodyJSON("/model")       # <2>
           user: auth.identity.userid              # <3>
           subscription: auth.identity.selected_subscription
           organization_id: auth.identity.subscription_info.organizationId
           cost_center: auth.identity.subscription_info.costCenter
     targetRef:
       kind: Gateway
       name: maas-default-gateway
   ---
   apiVersion: telemetry.istio.io/v1
   kind: Telemetry                         # <4>
   metadata:
     name: latency-per-subscription
     namespace: openshift-ingress
   spec:
     selector:
       matchLabels:
         gateway.networking.k8s.io/gateway-name: maas-default-gateway
     metrics:
       - overrides:
           - match:
               metric: REQUEST_DURATION
             tagOverrides:
               subscription:
                 value: request.headers["x-maas-subscription"]  # <5>
   ```
   - `<1>` Kuadrant `TelemetryPolicy` — labels the Limitador `authorized_hits` counter with identity fields extracted from the authenticated request.
   - `<2>` Model name parsed from the response body — powers the per-model Usage breakdown.
   - `<3>` Username, subscription, org, and cost center are injected by the `MaaSAuthPolicy` into the request headers; the policy reads them back here.
   - `<4>` Istio `Telemetry` — adds a `subscription` tag to the gateway's `REQUEST_DURATION` histogram so latency can be broken down per subscription.
   - `<5>` The `x-maas-subscription` header is set by the auth layer after resolving the API key's subscription.

   ```bash
   oc apply -k manifests/05-maas/telemetry
   ```

### Verify

- All three MaaS custom resources exist and are ready:

  The model appears in **Gen AI studio -> AI asset endpoints** in the RHOAI dashboard named `publishers/rhoai-deploy/models/granite-33-2b` under the `rhoai-deploy` project. You may need to refresh the page to see the model.

  ![MaaS AI Asset Endpoints](../content/modules/ROOT/assets/images/15-maas-ai-asset-endpoints.png)

  ```bash
  oc get maasmodelref -n rhoai-deploy
  # The subscription and auth policy land in the tenant namespace.
  oc get maassubscription,maasauthpolicy -n models-as-a-service
  ```
- The default tenant (Exercise 3c) is ready — an `AITenant` named
  `models-as-a-service` that owns the namespace your subscription and auth policy land in,
  the per-tenant `maas-api` service, and the auth/rate-limit wiring to `maas-default-gateway`:

  ```bash
  oc get aitenant -A
  ```

  > [!NOTE]
  > `AITenant` is the Models-as-a-Service multi-tenancy object (Technology Preview). One CR = one tenant: the controller creates the tenant namespace, deploys the per-tenant API service, and binds it to the gateway — the gateway and identity provider are external prerequisites. This lab uses the default tenant (created in Exercise 3c if it was missing); additional tenants isolate models, API keys, and usage data from each other. * The telemetry resources list `latency-per-subscription` and `maas-telemetry`:

  ```bash
  oc get telemetry,telemetrypolicy -n openshift-ingress
  ```
- In the RHOAI dashboard, open **Observe & monitor -> Dashboard**. The tabs
  **Cluster**, **Models**, **LLM Traffic**, **LLM Utilization**, **Usage**, and **LLM Performance**
  should all now be present. The **Usage** tab will populate with token consumption data after
  you generate traffic in Exercises 6 and 7.

  ![MaaS Observe Ready](../content/modules/ROOT/assets/images/44-maas-observe-ready.png)

Governance is in place. Let's mint an API key and make your first governed inference request.

## Exercise 6: Mint an API key and call the model

MaaS API Keys can be created from the RHOAI dashboard or from the CLI. We are going to use the CLI for this exercise,
however, to show you how - you can create an API key from the dashboard by clicking on the "API Keys" tab and select a subscription from the dropdown - try this now.

![MaaS API Key Create](../content/modules/ROOT/assets/images/26-maas-api-key-create.png)

and then clicking the "Create API Key" button. When using the dashboard, you should copy the API key to your clipboard for later use.

![MaaS API Key](../content/modules/ROOT/assets/images/27-maas-api-key.png)

Let's now use the CLI to mint an API key - run the following commands in the Terminal tab:

When using the CLI, MaaS issues API keys through the `maas-api` endpoint. Authenticate with
your OpenShift token to mint a key bound to the subscription, then call the model through the
gateway.

1. Resolve the gateway host and mint an API key (returned only once):

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
   export HOST="https://maas.${CLUSTER_DOMAIN}"
   export API_KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
     -H "Authorization: Bearer $(oc whoami -t)" \
     -H "Content-Type: application/json" \
     -d '{"name":"workshop-key","expiresIn":"1h","subscription":"granite-33-2b-demo"}' | jq -r .key)
   echo "API key: ${API_KEY:0:12}..."
   ```

   The API Key should be returned in the response.

1. Discover the published model id from the catalog.

   ```bash
   # The gateway and maas-api may still be warming up the first time you call them, so the very first
   # /models request can return a transient non-JSON body (jq then errors with "Invalid numeric
   # literal"). Retry until the catalog parses and reports a ready model.
   for attempt in $(seq 1 20); do
     MODEL_JSON=$(curl -sSk "${HOST}/maas-api/v1/models" -H "Authorization: Bearer ${API_KEY}")
     echo "$MODEL_JSON" | jq -e '[.data[]? | select(.ready==true)][0]' >/dev/null 2>&1 && break
     echo "models catalog not ready yet (attempt ${attempt}/20); retrying..."; sleep 5
   done
   if ! echo "$MODEL_JSON" | jq -e '[.data[]? | select(.ready==true)][0]' >/dev/null 2>&1; then
     echo "ERROR: no ready models in catalog after retries. Check:"
     echo "  oc get maasmodelref,maassubscription -A"
     echo "  oc get authpolicy maas-gateway-auth -n openshift-ingress -o jsonpath='{.status.conditions[?(@.type==\"Enforced\")].status}'"
     echo "Raw catalog response: $MODEL_JSON"
   fi
   # MODEL_ID: the full catalog id (publishers/<ns>/models/<name>) — used for body-based routing.
   export MODEL_ID=$(echo "$MODEL_JSON" | jq -re '[.data[] | select(.ready==true)][0].id')
   # MODEL_NAME: the short name vLLM serves — last segment of the catalog id.
   export MODEL_NAME=$(echo "$MODEL_ID" | sed 's|.*/||')
   # MODEL_PATH: the gateway path for path-based routing (/<namespace>/<resource-name>).
   export MODEL_PATH=$(echo "$MODEL_JSON" | jq -re '[.data[] | select(.ready==true)][0] | ((.url | gsub("^https?://[^/]+"; "")) | if length > 1 then . else null end) // ("/"+.owned_by)')
   echo "Model ID:   $MODEL_ID"
   echo "Model name: $MODEL_NAME"
   echo "Model path: ${HOST}${MODEL_PATH}"
   ```

   The gateway supports two routing modes — **body-based** (recommended) and **path-based**.

   **Body-based routing (recommended).** Send all requests to `${HOST}/v1/chat/completions` and
   specify the model in the JSON body using the full catalog `id` — the same
   OpenAI-compatible pattern that SDKs and application frameworks use:

   ```bash
   curl -sSk "${HOST}/v1/chat/completions" \
     -H "Authorization: Bearer ${API_KEY}" \
     -H "Content-Type: application/json" \
     -d "{\"model\":\"${MODEL_ID}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}],\"max_tokens\":50}" | jq .
   ```

   ![MaaS Body-Based Routing Model Success](../content/modules/ROOT/assets/images/16-maas-model-success.png)

   > [!NOTE]
   > **Body-based routing requires the full catalog `id`** (e.g. publishers/rhoai-deploy/models/granite-33-2b), not the short model name (`granite-33-2b`). The
   > gateway resolves the model from the body and matches it against the catalog — the short name
   > returns a 404. Path-based routing uses the short name in the **body** and the namespace path
   > in the **URL**.

   **Path-based routing.** Encode the model in the URL path. Useful for debugging (each model
   has a distinct URL) but couples the client to the cluster's namespace layout:

   ```bash
   curl -sSk "${HOST}${MODEL_PATH}/v1/chat/completions" \
     -H "Authorization: Bearer ${API_KEY}" \
     -H "Content-Type: application/json" \
     -d "{\"model\":\"${MODEL_NAME}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}],\"max_tokens\":50}" | jq .
   ```

> [!NOTE]
> **The first call can fail while the gateway warms up.** Immediately after the MaaS stack starts (or a
> key is freshly minted), the very first `/maas-api/v1/models` request may return a transient non-JSON
> body — `jq` reports `Invalid numeric literal` and `MODEL_ID`/`MODEL_PATH` come back empty. This is
> warm-up, not a failure: the retry loop above re-fetches until the catalog parses, and subsequent
> calls succeed. Likewise, the first **chat** completion can be slow (cold vLLM engine, ~30s) and may
> even time out once — run it again and it returns in a few seconds.

### Verify

- The chat request returns **HTTP 200** with a completion. A request with no `Authorization` header
  returns **HTTP 401**. If you get a `jq: parse error` error, you may be hitting a **HTTP 429 - Too Many Requests** - wait a few seconds and try again.

Now let's verify the subscription limit is actually being enforced — not just set.

## Exercise 7: Demonstrate rate limiting

1. Send requests beyond the subscription's token limit and observe throttling. This reuses the
   `$HOST`, `$API_KEY`, `$MODEL_ID`, and `$MODEL_PATH` variables exported in the previous step:

   ```bash
   for i in $(seq 1 16); do
     curl -sSk -o /dev/null -w "%{http_code}\n" "${HOST}/v1/chat/completions" \
       -H "Authorization: Bearer ${API_KEY}" -H "Content-Type: application/json" \
       -d "{\"model\":\"${MODEL_ID}\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":32}"
   done | sort | uniq -c
   ```

### Verify

- Requests exceeding the subscription limit return **HTTP 429**.

The rate limiter is working. Now let's see those 429s — and the token consumption behind them — in the metrics stack.

![MaaS Rate Limiting](../content/modules/ROOT/assets/images/17-maas-rate-limit.png)

## Exercise 8: View engine metrics and MaaS telemetry

> [!NOTE]
> Two separate metric paths converge on the dashboard here. **Engine metrics** (`kserve_vllm:*` series) flow from vLLM → `ServiceMonitor` → User Workload Monitoring (Exercise 3a) → Thanos Querier → the OpenShift Container Platform console **Observe -> Metrics** page. **MaaS telemetry** (`authorized_hits`, `limited_calls`) flows from the Limitador rate limiter → Istio `Telemetry` + Kuadrant `TelemetryPolicy` (Exercise 5) → the RHOAI dashboard **Observe & monitor** view. They measure different things: engine metrics show what vLLM processed; MaaS telemetry shows what the gateway counted against the subscription limit.

The traffic from Exercises 6 and 7 has populated both paths.

1. View **vLLM engine throughput**. In the OpenShift Container Platform console, go to **Observe -> Metrics** and run these
   queries. The workshop drives the model in short manual bursts, so an instantaneous `rate(...)`
   reads 0 most of the time; a windowed `increase(...)` captures the tokens the engine actually
   processed over the last 15 minutes:

   ```promql
   sum(increase(kserve_vllm:prompt_tokens_total[15m]))
   ```

   ```promql
   sum(increase(kserve_vllm:generation_tokens_total[15m]))
   ```

   ```promql
   kserve_vllm:kv_cache_usage_perc
   ```

   ![vLLM Metrics](../content/modules/ROOT/assets/images/18-maas-vllm-metrics.png)

   > [!NOTE]
   > These are PromQL expressions — paste them into the **Observe -> Metrics** query box in the OpenShift console, not the terminal. `prompt_tokens` are the input tokens the engine read; `generation_tokens` are the output tokens it produced. `kv_cache_usage_perc` is the KV-cache gauge (the older `gpu_cache_usage_perc` name is gone in this vLLM build); it sits near 0 on a lightly loaded CPU model and rises under concurrent load. Queue depth (`kserve_vllm:num_requests_waiting`) only builds under concurrent traffic, so it stays 0 here — you drive it up and scale on it in [Module 6](module-06-llmd-scaling.md).

1. View **MaaS per-subscription telemetry** — the metrics that map directly to the subscription's
   token rate limit (100 tokens / 1 minute). These come from Limitador (the Models-as-a-Service rate limiter),
   labeled per subscription by the `TelemetryPolicy` from Exercise 5, so unlike the engine metrics
   above they are broken out by `subscription`:

   ```promql
   authorized_hits{subscription="granite-33-2b-demo"}
   ```

   ```promql
   increase(authorized_hits{subscription="granite-33-2b-demo"}[1m])
   ```

   ```promql
   limited_calls{subscription="granite-33-2b-demo"}
   ```

   `authorized_hits` is the running total of tokens metered against the subscription — this is the
   counter the limit is enforced on, so it is the engine's token counts seen from the governance side.
   `increase(authorized_hits[...][1m])` is tokens consumed in the last minute, the exact 1-minute
   window the `limit: 100 / window: 1m` rule measures — watch it approach 100 as you send traffic.
   `limited_calls` is the number of requests rejected with HTTP 429 once that window was exhausted,
   which is what you triggered in Exercise 7.

   ![MaaS Limits Metrics](../content/modules/ROOT/assets/images/19-maas-limits-metrics.png)

1. View the same telemetry in the dashboard. In the RHOAI dashboard, open *Observe &
   monitor -> Dashboard*; the token-usage panels break the `authorized_hits` counter out by
   subscription. If the dashboard shows only aggregate usage, confirm the Istio `Telemetry` and
   Kuadrant `TelemetryPolicy` from Exercise 5 exist:

   ```bash
   oc get telemetry,telemetrypolicy -n openshift-ingress
   ```

   ![MaaS Observe Dashboard Metrics](../content/modules/ROOT/assets/images/20-maas-observe-dashboard-metrics.png)

### Verify

- `sum(increase(kserve_vllm:generation_tokens_total[15m]))` returns a non-zero token count for the
  served `granite-33-2b` model.
- `authorized_hits{subscription="granite-33-2b-demo"}` returns the running token total, and
  `limited_calls{subscription="granite-33-2b-demo"}` is non-zero (the 429s from Exercise 7).
- The Models-as-a-Service dashboard shows per-subscription token consumption reflecting the Exercise 6/7 traffic.

## Exercise 9: Test in the Gen AI playground

The Gen AI playground is a separate RHOAI capability powered by the
**OGX** operator.
The earlier modules do not enable it, so this exercise turns it on and then chats with the served
model. The `granite-33-2b` model was already published as an AI asset endpoint back in Module 4 (the
`opendatahub.io/genai-asset` label on its `InferenceService`), so once the playground is enabled the
model is selectable there without any further changes.

1. Enable the Gen AI studio backend in the `DataScienceCluster` and reveal the nav entry in the
   dashboard (`genAiStudio` was already set in Exercise 3c for 3.5):

   ```bash
   oc patch datasciencecluster default-dsc --type merge \
     --patch-file manifests/05-maas/enable/dsc-genai-patch-35.yaml
   ```

1. Wait for the backend to come up:

   ```bash
   oc wait --for=condition=OGXReady datasciencecluster/default-dsc --timeout=5m
   ```

1. Before we use the playground to query the model, we need to update the token rate limit.

   > [!IMPORTANT]
   > Update the token rate limit (100 tokens / 1 minute) in the **Settings -> MaaS Governance -> Subscriptions** menu. The playground routes through the MaaS gateway, so it's also subject to the 100-tokens/min subscription limit — even a short chat can trip a **HTTP 429**.

   Edit the subscription:

   ![MaaS Edit Subscription](../content/modules/ROOT/assets/images/46-edit-subscription.png)

   to update the token rate limit:

   ![MaaS Edit Subscription](../content/modules/ROOT/assets/images/47-update-rate-limit.png)

   to 1000 tokens / 1 minute:

   ![MaaS Edit Subscription](../content/modules/ROOT/assets/images/48-save-rate-limit.png)

1. In the RHOAI dashboard, open **Gen AI studio -> Playground** (reload the dashboard if the
   nav entry has not appeared yet). Use the rhoai-deploy Project. If this is the first time the project uses the playground, click
   **Create playground** to provision the per-project
   OGX
   distribution, then select the `granite-33-2b` model.

   ![MaaS Create Playground](../content/modules/ROOT/assets/images/45-create-playground.png)

   It will take a minute or two to provision the playground.

1. Patch the playground so its Llama Stack backend can reach the gateway. The playground
   deployment calls the gateway through its external hostname, and on this cluster the pod
   network cannot route to the external ingress VIP — add a `hostAliases` entry so the pod
   resolves the gateway hostname directly to the gateway service:

   ```bash
   GW_IP=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].spec.clusterIP}')
   GW_HOST=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')

   oc patch deploy lsd-genai-playground -n rhoai-deploy --type=merge \
     -p '{"spec":{"template":{"spec":{"hostAliases":[{"ip":"'"${GW_IP}"'","hostnames":["'"${GW_HOST}"'"]}]}}}}'

   oc rollout status deploy/lsd-genai-playground -n rhoai-deploy --timeout=120s
   ```

   > [!NOTE]
   > Same environment-specific workaround as the `maas-ui` patch in Module 5 Exercise 3. Without it, every playground chat fails with `[server_error] An unexpected error occurred while generating the response` because the request never reaches the gateway.

1. In the Playground, the model and subscription should be selected and ready to use. Send a prompt - in this example we ask `why is the sky blue?`.

   ![MaaS Gen AI Playground](../content/modules/ROOT/assets/images/21-maas-genai-playground.png)

   You should see the response in the playground. If you start to get a `429 Too Many Requests` error, you have exceeded the token rate limit.

### Verify

- The `DataScienceCluster` reports the backend ready:

  ```bash
  oc get datasciencecluster default-dsc \
    -o jsonpath='{.status.conditions[?(@.type=="OGXReady")].status}{"\n"}'
  ```

  > [!NOTE]
  > If `OGXReady` is `False` and the DSC message mentions an immutable `spec.selector`, the OGX
  > deployment was created by a previous RHOAI version with extra labels. Fix it with a one-time
  > delete — the operator recreates it correctly:
  >
  > ```bash
  > oc delete deployment ogx-k8s-operator-controller-manager -n redhat-ods-applications
  > oc wait --for=condition=OGXReady datasciencecluster/default-dsc --timeout=3m
  > ```

  This returns `True`.
- The `granite-33-2b` model appears as a selectable endpoint in the playground and returns a response.

## Exercise 10 (Optional, GPU): Publish the Gemma model through MaaS

If your cluster has an NVIDIA GPU ([Module 0](module-00-gpu-prerequisites.md)), you can publish
**Gemma 4 26B-A4B** through MaaS next to the CPU model. MaaS governs `LLMInferenceService` and
`ExternalModel` resources, not plain `InferenceService` resources, so this deploys Gemma as a GPU
`LLMInferenceService` wired to the MaaS gateway. It uses the same Red Hat modelcar from the RHOAI
model catalog and the same vLLM CUDA image as the GPU `InferenceService`.

> [!IMPORTANT]
> The `LLMInferenceService` requests one whole GPU. On a single-GPU cluster, stop the Gemma
> `InferenceService` first, because both cannot hold the same GPU:
>
> ```bash
> oc annotate inferenceservice gemma-4-26b-a4b -n rhoai-deploy serving.kserve.io/stop=true --overwrite
> ```
>
> With two or more GPUs, both run side by side.

1. Review the model manifest:

   ```bash
   cat manifests/05-maas/model-gemma/llminferenceservice.yaml
   ```

   ```yaml
   metadata:
     annotations:
       opendatahub.io/hardware-profile-name: nvidia-gpu                                     # <5>
       opendatahub.io/hardware-profile-namespace: redhat-ods-applications
   spec:
     model:
       uri: "oci://registry.redhat.io/rhai/modelcar-redhatai-gemma-4-26b-a4b-it-nvfp4:3.0"  # <1>
       name: gemma-4-26b-a4b                                                                # <2>
     router:
       gateway:
         refs:
           - name: maas-default-gateway                                                     # <3>
             namespace: openshift-ingress
     template:
       containers:
         - name: main
           image: registry.redhat.io/rhaii/vllm-cuda-rhel9@sha256:b75c...                   # <4>
   ```
   - `<1>` NVFP4 build (about 16 GB), sized for 24 GB GPUs such as the L4. On GPUs with 40 GB or more, apply `manifests/05-maas/model-gemma-h100` (H100) or `manifests/05-maas/model-gemma-large` (A100, L40S) instead: FP8 build, 32K context.
   - `<2>` The OpenAI model id that clients send.
   - `<3>` Attaches the model to the MaaS gateway, like the CPU model in Exercise 4.
   - `<4>` The vLLM CUDA image of the RHOAI 3.5 `vllm-cuda-runtime-template`.
   - `<5>` The `nvidia-gpu` hardware profile ([Module 3](module-03-model-serving-platform.md), Exercise 6). The admission webhook fills in its resources (4 CPU, 32Gi, one whole GPU), GPU node selector, and toleration, so the manifest sets none. Create the profiles first.

1. Deploy the model and its governance resources. The subscription allows 100,000 tokens per minute,
   because the GPU serves far more tokens than the CPU models:

   ```bash
   oc apply -k manifests/05-maas/model-gemma -n rhoai-deploy
   oc wait --for=condition=Ready llminferenceservice/gemma-4-26b-a4b-maas -n rhoai-deploy --timeout=30m
   oc apply -k manifests/05-maas/subscription-gemma
   ```

   > [!NOTE]
   > On a single-GPU cluster, re-applying a **changed** model manifest stalls: the old pod keeps the GPU until the new pod is ready, and the new pod waits for the GPU. Delete the model (`oc delete -k manifests/05-maas/model-gemma -n rhoai-deploy`) and apply it again.

1. Mint an API key for the Gemma subscription and call the model through the gateway:

   ```bash
   export GEMMA_KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
     -H "Authorization: Bearer $(oc whoami -t)" -H "Content-Type: application/json" \
     -d '{"name":"gemma-key","expiresIn":"1h","subscription":"gemma-4-26b-a4b-demo"}' | jq -r .key)
   curl -sSk "${HOST}/rhoai-deploy/gemma-4-26b-a4b-maas/v1/chat/completions" \
     -H "Authorization: Bearer ${GEMMA_KEY}" -H "Content-Type: application/json" \
     -d '{"model":"gemma-4-26b-a4b","messages":[{"role":"user","content":"Why is the sky blue? One sentence."}],"max_tokens":60}' \
     | jq -r '.choices[0].message.content'
   ```

### Verify

- `oc get llminferenceservice gemma-4-26b-a4b-maas -n rhoai-deploy` reports `READY=True`, the MaaS
  catalog lists `publishers/rhoai-deploy/models/gemma-4-26b-a4b`, and the call returns an answer
  within a second or two.

> [!NOTE]
> **Alternative GPU model.** `manifests/05-maas/model-ministral` and `manifests/05-maas/subscription-ministral` publish **Ministral 3 14B Instruct** (FP8, about 16 GB, RHOAI model catalog) the same way, as `ministral-3-14b-maas`. It also fits one 24 GB GPU such as the L4, and on a single GPU it replaces Gemma. On H100 (Hopper) GPUs, use `manifests/05-maas/model-ministral-h100` instead: same model and subscription, with a 64K context and the `nvidia-h100` hardware profile. **Mistral Large 3** (675B) does not fit L4 GPUs: its smallest build needs about 403 GB of GPU memory (8x H100 or A100 80 GB, or larger).

## Module summary

**What you accomplished:**

- Stood up the full Models-as-a-Service stack: PostgreSQL, gateway (Red Hat Connectivity Link/Kuadrant), User Workload Monitoring, serving-path operators, and observability backend
- Published `Granite-3.3-2B-Instruct` as an `LLMInferenceService` governed by a `MaaSSubscription` with a 100-token/minute rate limit
- Minted an API key, called the model through the gateway, triggered rate limiting (HTTP 429), and observed token telemetry per subscription

**Key takeaways:**

- Ordering is critical: the database must be running before MaaS is enabled in the DSC, and the serving-path operators (LWS, JobSet) must be installed before MaaS activation
- `LLMInferenceService` is MaaS's gateway-native object — it registers directly with the gateway; `MaaSModelRef` does not accept a plain `InferenceService`
- Everything hangs off a default `AITenant` (`models-as-a-service`) — the multi-tenancy object whose controller creates the tenant namespace, the per-tenant `maas-api` service, and the gateway binding; additional tenants (Technology Preview) isolate models, API keys, and usage data
- Two metric paths feed the dashboard: vLLM engine metrics via User Workload Monitoring → Thanos, and MaaS token telemetry via Limitador → Kuadrant `TelemetryPolicy`

**Next steps:**

Continue to [Module 5a](module-05a-external-models.md) to publish external models.

## References

- Red Hat product documentation:
  - [Govern LLM access with Models-as-a-Service](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/govern_llm_access_with_models-as-a-service/index)
  - [Experimenting with models in the gen AI playground](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/experimenting_with_models_in_the_gen_ai_playground/index)
  - [Managing and monitoring models](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/managing_and_monitoring_models/index)
  - [Red Hat Connectivity Link 1.4 — Installing Connectivity Link](https://docs.redhat.com/en/documentation/red_hat_connectivity_link/1.4/html/installing_connectivity_link/index)
- Reference code:
  - [opendatahub-io/models-as-a-service](https://github.com/opendatahub-io/models-as-a-service) (upstream)
  - [vllm-project/vllm](https://github.com/vllm-project/vllm) (engine metrics)

---

[← Module 4: Serving with vLLM](module-04-vllm-serving.md) | [Index](README.md) | [Module 5a: External Models →](module-05a-external-models.md)
