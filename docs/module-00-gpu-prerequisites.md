<!-- GENERATED from content/modules/ROOT/pages/module-00-gpu-prerequisites.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# Module 0: GPU Prerequisites (NVIDIA)

Red Hat OpenShift AI serves models on CPU or on accelerators. Every exercise in this workshop runs on CPU, so
**this module is optional**: complete it only if your cluster has NVIDIA GPUs and you want to serve
models on them.

The GPU software stack must be in place **before** you install RHOAI (Module 1). It has three
layers, installed in this order:

| Layer | What it does | Result you can check |
|---|---|---|
| **Node Feature Discovery (NFD)** | Inspects every node's hardware and publishes it as node labels. | `feature.node.kubernetes.io/pci-0302_10de.present=true` on GPU nodes (`10de` = NVIDIA) |
| **NVIDIA GPU Operator** | Watches for nodes labelled by NFD and manages the GPU software stack on them. | Operator CSV `Succeeded` |
| **ClusterPolicy** | Tells the operator what to deploy: the NVIDIA driver, container toolkit, device plugin, GPU Feature Discovery and DCGM monitoring. | Nodes advertise an allocatable `nvidia.com/gpu` resource |

Installing the stack first means that when RHOAI comes up, GPU nodes already advertise
`nvidia.com/gpu`. Accelerator hardware profiles and the **vLLM NVIDIA GPU** serving runtime can then
be used straight away.

## Prerequisites

- Cluster-admin on an OpenShift Container Platform 4.20-4.22+ cluster with at least one node that has an NVIDIA
  data-centre GPU (for example T4, L4, A10, A100 or H100). On AWS that means a `g4dn`, `g5`, `g6`,
  `p4` or `p5` instance type.
- Access to the `redhat-operators` and `certified-operators` catalogs. The NVIDIA GPU Operator is
  a certified, partner-supported operator.
- Nothing else is needed. The driver is compiled against the node kernel using the OpenShift Driver
  Toolkit, so no RHEL entitlement or repository access is required.

## Learning objectives

By the end of this module you will be able to:

- Install the Node Feature Discovery Operator and confirm it labels GPU nodes
- Install the NVIDIA GPU Operator on a pinned release channel
- Configure the NVIDIA driver and GPU stack with a `ClusterPolicy`
- Validate GPU nodes from the hardware label up to a CUDA workload
- Apply the options specific to NVIDIA H100 (Hopper): Fabric Manager on HGX systems, MIG
  partitioning, and an FP8 serving configuration

## Exercise 1: Install the Node Feature Discovery Operator

1. Apply the NFD namespace, operator group, and subscription:

   ```bash
   oc apply -k manifests/00-gpu/nfd
   ```

   > [!IMPORTANT]
   > A namespace must contain exactly **one** `OperatorGroup`. If `openshift-nfd` already has one (`oc get operatorgroup -n openshift-nfd`), apply only `subscription.yaml`. Otherwise OLM fails the install with `csv created in namespace with multiple operatorgroups`.

1. Wait for the operator CSV to reach `Succeeded`:

   ```bash
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown subscription/nfd -n openshift-nfd --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription nfd -n openshift-nfd -o jsonpath='{.status.currentCSV}') \
     -n openshift-nfd --timeout=5m
   ```

### Verify

- The NFD operator CSV reports `Succeeded`:

  ```bash
  oc get csv -n openshift-nfd
  ```

## Exercise 2: Create the NodeFeatureDiscovery instance

The operator does nothing until you create a `NodeFeatureDiscovery` instance. The instance deploys
the `nfd-master` and `nfd-worker` daemons that label the nodes.

