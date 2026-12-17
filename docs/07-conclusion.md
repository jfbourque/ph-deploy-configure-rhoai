<!-- GENERATED from content/modules/ROOT/pages/07-conclusion.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# Conclusion

Congratulations — you have deployed, configured, served, governed, scaled, and observed Red Hat OpenShift AI
3.5 end-to-end on a CPU-only cluster.

## What you accomplished

- **Module 1 — Install (Connected)**: Installed the RHOAI Operator and reached a `Ready`
  `DataScienceCluster`.
- **Module 2 — Install (Disconnected)**: Mirrored RHOAI with oc-mirror v2 and installed from a
  local `CatalogSource`, plus the Quay proxy pull-through cache alternative.
- **Module 3 — Model-Serving Platform**: Enabled KServe single-model serving and made the pre-installed
  vLLM CPU runtime available in your project.
- **Module 4 — Serving with vLLM**: Served `Granite-3.3-2B-Instruct` and queried it via the OpenAI-compatible API.
- **Module 5 — MaaS Governance** (Tech Preview): Governed access with subscriptions, API keys, and
  token rate limiting; enabled User Workload Monitoring and viewed vLLM engine metrics and MaaS
  per-subscription token telemetry.
- **Module 6 — Scaling llm-d + KEDA** (Tech Preview): Scaled distributed inference on vLLM queue depth with KEDA (CPU path), correlated the scale event with the metrics that drove it, and reviewed the Workload Variant Autoscaler as the equivalent GPU-path alternative.
- **Module 7 — LiteLLM gateway** (optional): Put an OpenAI-compatible LiteLLM proxy in front of the self-hosted and MaaS-governed models, and kept a client working through a model outage with fallback routing.

## Where to go next

- **Add GPU nodes**: prepare them with [Module 0](module-00-gpu-prerequisites.md) (NFD, the NVIDIA GPU Operator, and validation). The `vllm-cuda-rhel9` runtime template and hardware-profile hooks are already in place. Swap the CPU `InferenceService` for a GPU-enabled one and the Workload Variant Autoscaler (Exercise 6) is your scaling path.
- **Harden the disconnected pipeline** — add your internal registry credentials to `imageset-config.yaml` and mirror the full RHOAI + OCP platform payload for a from-scratch air-gap install (see the Module 2 references).
- **Promote Tech Preview features** — watch the RHOAI release notes for MaaS and llm-d reaching GA; the manifests in this workshop are already structured for that transition.

## Resources

- [Red Hat OpenShift AI 3.5 documentation](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5)
- [Govern LLM access with Models-as-a-Service](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/govern_llm_access_with_models-as-a-service/index)

Thank you for completing the workshop! Continue to [Cleanup](08-cleanup.md) to remove the lab
resources.

---

[← Module 7: LiteLLM Gateway (Optional)](module-07-litellm-gateway.md) | [Index](README.md) | [Cleanup →](08-cleanup.md)
