<!-- GENERATED from content/modules/ROOT/pages/08-cleanup.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# Cleanup

Remove the resources created during the workshop. Run the steps in reverse order of the modules so
dependencies are torn down cleanly.

## Remove workload resources

```bash
# Module 6 — llm-d + KEDA (Granite and, if used, Qwen)
oc delete -k manifests/06-llmd/autoscaling-keda -n rhoai-deploy --ignore-not-found
oc delete -k manifests/06-llmd/autoscaling-keda-qwen -n rhoai-deploy --ignore-not-found
oc delete -k manifests/06-llmd/maas-subscription --ignore-not-found
oc delete -k manifests/06-llmd/maas-subscription-qwen --ignore-not-found
oc delete -k manifests/06-llmd/service -n rhoai-deploy --ignore-not-found
oc delete -k manifests/06-llmd/service-qwen -n rhoai-deploy --ignore-not-found

# Module 5 — MaaS (subscription manifests pin their own namespaces, so no -n flag)
oc delete -k manifests/05-maas/telemetry --ignore-not-found
oc delete -k manifests/05-maas/subscription --ignore-not-found
oc delete -k manifests/05-maas/subscription-qwen --ignore-not-found
oc delete -k manifests/05-maas/subscription-gemma --ignore-not-found
oc delete -k manifests/05-maas/model-gemma -n rhoai-deploy --ignore-not-found

# Module 4 — vLLM model
oc delete -k manifests/04-vllm/granite-33-2b -n rhoai-deploy --ignore-not-found
oc delete -k manifests/04-vllm/qwen25-05b -n rhoai-deploy --ignore-not-found
```

Each `oc delete` prints the resource it removed, or is silently skipped by `--ignore-not-found` when
nothing remains — the teardown is idempotent and safe to re-run.

## Remove the project

```bash
oc delete project rhoai-deploy --ignore-not-found
```

## Remove the LiteLLM gateway (optional, Module 7)

```bash
oc delete -k manifests/07-litellm-qwen-gemma --ignore-not-found
```

This variant includes everything in the other ones, so it works whichever you applied. It removes the
`litellm` namespace and the `RoleBindings` in the workshop project. The MaaS API
keys created for LiteLLM expire on their own after 30 days. To revoke them now:

```bash
export HOST="https://maas.$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')"
for id in $(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys/search" \
    -H "Authorization: Bearer $(oc whoami -t)" -H "Content-Type: application/json" -d '{}' \
    | jq -r '.data[] | select(.status=="active" and (.name | startswith("litellm-"))) | .id'); do
  curl -sSk -X DELETE "${HOST}/maas-api/v1/api-keys/${id}" \
    -H "Authorization: Bearer $(oc whoami -t)" | jq -r '"revoked \(.name)"'
done
```

## Remove platform add-ons (optional)

> [!WARNING]
> Only remove the operators and RHOAI itself if this cluster was dedicated to the workshop.
> Deleting the `DataScienceCluster` removes all RHOAI components.

```bash
# MaaS database and gateway (delete whichever gateway mode you applied)
oc delete -k manifests/05-maas/gateway/clusterip --ignore-not-found
oc delete -k manifests/05-maas/gateway/loadbalancer --ignore-not-found
oc delete -k manifests/05-maas/postgres -n redhat-ods-applications --ignore-not-found

# Authorino service-CA trust (revert the volume mount, then remove the injected ConfigMaps)
oc patch authorino authorino -n kuadrant-system --type=merge \
  -p '{"spec":{"volumes":{"items":[]}}}' --ignore-not-found
oc delete -f manifests/05-maas/connectivity-link/authorino-service-ca-trust.yaml --ignore-not-found

# Serving-path + autoscaling operators (Leader Worker Set, JobSet, KEDA)
oc delete -f manifests/05-maas/serving-operators/operator-config.yaml --ignore-not-found
oc delete -k manifests/05-maas/serving-operators --ignore-not-found
oc delete -k manifests/06-llmd/operators --ignore-not-found

# Observability backend + the version-gap workarounds (COO, OpenTelemetry, Perses datasource)
oc delete -k manifests/05-maas/observability-datasource --ignore-not-found
oc delete secret prometheus-web-tls-ca -n redhat-ods-monitoring --ignore-not-found
oc delete -k manifests/05-maas/observability-operators --ignore-not-found

# User Workload Monitoring (reverts enableUserWorkload; shared with Module 6 KEDA scaling)
oc delete -k manifests/05-maas/uwm --ignore-not-found

# RHOAI (dedicated clusters only)
oc delete -k manifests/01-install/dsc --ignore-not-found
oc delete -k manifests/01-install/operator --ignore-not-found
```

## Remove the GPU stack (optional, Module 0)

Remove the GPU stack only if you installed it in Module 0, after deleting RHOAI and every
GPU workload. Deleting the `ClusterPolicy` unloads the NVIDIA driver from the nodes.

```bash
oc delete -f manifests/00-gpu/validation/cuda-vectoradd.yaml --ignore-not-found
oc delete -k manifests/00-gpu/hardware-profiles --ignore-not-found
oc delete -k manifests/00-gpu/clusterpolicy --ignore-not-found
oc delete -k manifests/00-gpu/gpu-operator --ignore-not-found
oc delete -k manifests/00-gpu/nfd-instance --ignore-not-found
oc delete -k manifests/00-gpu/nfd --ignore-not-found
```

## Verify

```bash
oc get project rhoai-deploy 2>/dev/null || echo "project removed"
```

- The workshop project is gone and no workshop workloads remain.

Thank you for completing the **RHOAI 3.5 Deploy & Configure** workshop!

---

[← Conclusion](07-conclusion.md) | [Index](README.md)