1. Inspect the instance manifest:

   ```bash
   cat manifests/00-gpu/nfd-instance/nodefeaturediscovery.yaml
   ```

   ```yaml
   apiVersion: nfd.openshift.io/v1
   kind: NodeFeatureDiscovery
   metadata:
     name: nfd-instance
     namespace: openshift-nfd
   spec:
     operand:
       imagePullPolicy: IfNotPresent
       servicePort: 12000
     workerConfig:
       configData: |
         core:
           sleepInterval: 60s           # <1>
         sources:
           pci:
             deviceClassWhitelist:      # <2>
               - "03"
               - "0b40"
               - "12"
             deviceLabelFields:         # <3>
               - "class"
               - "vendor"
   ```
   - `<1>` How often each worker re-scans its node.
   - `<2>` PCI device classes to report: display controllers (`03`, which includes `0302` 3D controllers such as data-centre GPUs), co-processors and processing accelerators.
   - `<3>` Produces labels of the form `feature.node.kubernetes.io/pci-<class>_<vendor>.present`.

1. Create the instance (skip this step if `oc get nodefeaturediscovery -n openshift-nfd` already
   lists one):

   ```bash
   oc apply -k manifests/00-gpu/nfd-instance
   ```

### Verify

- Within a minute or two, the GPU nodes carry an NVIDIA PCI label:

  ```bash
  oc get nodes -o json | jq -r '.items[] | "\(.metadata.name): \([.metadata.labels | keys[] | select(test("pci-[0-9a-f_]*10de"))] | join(","))"'
  ```

  Expected output looks like `ip-10-0-9-152.ec2.internal: feature.node.kubernetes.io/pci-0302_10de.present`.
  If no node shows a `10de` label, the cluster has no NVIDIA GPU and you can stop this module here.

## Exercise 3: Install the NVIDIA GPU Operator

