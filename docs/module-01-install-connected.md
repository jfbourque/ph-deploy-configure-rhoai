<!-- GENERATED from content/modules/ROOT/pages/module-01-install-connected.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# Module 1: Installing RHOAI (Connected)

Before any model can be served, Red Hat OpenShift AI 3.5 must be installed. In this module you install
the operator on a **connected** OpenShift Container Platform cluster and create a `DataScienceCluster` that enables the
components the rest of the workshop depends on.

## Prerequisites

- A **connected** OpenShift Container Platform cluster with cluster-admin access (see [Getting Connected](getting-connected.md))
- An `oc` CLI session logged in to the cluster
- Cluster pull secret with `registry.redhat.io` entitlements for RHOAI
- **GPU clusters only:** Node Feature Discovery, the NVIDIA GPU Operator, and a ready `ClusterPolicy`
  ([Module 0](module-00-gpu-prerequisites.md)). Install these before RHOAI. CPU-only clusters skip this.

## Learning objectives

By the end of this module you will be able to:

- Install the Red Hat OpenShift AI Operator into the `redhat-ods-operator` namespace
- Create a `DataScienceCluster` (DSC) that enables the dashboard and KServe
- Reach and log into the RHOAI dashboard
- Confirm the predefined RHOAI namespaces exist

## Exercise 1: Install the RHOAI Operator

1. Apply the operator namespace, operator group, and subscription:

   ```bash
   oc apply -f manifests/01-install/operator/namespace.yaml
   oc apply -f manifests/01-install/operator/operatorgroup.yaml
   oc apply -f manifests/01-install/operator/subscription-35.yaml
   ```

1. Wait for the operator ClusterServiceVersion (CSV) to reach `Succeeded`:

   ```bash
   oc wait csv -n redhat-ods-operator \
     -l operators.coreos.com/rhods-operator.redhat-ods-operator \
     --for=create --timeout=5m
   oc wait csv -n redhat-ods-operator \
     -l operators.coreos.com/rhods-operator.redhat-ods-operator \
     --for=jsonpath='{.status.phase}'=Succeeded --timeout=15m
   ```

   > [!NOTE]
   > The CSV does not exist until OLM creates it moments after the subscription, and `oc wait` only polls resources that already exist — hence the two waits. `--for` accepts a single condition, so the create and jsonpath checks cannot be combined into one command. Requires `oc` 4.20+.

   In the OpenShift console, you can see the Operator installed.

   ![RHOAI Operator Installation](../content/modules/ROOT/assets/images/01-install-rhoai-operator.png)

### Verify

- The `rhods-operator.*` CSV reports `PHASE=Succeeded`:

  ```bash
  oc get csv -n redhat-ods-operator -o jsonpath='{.items[?(@.spec.displayName=="Red Hat OpenShift AI")].status.phase}{"\n"}'
  ```

Now that the operator is running, let's tell it what to do by creating the `DataScienceCluster`.

## Exercise 2: Create the DataScienceCluster

The `DSCInitialization` (DSCI) sets cluster-wide defaults — monitoring, CA trust, and the
applications namespace — while the `DataScienceCluster` (DSC) controls which components are
active.

The DSCI is applied once and rarely changes:

1. Inspect the DSCInitialization (DSCI) manifest:

   ```bash
   cat manifests/01-install/dsc/dscinitialization.yaml
   ```

   ```yaml
   apiVersion: dscinitialization.opendatahub.io/v1
   kind: DSCInitialization
   metadata:
     name: default-dsci
   spec:
     applicationsNamespace: redhat-ods-applications  # <1>
     monitoring:
       managementState: Managed                      # <2>
       metrics:
         retention: 90d
         storage:
           size: 5Gi
       namespace: redhat-ods-monitoring              # <3>
     trustedCABundle:
       managementState: Managed                      # <4>
       customCABundle: ""
   ```
   - `<1>` The namespace where RHOAI core components (dashboard, model controller) run.
   - `<2>` Enables the data-science MonitoringStack (Prometheus + Thanos + Perses) in the monitoring namespace — required for the Observability dashboard in Module 5+.
   - `<3>` The monitoring namespace where Prometheus, Thanos, and Perses dashboards are deployed.
   - `<4>` Injects the cluster CA bundle into RHOAI-managed pods. Leave `customCABundle` empty to use the cluster default; set it to a PEM string for a custom CA (e.g. a corporate proxy).

