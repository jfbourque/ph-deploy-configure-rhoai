<!-- GENERATED from content/modules/ROOT/pages/index.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# RHOAI 3.5 Deploy & Configure

Welcome to the **Red Hat OpenShift AI 3.5 Deploy & Configure** workshop. This hands-on lab takes you
end-to-end: from installing Red Hat OpenShift AI on OpenShift Container Platform through serving, governing, scaling, and observing large
language models — all on a **CPU-only** cluster, so you can complete every exercise without a GPU.

## What you'll learn

Across seven modules you will:

- **(Optional) Prepare NVIDIA GPU nodes**: Node Feature Discovery, the NVIDIA GPU Operator, driver configuration, and GPU validation (Module 0)
- **Install RHOAI** on a connected cluster, and mirror it for a disconnected / air-gapped install
- **Configure the model-serving platform** (KServe single-model serving + a vLLM runtime)
- **Serve a model with vLLM** and query it through the OpenAI-compatible API
- **Govern access with Models-as-a-Service** — subscriptions, API keys, and token rate limiting
- **Scale with distributed inference** using llm-d and the Workload Variant Autoscaler
- **Observe** vLLM engine metrics and MaaS token-usage telemetry
- **(Optional) Add a LiteLLM gateway** in front of the workshop models for model portability and fallback routing (Module 7)

## Understanding and navigating the workshop UI

The workshop interface lets you read instructions while working in your environment.

**Left panel**: Workshop instructions and content

**Right panel**: Embedded environment (OpenShift console, RHOAI dashboard, terminal)

**View modes** (top navigation):

- **Instructions**: Full-page instructions
- **Split**: Side-by-side (default)
- **Tabs**: Full-page environment

## Who this is for

OpenShift Container Platform/platform administrators and MLOps engineers who need a repeatable, verifiable path to stand up
and operate Red Hat OpenShift AI 3.5.

**Experience level**: Intermediate to advanced

**Estimated time**: 3-4 hours (modules are independent enough to run in a single sitting or across sessions)

## Prerequisites

- Cluster-admin on an OpenShift Container Platform 4.20-4.22+ cluster
- Ability to install operators: Red Hat Connectivity Link (Kuadrant/Authorino), cert-manager, Leader Worker Set
- No object storage required — model weights are pulled from public OCI modelcar images, and the
  MaaS PostgreSQL database is deployed in-cluster during Module 5

**Minimum requirements for running this lab**

| Option | Nodes | Per-node sizing | Notes |
|---|---|---|---|
| **1. SNO** (Single Node OpenShift) | 1 | 16 CPU x 64 GB RAM | Not sufficient for this lab - the RHOAI operators and workloads cannot all fit on a single node, even at this size. You can run the lab on a SNO, but you will need to use a larger node size. |
| **2. SNO + 1 Worker** (this lab) | 2 | 32 CPU x 128 GB RAM | The configuration used by this lab - one SNO control-plane node plus a single worker node, so operators and workloads have room to schedule. |
| **3. 3-Node HA cluster** | 3 | 32 CPU x 128 GB RAM | Fully supported HA option with the same per-node sizing, plus additional aggregate capacity. |

> [!IMPORTANT]
> This guide is a companion to — not a replacement for — the official
> [Red Hat OpenShift AI 3.5 documentation](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5).
> It provides opinionated Kustomize manifests and status gates to accelerate a hands-on deployment.

## A note on hardware and Technology Preview

- **CPU-only**: Every module runs without a GPU, using the `Granite-3.3-2B-Instruct` model.
  GPU-specific tuning is described conceptually and can be enabled later. If your cluster has NVIDIA
  GPUs, [Module 0](module-00-gpu-prerequisites.md) prepares them before RHOAI is installed.
- **Technology Preview**: Module 5 (vLLM-on-MaaS) exercises a Technology Preview feature, clearly
  flagged; APIs and behaviour may change and it is not supported for production use.
- **CPU vs GPU autoscaling**: Module 6 scales llm-d with the Custom Metrics Autoscaler (KEDA) on CPU,
  and covers the GPU-only Workload Variant Autoscaler as reference for a future GPU cluster.

## Let's get started!

Continue to [Getting Connected](getting-connected.md) to log in and verify your environment.

---

[Index](README.md) | [Getting Connected →](getting-connected.md)