1. Inspect the subscription. Note that the channel is **pinned**:

   ```bash
   cat manifests/00-gpu/gpu-operator/subscription.yaml
   ```

   ```yaml
   apiVersion: operators.coreos.com/v1alpha1
   kind: Subscription
   metadata:
     name: gpu-operator-certified
     namespace: nvidia-gpu-operator
   spec:
     channel: v25.3                     # <1>
     installPlanApproval: Automatic
     name: gpu-operator-certified
     source: certified-operators        # <2>
     sourceNamespace: openshift-marketplace
   ```
   - `<1>` Each `vXX.Y` channel is one GPU Operator release line, and each line ships a specific NVIDIA driver branch (`v25.3` uses driver 580.x, which supports both CUDA 12 and CUDA 13 images). Changing the channel later upgrades the operator **and the driver**. See [Troubleshooting](#troubleshooting) before you do.
   - `<2>` The GPU Operator is published by NVIDIA in the certified-operators catalog.

1. Apply the namespace, operator group, and subscription (the same single-`OperatorGroup` rule
   applies):

   ```bash
   oc apply -k manifests/00-gpu/gpu-operator
   ```

1. Wait for the operator CSV:

   ```bash
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/gpu-operator-certified -n nvidia-gpu-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription gpu-operator-certified -n nvidia-gpu-operator -o jsonpath='{.status.currentCSV}') \
     -n nvidia-gpu-operator --timeout=10m
   ```

### Verify

- The `gpu-operator-certified` CSV reports `Succeeded`:

  ```bash
  oc get csv -n nvidia-gpu-operator
  ```

## Exercise 4: Configure the driver and GPU stack (ClusterPolicy)

The `ClusterPolicy` is the single cluster-scoped resource that drives the operator. Creating it
starts the driver build on every GPU node.

1. Review the key settings:

   ```bash
   cat manifests/00-gpu/clusterpolicy/clusterpolicy.yaml
   ```

   ```yaml
   spec:
     operator:
       use_ocp_driver_toolkit: true     # <1>
     driver:
       enabled: true
       kernelModuleType: auto           # <2>
       upgradePolicy:
         autoUpgrade: true              # <3>
         maxParallelUpgrades: 1
         podDeletion:
           deleteEmptyDir: true         # <4>
       licensingConfig:
         nlsEnabled: false              # <5>
     toolkit:
       enabled: true                    # <6>
     devicePlugin:
       enabled: true                    # <7>
     gfd:
       enabled: true                    # <8>
     dcgmExporter:
       enabled: true                    # <9>
       serviceMonitor:
         enabled: true
   ```
   - `<1>` Build the kernel module against the node's exact RHCOS kernel using the OpenShift Driver Toolkit image, with no entitlement needed.
   - `<2>` Open kernel modules on Turing and newer GPUs, proprietary modules on older ones.
   - `<3>` When a new operator version ships a new driver, the upgrade controller cordons each node, removes GPU pods, swaps the driver, validates it and uncordons the node.
   - `<4>` Model-serving pods (KServe/vLLM) use `emptyDir` volumes. With the default `false`, a driver upgrade cannot remove them and stops, leaving the node **cordoned**.
   - `<5>` Licensing is only needed for vGPU guests. Bare-metal and passthrough GPUs need no licence.
   - `<6>` NVIDIA Container Toolkit: hooks the driver into CRI-O for containers that request a GPU.
   - `<7>` Advertises `nvidia.com/gpu` as an allocatable node resource. Point `devicePlugin.config` at a ConfigMap to enable GPU time-slicing.
   - `<8>` GPU Feature Discovery: adds `nvidia.com/gpu.product`, `gpu.memory` and `gpu.count` labels.
   - `<9>` DCGM exporter: GPU utilisation, memory and temperature metrics for OpenShift monitoring.

1. Create the `ClusterPolicy`:

   ```bash
   oc apply -k manifests/00-gpu/clusterpolicy
   ```

   > [!NOTE]
   > If the cluster already has a `ClusterPolicy` (`oc get clusterpolicy`), do not create a second one. Review the existing one against the settings above instead, especially `upgradePolicy.podDeletion.deleteEmptyDir`.

1. Wait for the stack to become ready. The first driver build typically takes 5 to 15 minutes:

   ```bash
   oc wait clusterpolicy/gpu-cluster-policy --for=jsonpath='{.status.state}'=ready --timeout=30m
   ```

   While you wait, you can watch the pods come up in order: driver, then container toolkit, then
   device plugin, feature discovery and DCGM, then validator:

   ```bash
   oc get pods -n nvidia-gpu-operator
   ```

### Verify

- The `ClusterPolicy` reports `ready`, and every pod in `nvidia-gpu-operator` is `Running` or
  `Completed`.

## Exercise 5: Validate the GPU nodes

Validate from the bottom of the stack to the top, so that any failure points to the layer that
caused it.

1. **Hardware detected (NFD)**: the node has the NVIDIA PCI label (see Exercise 2).

1. **GPU described and allocatable**: GPU Feature Discovery labels and the device plugin's
   `nvidia.com/gpu` resource:

   ```bash
   oc get nodes -l nvidia.com/gpu.present=true -o custom-columns='NODE:.metadata.name,PRODUCT:.metadata.labels.nvidia\.com/gpu\.product,MEMORY_MiB:.metadata.labels.nvidia\.com/gpu\.memory,COUNT:.metadata.labels.nvidia\.com/gpu\.count,DRIVER:.metadata.labels.nvidia\.com/cuda\.driver-version\.full,ALLOCATABLE:.status.allocatable.nvidia\.com/gpu'
   ```

   ```text
   NODE                         PRODUCT     MEMORY_MiB   COUNT   DRIVER      ALLOCATABLE
   ip-10-0-9-152.ec2.internal   NVIDIA-L4   23034        1       580.82.07   1
   ```

1. **Operator self-tests**: the `nvidia-operator-validator` pod runs driver, toolkit, CUDA, and
   device-plugin checks on every GPU node. All four should be `Completed`:

   ```bash
   oc get pods -n nvidia-gpu-operator -l app=nvidia-operator-validator -o json \
     | jq -r '.items[] | "\(.spec.nodeName): " + ([.status.initContainerStatuses[] | "\(.name)=\(.state.terminated.reason // (.state|keys[0]))"] | join(" "))'
   ```

1. **Driver loaded**: run `nvidia-smi` inside the driver container:

   ```bash
   DRV=$(oc get pods -n nvidia-gpu-operator -o name | grep nvidia-driver-daemonset | head -1)
   oc exec -n nvidia-gpu-operator "$DRV" -c nvidia-driver-ctr -- nvidia-smi
   ```

   The output shows the driver version, the highest CUDA version it supports, and each GPU's memory
   and utilisation.

1. **A real workload**: schedule NVIDIA's CUDA `vectorAdd` sample, which requests one GPU:

   ```bash
   oc apply -f manifests/00-gpu/validation/cuda-vectoradd.yaml
   oc wait pod/cuda-vectoradd -n nvidia-gpu-operator --for=jsonpath='{.status.phase}'=Succeeded --timeout=5m
   oc logs pod/cuda-vectoradd -n nvidia-gpu-operator
   oc delete -f manifests/00-gpu/validation/cuda-vectoradd.yaml
   ```

   The log ends with `Test PASSED`. The pod needs a **free** GPU: if every GPU is already allocated, it
   stays `Pending`. In that case the validator's `cuda-validation` result from the previous step is
   your evidence.

1. **Monitoring (optional)**: in the OpenShift console, open **Observe -> Metrics** and query
   `DCGM_FI_DEV_GPU_UTIL` or `DCGM_FI_DEV_FB_USED` for per-GPU utilisation and memory.

### Verify

- Each GPU node reports `ALLOCATABLE` of 1 or more, the validator checks are all `Completed`,
  `nvidia-smi` lists the GPUs, and `vectorAdd` prints `Test PASSED`.

## Exercise 6 (Optional): NVIDIA H100 and Hopper GPUs

Skip this exercise unless your GPU nodes are NVIDIA H100s (or H200s). The stack from Exercises 1-4
supports Hopper as-is: the `v25.3` channel ships driver 580, well above the 525 minimum for H100,
and `kernelModuleType: auto` selects the open kernel modules NVIDIA recommends for Hopper. What
changes is how you validate, partition, and serve on these GPUs.

1. **Confirm the nodes are Hopper.** GPU Feature Discovery reports the architecture family and
   compute capability (9.0):

   ```bash
   oc get nodes -l nvidia.com/gpu.present=true -o custom-columns='NODE:.metadata.name,PRODUCT:.metadata.labels.nvidia\.com/gpu\.product,FAMILY:.metadata.labels.nvidia\.com/gpu\.family,COMPUTE:.metadata.labels.nvidia\.com/gpu\.compute\.major,COUNT:.metadata.labels.nvidia\.com/gpu\.count,MIG_CAPABLE:.metadata.labels.nvidia\.com/mig\.capable'
   ```

   Expect `FAMILY=hopper`, `COMPUTE=9`, `MIG_CAPABLE=true`, and a product such as
   `NVIDIA-H100-80GB-HBM3` (SXM), `NVIDIA-H100-PCIe` or `NVIDIA-H100-NVL`.

1. **8-GPU HGX systems: check NVLink and Fabric Manager.** On HGX H100 servers (for example AWS
   `p5.48xlarge`), the GPUs connect through NVSwitch, which needs the NVIDIA Fabric Manager. The GPU
   Operator's driver container detects the NVSwitches and starts Fabric Manager automatically; no
   `ClusterPolicy` change is needed. Until Fabric Manager is running, CUDA fails with
   `system not yet initialized` (error 802). Check the interconnect and Fabric Manager state:

   ```bash
   DRV=$(oc get pods -n nvidia-gpu-operator -o name | grep nvidia-driver-daemonset | head -1)
   oc exec -n nvidia-gpu-operator "$DRV" -c nvidia-driver-ctr -- nvidia-smi topo -m
   oc exec -n nvidia-gpu-operator "$DRV" -c nvidia-driver-ctr -- nvidia-smi -q | grep -A3 -i '^ *Fabric'
   ```

   In the topology matrix, `NV18` between every GPU pair means full NVLink connectivity. Each GPU
   should report Fabric `State: Completed` and `Status: Success`. PCIe H100 cards have no NVSwitch,
   so they show `SYS` or `PHB` paths and no Fabric Manager section.

1. **Optional: partition GPUs with MIG.** Multi-Instance GPU splits an H100 into as many as seven
   isolated slices, each with its own memory and compute. Use it to run several small models on one
   GPU with hard isolation. Layouts come from the operator's built-in `default-mig-parted-config`:

   | Layout (H100 80 GB) | Slices | Good for |
   |---|---|---|
   | `all-1g.10gb` | 7 x 10 GB | Many small models (around 3B parameters or fewer, 8-bit) |
   | `all-2g.20gb` | 3 x 20 GB | 7-8B models in FP8 |
   | `all-3g.40gb` | 2 x 40 GB | Gemma 4 26B-A4B FP8 (28.7 GB of weights) or 14B models |
   | `all-7g.80gb` | 1 x 80 GB | One full-size MIG instance (isolation without sharing) |
   | `all-balanced` | 2 x 1g.10gb + 1 x 2g.20gb + 1 x 3g.40gb | A mix of model sizes (requires the `mixed` strategy) |
   | `all-disabled` | None | Turn MIG off |

   H100 NVL (94 GB) uses its own sizes, such as `all-1g.12gb`, `all-3g.47gb` and `all-7g.94gb`. Set
   the strategy, then label the node with a layout:

   ```bash
   oc patch clusterpolicy gpu-cluster-policy --type merge \
     --patch-file manifests/00-gpu/mig/clusterpolicy-mig-patch.yaml
   oc label node <node> nvidia.com/mig.config=all-3g.40gb --overwrite
   oc get node <node> -L nvidia.com/mig.config,nvidia.com/mig.config.state -w   # wait for success
   ```

   With the `single` strategy, every slice is advertised as `nvidia.com/gpu`, so `all-3g.40gb` turns
   one H100 into an allocatable count of 2 and workloads need no change. With `mixed`, slices are
   advertised per profile (for example `nvidia.com/mig-3g.40gb`), and workloads must request that
   resource name.

   > [!WARNING]
   > Changing the layout makes MIG Manager evict every GPU pod on the node before it repartitions the GPU. Plan it as a maintenance operation.

1. **Serving on H100: use FP8, not FP4.** Hopper has native FP8 tensor cores but no native FP4,
   which arrived with Blackwell. The NVFP4 Gemma build used for 24 GB GPUs would fall back to the
   slower Marlin kernels on H100. The H100 overlay instead uses the catalog's FP8-dynamic build,
   `registry.redhat.io/rhai/modelcar-redhatai-gemma-4-26b-a4b-it-fp8-dynamic:3.0`. With 80 GB of
   memory it also raises the context to 32K tokens and allows 64 concurrent sequences. It requires
   `nvidia.com/gpu.family=hopper` nodes. After Module 3 has created the `vllm-cuda-runtime` in your
   project:

   ```bash
   oc apply -k manifests/04-vllm/gemma-4-26b-h100 -n rhoai-deploy
   oc wait inferenceservice/gemma-4-26b-a4b -n rhoai-deploy --for=condition=Ready --timeout=40m
   ```

   On a multi-GPU node, you can shard larger models across GPUs with tensor parallelism. Add
   `--tensor-parallel-size=N` to the vLLM arguments and request `nvidia.com/gpu: N`; the overlay
   contains a commented example.

1. **Multi-node training or inference (out of scope).** Using GPUDirect RDMA across nodes over
   InfiniBand or RoCE additionally needs the NVIDIA Network Operator and `driver.rdma.enabled: true`
   in the `ClusterPolicy`. This workshop does not cover it.

### Verify

- The nodes report `FAMILY=hopper`. On HGX systems, the GPUs show `NV18` links and Fabric
  `State: Completed`.
- If you enabled MIG, `nvidia.com/mig.config.state=success` and the node's allocatable
  `nvidia.com/gpu` matches the slice count.

## Troubleshooting

**Node stuck `SchedulingDisabled` after an operator update.** A new operator version rolled out a
new driver, and the upgrade controller could not remove a GPU pod that uses `emptyDir` volumes
(typically a model server). Check the node's upgrade state, allow the removal, and retry:

```bash
oc get nodes -L nvidia.com/gpu-driver-upgrade-state     # upgrade-failed?
oc patch clusterpolicy gpu-cluster-policy --type merge \
  -p '{"spec":{"driver":{"upgradePolicy":{"podDeletion":{"deleteEmptyDir":true}}}}}'
oc label node <node> nvidia.com/gpu-driver-upgrade-state=upgrade-required --overwrite
```

The operator then removes the pod, rebuilds the driver and uncordons the node. On a single-node
cluster, nothing new can schedule until that finishes.

**`CUDA error 803: system has unsupported display driver / cuda driver combination`.** The serving
image's CUDA version does not work with the node driver. Older images (for example CUDA 12.8
builds that load the bundled `/usr/local/cuda/compat` libraries) break on newer drivers. Use the
vLLM image from the RHOAI 3.5 `vllm-cuda-runtime-template` (CUDA 13). Alternatively,
pin the driver with `spec.driver.version` in the `ClusterPolicy`.

