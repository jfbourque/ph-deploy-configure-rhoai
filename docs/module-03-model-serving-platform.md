<!-- GENERATED from content/modules/ROOT/pages/module-03-model-serving-platform.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# Module 3: Configuring the Model-Serving Platform

With RHOAI installed, the model-serving platform must be prepared before models can be
deployed. In this module you enable KServe single-model serving and make the pre-installed vLLM CPU
runtime available in your project. Model weights are pulled from public OCI modelcar images, so no
object storage is required — configuring an object-storage connection is skipped in this workshop
and included for reference only.

## Learning objectives

By the end of this module you will be able to:

- Enable model serving (KServe single-model serving) for projects
- Make the pre-installed vLLM CPU (x86) `ServingRuntime` available in your project
- (Skipped for this workshop) Create an S3/URI connection Secret with the correct connection-type annotation
- Set a default cluster-wide deployment strategy

## Prerequisites

- RHOAI is `Ready` ([Module 1](module-01-install-connected.md) or
  [Module 2](module-02-install-disconnected.md) complete)
- No object storage required — model weights are pulled from public OCI modelcar images

## Exercise 1: Create the workshop project

1. Create the project and label it for the dashboard:

   ```bash
   oc new-project rhoai-deploy 2>/dev/null || oc project rhoai-deploy
   oc label namespace rhoai-deploy opendatahub.io/dashboard=true --overwrite
   ```

### Verify

- The project shows as `Active`:

  ```bash
  oc get project rhoai-deploy
  ```

With the project in place, let's enable model serving at the cluster level.

## Exercise 2: Enable model serving

Single-model serving (KServe) is enabled cluster-wide in the RHOAI dashboard. The
multi-model (ModelMesh) platform has been removed, so the older
**Model serving platforms** checkboxes are replaced by a single **Enable model serving** toggle.

1. In the RHOAI dashboard, go to **Settings -> Cluster settings -> General settings**.

1. Under **Model deployments**, ensure **Enable model serving** is on.

   ![Model serving settings](../content/modules/ROOT/assets/images/43-model-serving-settings.png)

1. Alternatively, confirm KServe is managed in the DSC:

   ```bash
   oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.kserve.managementState}{"\n"}'
   ```

### Verify

- The single-model serving option is available when you create a model server in a project, and the
  command above prints `Managed`.

> [!NOTE]
> Multi-model serving (ModelMesh) has been removed from RHOAI. The platform now uses **KServe exclusively**: each model runs in its own pod with dedicated resources. This gives you stronger isolation and GPU slice assignment per model, at the cost of per-model pod overhead.

Now that serving is enabled cluster-wide, let's make the vLLM CPU runtime available in your project.

## Exercise 3: Make a vLLM serving runtime available

RHOAI 3.5 ships a set of vLLM serving runtimes out of the box. On a CPU-only
cluster the relevant one is **vLLM CPU (x86) ServingRuntime for KServe** — it is pre-installed and enabled, and it
uses the Red Hat-supported, digest-pinned vLLM CPU image, so you do not build or ship your own
runtime.

You can confirm it under **Settings -> Serving runtimes** in the RHOAI dashboard (toggle
**Enabled**). It is delivered as a runtime **template**: deploying a model through the dashboard
instantiates it into your project automatically. Because this workshop drives everything from the
CLI, instantiate it into the project once, up front.

![Serving Runtimes](../content/modules/ROOT/assets/images/04-serving-runtimes.png)

> [!NOTE]
> The dashboard stamps two template-origin annotations when it instantiates a runtime. The CLI path (`oc process`) skips this, so the dashboard would show the model under **Unknown Serving Runtime**. The `oc annotate` step below adds those annotations — this is cosmetic; the model serves correctly either way.

1. Instantiate the vLLM CPU runtime template into the project:

   ```bash
   oc process -n redhat-ods-applications vllm-cpu-x86-runtime-template \
     | oc apply -n rhoai-deploy -f -
   ```

1. Stamp the template-origin annotations the dashboard expects:

   ```bash
   oc annotate servingruntime vllm-cpu-x86-runtime -n rhoai-deploy \
     opendatahub.io/template-name=vllm-cpu-x86-runtime-template \
     "opendatahub.io/template-display-name=vLLM CPU (x86) ServingRuntime for KServe" \
     --overwrite
   ```

### Verify

- The `vllm-cpu-x86-runtime` `ServingRuntime` now exists in the project:

  ```bash
  oc get servingruntime vllm-cpu-x86-runtime -n rhoai-deploy
  ```

## Exercise 4 (Skipped for this workshop): Create a storage connection Secret

For this workshop, we will skip Exercise 4 - the creation of a storage connection Secret.
This is a common task when using RHOAI, so it is included for reference only.

> [!NOTE]
> This workshop loads all model weights from **OCI modelcar images** (`oci://...`), so *no object
> storage and no connection Secret are required* to complete it. This exercise is included only to
> show how you would stage weights in S3-compatible object storage instead. Skip it if your cluster
> has no S3 endpoint.

KServe recognises a connection by the `opendatahub.io/connection-type-protocol` annotation. If you
were serving weights from object storage, you would create an S3 (or URI) connection Secret so the
model could be auto-injected at deploy time, then point the `InferenceService` `storageUri` at an
`s3://` path instead of the `oci://` modelcar.