1. Inspect the DataScienceCluster (DSC) manifest. The DSC controls every RHOAI subsystem
   via `managementState: Managed | Removed` — review the key sections before applying:

   ```bash
   cat manifests/01-install/dsc/datasciencecluster.yaml
   ```

   ```yaml
   apiVersion: datasciencecluster.opendatahub.io/v1
   kind: DataScienceCluster
   metadata:
     name: default-dsc
   spec:
     components:
       dashboard:
         managementState: Managed                    # <1>
       kserve:
         managementState: Managed                    # <2>
         nim:
           managementState: Managed
         rawDeploymentServiceConfig: Headless
       aigateway:
         managementState: Managed                    # <3>
         modelsAsAService:
           managementState: Removed                  # <4>
       workbenches:
         managementState: Managed
       datasciencepipelines:
         managementState: Managed
       modelregistry:
         managementState: Managed
         registriesNamespace: rhoai-model-registries  # <5>
       ogx:
         managementState: Removed                    # <6>
   ```
   - `<1>` RHOAI dashboard — the web console for all platform users.
   - `<2>` KServe — the single-model serving runtime used for vLLM and llm-d workloads.
   - `<3>` AI Gateway — the 3.5 component that manages the MaaS gateway infrastructure.
   - `<4>` `modelsAsAService` is intentionally `Removed` at install time. Module 5 enables it **after** Red Hat Connectivity Link and the gateway are deployed — enabling it now blocks the DSC with `AIGatewayReady=False`.
   - `<5>` Model Registry namespace — must match what you reference in Module 3+.
   - `<6>` Gen AI studio (OGX) — enabled later via a separate patch in Module 5.

1. Apply the DSCInitialization and DataScienceCluster:

   ```bash
   oc apply -k manifests/01-install/dsc
   ```

1. Wait for the DSC to become `Ready`:

   ```bash
   oc wait datasciencecluster/default-dsc --for=condition=Ready --timeout=15m
   ```

   In the OpenShift console, use `Search` to find `DataScienceClusters` and confirm `default-dsc` reports `Ready`.

   ![DataScienceCluster Ready](../content/modules/ROOT/assets/images/02-dsc-ready.png)

### Verify

- The DSC reports a `Ready` phase:

  ```bash
  oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}{"\n"}'
  ```

With the cluster ready, let's open the dashboard so you can see RHOAI from the platform administrator's perspective.

## Exercise 3: Open the RHOAI dashboard

1. Login to the integrated RHOAI dashboard in the showroom tab on the right panel (you may need to refresh the page). You can also get the dashboard route and open it in a browser (optional):

   ```bash
   oc get route rhods-dashboard -n redhat-ods-applications -o jsonpath='https://{.spec.host}{"\n"}'
   ```

1. Use the credentials provided in the workshop getting connected guide to login to the RHOAI home page.

### Verify

The RHOAI home page loads:

![RHOAI Dashboard Home page](../content/modules/ROOT/assets/images/03-rhoai-dashboard.png)

- The dashboard route returns HTTP 200 and the landing page renders.

> [!TIP]
> Take a moment to orient yourself to the dashboard. The left navigation includes **Data Science Projects**, **Model Serving**, and **Settings**. As a platform admin you also see the **Settings** menu where you will enable features in later modules. Everything the dashboard surfaces, you can also control via `oc` — which is exactly what the rest of this workshop does.

With the dashboard confirmed, let's verify the namespace structure that underpins it.

## Exercise 4: Confirm the predefined namespaces