**No `nvidia.com/gpu` resource on a node that has a GPU.** Work up the stack: is there an NFD
`pci-*10de` label? Is the driver pod `Running` and `nvidia-smi` working? Are the device plugin pod
logs clean? Also check for an instance-type mismatch, such as a GPU MachineSet that is scaled to 0.

## Module summary

**What you accomplished:**

- Installed Node Feature Discovery and confirmed it labels NVIDIA GPU nodes
- Installed the NVIDIA GPU Operator on a pinned channel
- Configured the driver, container toolkit, device plugin, and monitoring with a `ClusterPolicy`
- Validated each layer, from the PCI label to a CUDA workload
- Learned the H100-specific options: Fabric Manager on HGX, MIG layouts, and FP8 serving

**Key takeaways:**

- The order matters: NFD labels the hardware, the GPU Operator acts on those labels, and the
  `ClusterPolicy` decides what gets deployed. Have all three ready before installing RHOAI.
- Pin the GPU Operator channel. An operator upgrade is also a driver upgrade, which cordons nodes
  and can break older CUDA images.
- Set `upgradePolicy.podDeletion.deleteEmptyDir: true` on clusters that run model servers.
- Match the model's number format to the GPU: FP8 on Hopper (H100/H200), NVFP4 on Blackwell, and a
  4-bit build with Marlin kernels on 24 GB Ada and Ampere cards (L4/A10).

