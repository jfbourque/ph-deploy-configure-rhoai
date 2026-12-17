<!-- Traduction française de docs/08-cleanup.md (source : content/modules/ROOT/pages/08-cleanup.adoc). Mettre à jour lorsque la version anglaise change. -->

# Nettoyage

Supprimez les ressources créées pendant l'atelier. Exécutez les étapes dans l'ordre inverse des modules afin que
les dépendances soient supprimées proprement.

## Supprimer les ressources des charges de travail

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

Chaque `oc delete` affiche la ressource supprimée, ou est ignorée silencieusement grâce à `--ignore-not-found` lorsqu'il
ne reste rien — la suppression est idempotente et peut être relancée sans risque.

## Supprimer le projet

```bash
oc delete project rhoai-deploy --ignore-not-found
```

## Supprimer la passerelle LiteLLM (facultatif, Module 7)

```bash
oc delete -k manifests/07-litellm-qwen-gemma --ignore-not-found
```

Cette variante inclut tout le contenu des autres : elle convient donc quelle que soit celle que vous avez appliquée. Elle supprime le
namespace `litellm` et les `RoleBindings` du projet de l'atelier. Les clés d'API
MaaS créées pour LiteLLM expirent d'elles-mêmes au bout de 30 jours. Pour les révoquer dès maintenant :

```bash
export HOST="https://maas.$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')"
for id in $(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys/search" \
    -H "Authorization: Bearer $(oc whoami -t)" -H "Content-Type: application/json" -d '{}' \
    | jq -r '.data[] | select(.status=="active" and (.name | startswith("litellm-"))) | .id'); do
  curl -sSk -X DELETE "${HOST}/maas-api/v1/api-keys/${id}" \
    -H "Authorization: Bearer $(oc whoami -t)" | jq -r '"revoked \(.name)"'
done
```

## Supprimer les composants complémentaires de la plateforme (facultatif)

> [!WARNING]
> Ne supprimez les opérateurs et RHOAI lui-même que si ce cluster était dédié à l'atelier.
> La suppression du `DataScienceCluster` supprime tous les composants RHOAI.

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

## Supprimer la pile GPU (facultatif, Module 0)

Ne supprimez la pile GPU que si vous l'avez installée au Module 0, après avoir supprimé RHOAI et toutes les
charges de travail GPU. La suppression de la `ClusterPolicy` décharge le pilote NVIDIA des nœuds.

```bash
oc delete -f manifests/00-gpu/validation/cuda-vectoradd.yaml --ignore-not-found
oc delete -k manifests/00-gpu/hardware-profiles --ignore-not-found
oc delete -k manifests/00-gpu/clusterpolicy --ignore-not-found
oc delete -k manifests/00-gpu/gpu-operator --ignore-not-found
oc delete -k manifests/00-gpu/nfd-instance --ignore-not-found
oc delete -k manifests/00-gpu/nfd --ignore-not-found
```

## Vérification

```bash
oc get project rhoai-deploy 2>/dev/null || echo "project removed"
```

- Le projet de l'atelier a disparu et il ne reste aucune charge de travail de l'atelier.

Merci d'avoir suivi l'atelier **RHOAI 3.5 Deploy & Configure** !

---

[← Conclusion](07-conclusion.md) | [Sommaire](README.md)