1. Confirm the predefined namespaces exist:

   ```bash
   oc get ns redhat-ods-operator redhat-ods-applications rhods-notebooks
   ```

### Verify

- All three namespaces exist and are `Active`.

## Exercise 5 (Optional): Code Server workbench

For an IDE view of the workshop manifests, deploy a Code Server workbench in RHOAI.
We have already cloned the repo locally into the Terminal tab — this step is purely for convenience if you want to use a code editor IDE.

1. In the RHOAI dashboard, navigate to **Projects**

1. `Create` a new project called `code-server` (or just use the `rhoai-deploy` project if it already exists).

   ![Create Code Server project](../content/modules/ROOT/assets/images/38-create-code-server-project.png)

1. Click **Create workbench** and fill in the following details (the other fields can be left as default):

   | Field | Value |
   |---|---|
   | Name | `code-server` |
   | Image selection | Code Server |

   ![Create Code Server workbench](../content/modules/ROOT/assets/images/36-code-server-workbench.png)

1. Click **Create workbench** and wait for the workbench to reach `Ready` status. It may take a minute or two to download the workbench image. Click the
   workbench link to open Code Server in a new tab.

   ![Code Server ready](../content/modules/ROOT/assets/images/40-code-server-ready.png)

1. Click the `Mark Done` link on the welcome pane in the workbench to close it, then use the `Clone Git Repository` link under `Start` to clone the workshop repo `URL`:

   ```text
   https://github.com/jfbourque/ph-deploy-configure-rhoai
   ```

   ![Code Server git clone](../content/modules/ROOT/assets/images/39-code-server-git-clone.png)

1. Use the default repository destination `/opt/app-root/src` and click **Select as Repository Destination**.

   ![Code Server git clone destination](../content/modules/ROOT/assets/images/41-code-server-git-clone-destination.png)

1. Git clone should run and you will be prompted to open the repository. Click **Open**.

   ![Code Server git clone open](../content/modules/ROOT/assets/images/42-code-server-git-clone-open.png)

1. You now have a full IDE with the manifest tree, YAML syntax highlighting, and an integrated
   terminal — handy for browsing the Kustomize overlays and Helm charts used throughout the workshop.

   ![Code Server with cloned repo](../content/modules/ROOT/assets/images/37-code-server-git-clone.png)

## Module summary

**What you accomplished:**

- Installed the Red Hat OpenShift AI Operator and confirmed its CSV reached `Succeeded`
- Created a `DataScienceCluster` that enabled the dashboard and KServe
- Logged into the RHOAI dashboard and confirmed the predefined namespaces

**Key takeaways:**

- Operator + DSC is a two-step install: the operator is the engine, the DSC is the configuration
- The `DataScienceCluster` controls which RHOAI components are active — you will return to it in later modules
- Three namespaces (`redhat-ods-operator`, `redhat-ods-applications`, `rhods-notebooks`) define RHOAI's footprint on the cluster

**Next steps:**

If your cluster is air-gapped, follow [Module 2](module-02-install-disconnected.md) to mirror images and install from a private registry. Otherwise, skip ahead to [Module 3](module-03-model-serving-platform.md) to configure the model-serving platform.

## References

- Red Hat product documentation:
  - [Installing and uninstalling OpenShift AI Self-Managed](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/installing_and_uninstalling_openshift_ai_self-managed/index)
- Reference code for the RHOAI operator:
  - [opendatahub-io/opendatahub-operator](https://github.com/opendatahub-io/opendatahub-operator)

This satisfies the "RHOAI Ready" precondition.

You can reach the same end state through the disconnected path in [Module 2](module-02-install-disconnected.md).

Next, follow [Module 3](module-03-model-serving-platform.md) to configure model serving.

---

[← Module 0: GPU Prerequisites (Optional)](module-00-gpu-prerequisites.md) | [Index](README.md) | [Module 2: Install (Disconnected) →](module-02-install-disconnected.md)
