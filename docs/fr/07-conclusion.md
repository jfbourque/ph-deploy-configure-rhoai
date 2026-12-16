<!-- Traduction française de docs/07-conclusion.md (source : content/modules/ROOT/pages/07-conclusion.adoc). Mettre à jour lorsque la version anglaise change. -->

# Conclusion

Félicitations — vous avez déployé, configuré, servi, gouverné, mis à l'échelle et observé Red Hat OpenShift AI
3.5 de bout en bout sur un cluster CPU uniquement.

## Ce que vous avez accompli

- **Module 1 — Installation (connectée)** : vous avez installé l'opérateur RHOAI et obtenu un `DataScienceCluster`
  à l'état `Ready`.
- **Module 2 — Installation (déconnectée)** : vous avez mis RHOAI en miroir avec oc-mirror v2 et l'avez installé à partir d'une
  `CatalogSource` locale, et découvert l'alternative du cache pull-through de proxy Quay.
- **Module 3 — Plateforme de service de modèles** : vous avez activé le service mono-modèle KServe et rendu le runtime
  vLLM CPU préinstallé disponible dans votre projet.
- **Module 4 — Service de modèles avec vLLM** : vous avez servi `Granite-3.3-2B-Instruct` et l'avez interrogé via l'API compatible OpenAI.
- **Module 5 — Gouvernance MaaS** (Tech Preview) : vous avez gouverné l'accès avec des abonnements, des clés d'API et la
  limitation du débit de jetons ; vous avez activé User Workload Monitoring et consulté les métriques du moteur vLLM ainsi que la télémétrie
  de jetons MaaS par abonnement.
- **Module 6 — Mise à l'échelle avec llm-d + KEDA** (Tech Preview) : vous avez mis à l'échelle l'inférence distribuée en fonction de la profondeur de la file d'attente vLLM avec KEDA (parcours CPU), corrélé l'événement de mise à l'échelle avec les métriques qui l'ont déclenché, et étudié le Workload Variant Autoscaler comme alternative équivalente pour le parcours GPU.
- **Module 7 — Passerelle LiteLLM** (facultatif) : vous avez placé un proxy LiteLLM compatible OpenAI devant les modèles auto-hébergés et les modèles gouvernés par MaaS, et maintenu un client fonctionnel pendant une panne de modèle grâce au routage de repli.

## Pour aller plus loin

- **Ajoutez des nœuds GPU** : préparez-les avec le [Module 0](module-00-gpu-prerequisites.md) (NFD, le NVIDIA GPU Operator et la validation). Le modèle de runtime `vllm-cuda-rhel9` et les points d'accroche des profils matériels sont déjà en place. Remplacez l'`InferenceService` CPU par une version compatible GPU, et le Workload Variant Autoscaler (exercice 6) devient votre solution de mise à l'échelle.
- **Renforcez le pipeline déconnecté** — ajoutez les identifiants de votre registre interne à `imageset-config.yaml` et mettez en miroir l'intégralité de RHOAI ainsi que la charge utile de la plateforme OCP pour une installation air-gap à partir de zéro (voir les références du Module 2).
- **Adoptez les fonctionnalités en Technology Preview lors de leur passage en GA** — suivez les notes de version de RHOAI pour savoir quand MaaS et llm-d atteindront la disponibilité générale ; les manifestes de cet atelier sont déjà structurés pour cette transition.

## Ressources

- [Documentation de Red Hat OpenShift AI 3.5](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5)
- [Gouverner l'accès aux LLM avec Models-as-a-Service](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/govern_llm_access_with_models-as-a-service/index)

Merci d'avoir suivi cet atelier ! Passez à la page [Nettoyage](08-cleanup.md) pour supprimer les ressources
du lab.

---

[← Module 7 : Passerelle LiteLLM (facultatif)](module-07-litellm-gateway.md) | [Sommaire](README.md) | [Nettoyage →](08-cleanup.md)