**Next steps:**

Continue to [Module 1](module-01-install-connected.md) to install Red Hat OpenShift AI. After Module 3,
the **vLLM NVIDIA GPU ServingRuntime for KServe** template is available for GPU deployments, and
[Module 3](module-03-model-serving-platform.md) Exercise 6 creates the GPU hardware profiles
(`nvidia-gpu`, `nvidia-h100`) that the GPU model deployments use.

## References

- Red Hat product documentation:
  - [Specialized hardware and driver enablement](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html/specialized_hardware_and_driver_enablement/index) (Node Feature Discovery)
  - [Installing and uninstalling OpenShift AI Self-Managed](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/installing_and_uninstalling_openshift_ai_self-managed/index) (enabling NVIDIA GPUs)
- NVIDIA documentation:
  - [NVIDIA GPU Operator on Red Hat OpenShift](https://docs.nvidia.com/datacenter/cloud-native/openshift/latest/index.html)
  - [GPU driver upgrades](https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-driver-upgrades.html)
  - [MIG support in OpenShift](https://docs.nvidia.com/datacenter/cloud-native/openshift/latest/mig-ocp.html)
  - [NVIDIA Fabric Manager user guide](https://docs.nvidia.com/datacenter/tesla/fabric-manager-user-guide/index.html)

---

[← Getting Connected](getting-connected.md) | [Index](README.md) | [Module 1: Install (Connected) →](module-01-install-connected.md)