1. Create the S3 connection Secret from the template:

   ```bash
   # Edit the placeholders in the template first (endpoint, bucket, keys), then apply:
   oc apply -f manifests/03-serving-platform/connection-s3.yaml -n rhoai-deploy
   ```

### Verify

- The Secret carries the annotation and appears as a connection in the project:

  ```bash
  oc get secret aws-connection-models -n rhoai-deploy \
    -o jsonpath='{.metadata.annotations.opendatahub\.io/connection-type-protocol}{"\n"}'
  ```

## Exercise 5: Verify the default deployment strategy

1. On the same **Settings -> Cluster settings -> General settings** page, under *Default deployment
   strategy*, verify that the cluster-wide default for KServe deployments is set to **Rolling update**
   (this is the default setting).

   ![Default Deployment Strategy](../content/modules/ROOT/assets/images/05-default-deployment-settings.png)

## Exercise 6 (Optional, GPU): Create GPU hardware profiles

Skip this exercise on CPU-only clusters. A **hardware profile** describes the resources and node
placement for a type of workload. Data scientists pick one in the RHOAI dashboard when they
deploy a model or create a workbench. Model deployments can also reference one directly: RHOAI's
admission webhook (`odh-model-controller`) then fills in the deployment's resources, node selector, and
tolerations from the profile. The workshop's GPU models (Gemma) use these profiles.

1. Review the profiles:

   ```bash
   cat manifests/00-gpu/hardware-profiles/nvidia-gpu.yaml
   ```

   ```yaml
   apiVersion: infrastructure.opendatahub.io/v1
   kind: HardwareProfile
   metadata:
     name: nvidia-gpu
     namespace: redhat-ods-applications                # <1>
   spec:
     identifiers:
       - identifier: cpu
         resourceType: CPU
         minCount: 1
         defaultCount: 4
         maxCount: 16
       - identifier: memory
         resourceType: Memory
         minCount: 4Gi
         defaultCount: 32Gi
         maxCount: 96Gi
       - identifier: nvidia.com/gpu                    # <2>
         resourceType: Accelerator
         minCount: 1
         defaultCount: 1
         maxCount: 8
     scheduling:
       type: Node
       node:
         nodeSelector:
           nvidia.com/gpu.present: "true"              # <3>
         tolerations:
           - key: nvidia.com/gpu                       # <4>
             operator: Exists
             effect: NoSchedule
   ```
   - `<1>` Profiles in the applications namespace are available to every project.
   - `<2>` The GPU resource. The defaults (4 CPU, 32Gi, 1 GPU) are sized for a ~26B MoE model such as Gemma.
   - `<3>` Schedules only on nodes where GPU Feature Discovery found a working GPU ([Module 0](module-00-gpu-prerequisites.md)).
   - `<4>` Tolerates the taint that dedicated GPU nodes commonly carry.

   The second profile, `nvidia-h100`, is the same but pins workloads to Hopper nodes
   (`nvidia.com/gpu.family: hopper`) and uses larger defaults (8 CPU, 48Gi).

1. Create the profiles:

   ```bash
   oc apply -k manifests/00-gpu/hardware-profiles
   ```

1. A model deployment references a profile with two annotations:

   ```yaml
   metadata:
     annotations:
       opendatahub.io/hardware-profile-name: nvidia-gpu
       opendatahub.io/hardware-profile-namespace: redhat-ods-applications
   ```

   The webhook fills in only what the deployment leaves out. The Gemma manifests set no resources or
   scheduling and get the profile's values. A deployment that sets its own resources keeps them and
   receives only the profile's node selector and tolerations. The webhook rejects a deployment whose
   profile does not exist, so create the profiles before deploying GPU models.

### Verify

- Both profiles exist, and they appear in the dashboard under **Settings -> Hardware profiles**:

  ```bash
  oc get hardwareprofiles -n redhat-ods-applications
  ```

## Module summary

**What you accomplished:**

- Enabled KServe single-model serving cluster-wide in the RHOAI dashboard
- Instantiated the `vllm-cpu-x86-runtime` `ServingRuntime` template into `rhoai-deploy`
- Confirmed the project is ready to receive model deployments without requiring object storage

**Key takeaways:**

- KServe is now the only model-serving platform in RHOAI 3.5 — each model runs in its own pod with dedicated resources
- The vLLM CPU runtime is pre-installed as a cluster-level template; you instantiate it per project
- The `oc annotate` step is a CLI-vs-dashboard gap: it stamps metadata the dashboard expects, not configuration the runtime requires

**Next steps:**

Continue to [Module 4](module-04-vllm-serving.md) to deploy your first model and make your first inference request against a live vLLM endpoint.

## References

- Red Hat product documentation:
  - [Configuring your model-serving platform](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/configuring_your_model-serving_platform/index)
  - [Working on projects](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/working_on_projects/index) (connections API)
  - [Deploying models](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/deploying_models/index)
- Reference code:
  - [opendatahub-io/kserve](https://github.com/opendatahub-io/kserve)


---

[← Module 2: Install (Disconnected)](module-02-install-disconnected.md) | [Index](README.md) | [Module 4: Serving with vLLM →](module-04-vllm-serving.md)
