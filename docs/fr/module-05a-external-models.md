<!-- Traduction française de docs/module-05a-external-models.md (source : content/modules/ROOT/pages/module-05a-external-models.adoc). Mettre à jour lorsque la version anglaise change. -->

# Module 5a : Modèles externes avec MaaS

La CRD `ExternalModel` vous permet d'exposer des API de LLM tierces — ou tout point de terminaison compatible OpenAI —
via la passerelle MaaS. Les modèles externes bénéficient de la même gestion des clés d'API, des mêmes limites de débit
par abonnement, de la même authentification et de la même télémétrie que les modèles servis localement.

Dans ce module, vous déployez **llm-katan**, un simulateur léger qui imite OpenAI, Anthropic,
Azure OpenAI, Bedrock et Vertex AI en mode écho. Il s'exécute entièrement dans le cluster — sans véritable clé d'API
ni accès Internet externe — ce qui en fait un support idéal pour apprendre le workflow des modèles externes
de Models-as-a-Service.

> [!IMPORTANT]
> **Technology Preview.** La prise en charge des modèles externes est une fonctionnalité en Technology Preview dans Red Hat OpenShift AI
> 3.5. Les API et le comportement peuvent changer.

## Prérequis

- [Module 5](module-05-maas-governance.md) terminé (passerelle MaaS en cours d'exécution, au moins un abonnement
  existant)
- `helm` v3 installé sur le bastion / l'hôte de l'atelier
- Le dépôt git de l'atelier cloné et le shell positionné à sa racine

## Objectifs d'apprentissage

- Comprendre le modèle de ressources des modèles externes de RHOAI 3.5
- Déployer et vérifier le simulateur llm-katan (mode écho, sans GPU)
- Publier les modèles du simulateur via la passerelle MaaS et les appeler avec une clé d'API
- Observer les cinq types de fournisseurs dans **Gen AI studio -> AI asset endpoints**

## Modèle de ressources (RHOAI 3.5+)

Un modèle externe dans RHOAI 3.5 nécessite six ressources :

| Ressource | Rôle |
|---|---|
| `Secret` | Stocke la clé d'API du fournisseur. Doit porter le label `inference.llm-d.ai/ipp-managed: "true"` pour que l'Inference Payload Processor (IPP) l'injecte dans les requêtes en amont. |
| `ExternalProvider` | Définit l'URL du point de terminaison du fournisseur, le type d'authentification et une référence au Secret contenant les identifiants. |
| `ExternalModel` | Associe le nom de modèle exposé aux clients au fournisseur, avec la configuration de routage (`apiFormat`, `path`, `targetModel`). |
| `MaaSModelRef` | Enregistre l'`ExternalModel` dans le catalogue MaaS afin qu'il apparaisse dans `/maas-api/v1/models`. |
| `MaaSAuthPolicy` | Accorde l'accès à des utilisateurs ou groupes spécifiques. |
| `MaaSSubscription` | Définit les limites de débit de jetons et la priorité de l'abonnement. |

Il existe deux façons de créer un modèle externe, correspondant à deux couches de CRD :

- **Haut niveau** `maas.opendatahub.io/ExternalModel` — une CR compacte (`provider`, `endpoint`,
  `targetModel`, `credentialRef`). Le contrôleur MaaS la développe en ressources de bas niveau
  `inference.opendatahub.io` `ExternalProvider` + `ExternalModel`, HTTPRoutes, Services et
  routage. C'est ce qu'utilisent quatre des cinq fournisseurs du simulateur.
- **Bas niveau** `inference.opendatahub.io` `ExternalProvider` + `ExternalModel` — créées directement.
  L'`ExternalProvider` dispose d'un objet `config` dédié pour les paramètres propres au fournisseur, et
  l'`ExternalModel` porte le `path` de requête, l'`apiFormat` et le `targetModel` pour chaque référence de fournisseur.

**Vertex AI nécessite la forme de bas niveau.** Son chemin de requête est un modèle —
`/v1/projects/{project}/locations/{location}/endpoints/{endpoint}/chat/completions` — dont les
espaces réservés sont résolus à partir de la `config` du fournisseur. La CRD `ExternalModel` de haut niveau n'a pas de champ `config`,
si bien que les espaces réservés resteraient non résolus et que la réconciliation du modèle échouerait.
`MaaSModelRef` se résout par `kind: ExternalModel` dans les deux cas, de sorte que la gouvernance (abonnement, politique d'authentification, limites de débit) est
identique pour les deux couches.

> [!NOTE]
> IPP (Inference Payload Processor) est déployé automatiquement dans `openshift-ingress` par RHOAI 3.5. Il traduit le format de chat OpenAI vers le format natif de chaque fournisseur avant de transmettre la requête au point de terminaison en amont.

## Exercice 1 : Déployer le simulateur llm-katan

Le chart Helm llm-katan déploie un pod de simulateur et crée des CR `ExternalProvider` + `ExternalModel`
pour chacun des cinq types de fournisseurs pris en charge. Le contrôleur ExternalModel crée ensuite les
HTTPRoutes et les Services qui les relient à `maas-default-gateway`.

Chaque `ExternalModel` référence un `Secret` contenant les identifiants. Ce secret doit porter le label
`inference.llm-d.ai/ipp-managed: "true"` pour que l'Inference Payload Processor (IPP) injecte la
clé d'API dans les requêtes en amont. Comme llm-katan est un simulateur écho, il ne valide pas les clés
d'API — une valeur factice suffit :

1. Examinez le modèle du chart :

   ```bash
   cat manifests/05-maas/llm-katan-simulator/templates/secrets.yaml
   ```

   ```yaml
   apiVersion: v1
   kind: Secret
   metadata:
     name: sim-openai                           # <1>
     namespace: llm-katan
     labels:
       inference.llm-d.ai/ipp-managed: "true"   # <2>
   type: Opaque
   stringData:
     api-key: "sim-fake-key"                    # <3>
   ```
   - `<1>` Le nom doit correspondre à `credentialRef.name` dans l'`ExternalModel`.
   - `<2>` Label obligatoire — IPP surveille les secrets portant ce label et injecte la valeur `api-key` dans l'en-tête `Authorization: Bearer` des requêtes en amont.
   - `<3>` N'importe quelle valeur non vide convient pour llm-katan. Pour un véritable fournisseur, il s'agirait de la vraie clé d'API (OpenAI, Anthropic, Azure, etc.).

1. Examinez le modèle de chart de l'`ExternalModel` de haut niveau. Le chart génère deux types de modèles
   externes — quatre fournisseurs utilisent l'`ExternalModel` maas de **haut niveau** ; `sim-openai` est présenté à titre
   d'exemple :

   ```bash
   cat manifests/05-maas/llm-katan-simulator/templates/external-models.yaml
   ```

   ```yaml
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: ExternalModel                    # <1>
   metadata:
     name: sim-openai
     namespace: llm-katan
     annotations:
       maas.opendatahub.io/tls: "false"
   spec:
     provider: openai                     # <2>
     targetModel: sim-openai              # <3>
     endpoint: sim.llm-katan.svc.cluster.local  # <4>
     credentialRef:
       name: sim-openai                   # <5>
   ```
   - `<1>` ExternalModel de haut niveau `maas.opendatahub.io` — le contrôleur MaaS le développe automatiquement en ExternalProvider + ExternalModel de bas niveau `inference.opendatahub.io`, HTTPRoutes, Services et DestinationRules.
   - `<2>` Format de transmission du fournisseur — IPP traduit la requête vers l'API native de ce fournisseur.
   - `<3>` Le nom du modèle servi en amont (par le simulateur).
   - `<4>` Service du simulateur dans le cluster. Le contrôleur MaaS crée un Service de type ExternalName qui achemine le trafic via le maillage Istio avec origination TLS.
   - `<5>` Secret contenant la clé d'API (avec le label `inference.llm-d.ai/ipp-managed: "true"` pour qu'IPP l'injecte dans les requêtes en amont).

1. Examinez le modèle de chart `MaaSModelRef` — chaque `ExternalModel` est publié via un
   **`MaaSModelRef`**, selon le même principe que les modèles servis localement au Module 5 :

   ```bash
   cat manifests/05-maas/llm-katan-simulator/templates/maasmodelrefs.yaml
   ```

   ```yaml
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSModelRef
   metadata:
     name: sim-openai
     namespace: llm-katan                 # <1>
   spec:
     modelRef:
       kind: ExternalModel                # <2>
       name: sim-openai
   ```
   - `<1>` Doit se trouver dans le même namespace que l'`ExternalModel`.
   - `<2>` `kind: ExternalModel` — se résout vers la variante maas de haut niveau ou vers la variante inference de bas niveau. La gouvernance (abonnement, politique d'authentification, limites de débit) fonctionne de manière identique pour les deux.

1. Examinez le modèle de chart `ExternalProvider` + `ExternalModel` de bas niveau. Vertex AI utilise
   directement les formes de **bas niveau** `inference.opendatahub.io` (voir la NOTE de la section sur le modèle
   de ressources ci-dessus pour en connaître la raison). Le même modèle de chart gère les formes de haut et de bas niveau —
   les fournisseurs disposant d'un bloc `config:` dans `values.yaml` génèrent la paire de bas niveau :

   ```yaml
   apiVersion: inference.opendatahub.io/v1alpha1
   kind: ExternalProvider                 # <1>
   metadata:
     name: sim-vertex-openai
     namespace: llm-katan
   spec:
     provider: vertex-openai
     endpoint: sim.simulator              # <2>
     auth:
       type: apikey
       secretRef:
         name: sim-vertex-openai
     config:                              # <3>
       project: sim-project
       location: us-central1
       endpoint: sim-endpoint
   ---
   apiVersion: inference.opendatahub.io/v1alpha1
   kind: ExternalModel                    # <4>
   metadata:
     name: sim-vertex-openai
     namespace: llm-katan
   spec:
     modelName: sim-vertex-openai
     externalProviderRefs:
       - ref:
           name: sim-vertex-openai
         targetModel: sim-vertex-openai
         apiFormat: openai-chat
         path: /v1/projects/{project}/locations/{location}/endpoints/{endpoint}/chat/completions  # <5>
         weight: 1
   ```
   - `<1>` ExternalProvider de bas niveau — un objet `config` dédié pour les paramètres propres au fournisseur.
   - `<2>` `sim.simulator` — l'hôte interne au maillage doté de la DestinationRule skip-verify (voir la NOTE sur les deux couches ci-dessus). Le contrôleur EP possède le Service généré et définit son `externalName` sur cette valeur.
   - `<3>` Valeurs de projet, d'emplacement et de point de terminaison qui résolvent les jetons `{placeholder}` du chemin de requête. Ce sont des valeurs factices pour le simulateur.
   - `<4>` ExternalModel de bas niveau — porte le chemin de requête, le format d'API et la référence au fournisseur.
   - `<5>` Le modèle de chemin — les espaces réservés sont résolus à partir de la `config` de l'ExternalProvider lors de la réconciliation.

1. Déployez le simulateur avec `helm template` redirigé vers `oc apply --server-side`. L'option
   `--server-side` est nécessaire, car le contrôleur ExternalModel crée à partir des CR
   ExternalModel des ressources (HTTPRoutes, Services) qui entreraient sinon en conflit avec la propriété
   des champs gérée par `helm install` :

   ```bash
   helm template sim manifests/05-maas/llm-katan-simulator --skip-crds \
     | oc apply --server-side --force-conflicts -f -
   ```

1. Le contrôleur `ipp-legacy-migration` migre chaque `ExternalModel` maas de haut niveau vers un
   `ExternalProvider` inference de bas niveau dont l'`endpoint` pointe vers le service brut du cluster
   (`sim.llm-katan.svc.cluster.local`). Cet hôte n'a pas de DestinationRule `insecureSkipVerify`,
   si bien que le certificat TLS autosigné du simulateur est rejeté. Modifiez les ExternalProviders migrés pour
   qu'ils utilisent `sim.simulator` — l'hôte interne au maillage qui porte la DR skip-verify :

   ```bash
   for model in openai anthropic azure-openai bedrock; do
     oc patch externalproviders.inference.opendatahub.io sim-${model} -n llm-katan \
       --type=merge -p '{"spec":{"endpoint":"sim.simulator"}}'
   done
   ```

   > [!NOTE]
   > Cette étape n'est pas nécessaire pour `sim-vertex-openai` — il est créé directement sous la forme d'un
   > `ExternalProvider` de bas niveau avec `endpoint: sim.simulator` dans le chart ; il utilise donc déjà
   > le chemin TLS fonctionnel.

1. Attendez que le simulateur démarre. Au premier démarrage, llm-katan est installé depuis PyPI (~60 s) :

   ```bash
   oc rollout status deployment/sim -n llm-katan --timeout=180s
   oc logs -n llm-katan deploy/sim --tail=5
   ```

   Dernière ligne de journal attendue : `LLM Katan ready on 0.0.0.0:8443` ou `GET /health HTTP/1.1 200 OK`

### Vérification

- Le pod du simulateur est `Running` et les cinq CR `ExternalModel` sont `Ready` :

  ```bash
  oc get pod -n llm-katan
  oc get externalmodel -n llm-katan
  oc get maasmodelref -n llm-katan
  ```
- Les modèles apparaissent dans le catalogue :

  ```bash
  export CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
  export HOST="https://maas.${CLUSTER_DOMAIN}"
  curl -sSk "${HOST}/maas-api/v1/models" \
    -H "Authorization: Bearer $(oc whoami -t)" | jq '[.data[].id]'
  ```

  Vous devriez voir `sim-openai`, `sim-anthropic`, `sim-azure-openai`, `sim-bedrock` et
  `sim-vertex-openai` dans la liste. Dans le tableau de bord RHOAI, les modèles doivent apparaître dans l'onglet **AI asset endpoints**.

  ![Modèles externes MaaS](../../content/modules/ROOT/assets/images/22-maas-llm-katan-models.png)

## Exercice 2 : Créer une clé d'API et appeler chaque fournisseur

1. Créez une clé limitée à l'abonnement du simulateur :

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
   export HOST="https://maas.${CLUSTER_DOMAIN}"
   export SIM_KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
     -H "Authorization: Bearer $(oc whoami -t)" \
     -H "Content-Type: application/json" \
     -d '{"name":"sim-key","expiresIn":"1h","subscription":"sim-models-subscription"}' | jq -r .key)
   echo "Simulator key: ${SIM_KEY:0:12}..."
   ```

1. Appelez chaque fournisseur. La passerelle MaaS prend en charge deux modes de routage :

   **Routage basé sur le corps (recommandé).** Envoyez toutes les requêtes à `${HOST}/v1/chat/completions` et
   indiquez le modèle dans le corps JSON — le même schéma compatible OpenAI que celui utilisé par les SDK et
   les frameworks applicatifs. La passerelle lit le champ `model` dans le corps de la requête
   et achemine celle-ci vers le bon backend :

   ```bash
   for model in sim-openai sim-anthropic sim-azure-openai sim-bedrock sim-vertex-openai; do
     echo "--- ${model} ---"
     curl -sSk "${HOST}/v1/chat/completions" \
       -H "Authorization: Bearer ${SIM_KEY}" \
       -H "Content-Type: application/json" \
       -d "{\"model\":\"${model}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}]}" \
       | jq -Rr '(fromjson? | .choices[0].message.content // .content[0].text) // .'
   done
   ```

   ![Modèles du simulateur MaaS LLM Katan](../../content/modules/ROOT/assets/images/23-maas-llm-katan-simluator.png)

   **Routage basé sur le chemin.** Encodez le modèle dans le chemin de l'URL sous la forme
   `${HOST}/<namespace>/<model>/v1/chat/completions`. C'est utile pour le débogage (chaque modèle
   possède une URL distincte), mais cela lie le client à l'organisation des namespaces du cluster :

   ```bash
   for model in sim-openai sim-anthropic sim-azure-openai sim-bedrock sim-vertex-openai; do
     echo "--- ${model} ---"
     curl -sSk "${HOST}/llm-katan/${model}/v1/chat/completions" \
       -H "Authorization: Bearer ${SIM_KEY}" \
       -H "Content-Type: application/json" \
       -d "{\"model\":\"${model}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}]}" \
       | jq -Rr '(fromjson? | .choices[0].message.content // .content[0].text) // .'
   done
   ```

   > [!NOTE]
   > Chaque fournisseur renvoie l'écho selon le schéma de réponse natif de sa propre API. Les fournisseurs
   > au format OpenAI (`sim-openai`, `sim-azure-openai`, `sim-bedrock`) renvoient le texte dans
   > `.choices[0].message.content`, tandis que `sim-anthropic` utilise la structure Anthropic Messages
   > (`.content[0].text`). Le filtre `jq` ci-dessus gère les deux cas et lit d'abord le corps
   > brut (`fromjson?`), de sorte qu'un corps d'erreur non JSON s'affiche sous forme de texte.

### Vérification

- Chaque fournisseur renvoie une réponse `200` contenant l'écho du message d'entrée.
- Les cinq modèles du simulateur apparaissent dans **Gen AI studio -> AI asset endpoints** dans le tableau de bord
  RHOAI.

  1. Ouvrez le tableau de bord en direct de llm-katan dans votre navigateur pour voir le détail des requêtes et réponses de chaque appel
     passé par le simulateur :

     ```bash
     export CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
     echo "https://sim-dashboard-llm-katan.${CLUSTER_DOMAIN}/dashboard"
     ```

     Vous devrez relancer la boucle curl ci-dessus pour voir le détail des requêtes et réponses dans le tableau de bord.

  1. Le tableau de bord affiche, par fournisseur, le nombre de requêtes, la consommation de jetons, les temps de réponse, ainsi qu'un
     flux d'événements en direct (via WebSocket) de chaque requête traitée par le simulateur. Il se met à jour en
     temps réel — relancez la boucle curl de l'exercice 2 et observez les compteurs augmenter. Vous pouvez consulter
     le détail de chaque requête en cliquant dessus dans le tableau de bord.

     Vous pouvez également interroger les statistiques par programmation :

     ```bash
     curl -sSk "https://sim-dashboard-llm-katan.${CLUSTER_DOMAIN}/stats" | jq .
     ```

     ![Tableau de bord MaaS LLM Katan](../../content/modules/ROOT/assets/images/24-maas-llm-katan-dashboard1.png)

     ![Détails du tableau de bord MaaS LLM Katan](../../content/modules/ROOT/assets/images/25-maas-llm-katan-dashboard2.png)

## Exercice 3 : Afficher les métriques du simulateur dans le tableau de bord d'observabilité

Le simulateur llm-katan expose des métriques Prometheus natives sur `/metrics`, sur le même
port que son API. Le chart déploie un `ServiceMonitor` portant le label
`monitoring.opendatahub.io/scrape: "true"`, qui est pris en compte par le Target Allocator du collecteur
OpenTelemetry data-science de RHOAI. Cheminement des métriques :

```
llm-katan pod /metrics  →  OTel collector (data-science)
  →  data-science Prometheus  →  data-science-prometheus-datasource (Perses)
```

1. Appliquez le manifeste du tableau de bord External Models (déployé en même temps que le chart, mais
   dans un namespace différent) :

   ```bash
   oc apply -f manifests/05-maas/perses-dashboard-external-models.yaml
   ```

1. Dans le tableau de bord RHOAI, accédez à **Observe & monitor → Dashboard**.
   Un nouvel onglet **External Models** apparaît à côté de Cluster, Models, LLM Traffic, etc.

   ![Tableau de bord External Models de MaaS LLM Katan](../../content/modules/ROOT/assets/images/49-llm-katan-external-model-dashboard.png)

1. Relancez la boucle curl de l'exercice 2 pour générer du trafic. Vous devriez voir :
   - **Lifetime requests** — nombre total de requêtes depuis le démarrage du simulateur (conservé lors des redémarrages du pod)
   - **Requests/s by provider** — répartition par fournisseur (`openai`, `anthropic`, `azure_openai`, `vertexai (openai-compat)`, `bedrock`)
   - **Token throughput** — débits de jetons de prompt et de complétion
   - **Avg response time** — moyenne glissante sur les 1000 dernières requêtes

Les compteurs de jetons de ce tableau de bord sont réinitialisés au redémarrage du pod. Pour un décompte durable des jetons
(qui survit aux redémarrages et est ventilé par clé d'API), utilisez l'onglet **Usage**, qui s'appuie sur
les compteurs d'abonnement Limitador de la passerelle MaaS.

> [!NOTE]
> **Pourquoi seulement quatre séries de fournisseurs ?**
>
> Le label `provider` des métriques du simulateur reflète le format de transmission que le simulateur reçoit réellement,
> et non le type de fournisseur MaaS déclaré dans l'`ExternalModel`. Les quatre fournisseurs de
> haut niveau (OpenAI, Anthropic, Azure OpenAI, Bedrock) atteignent tous le simulateur via la passerelle
> MaaS dans leurs formats de transmission respectifs — mais les appels Bedrock arrivent sur le point de terminaison
> `/v1/chat/completions` du simulateur au format OpenAI (la passerelle fait abstraction du format), si bien que
> le simulateur les classe comme `openai`. Seul `sim-vertex-openai` obtient son propre label
> (`vertexai (openai-compat)`), car il est créé en tant qu'`ExternalProvider` inference de
> bas niveau avec un chemin d'URL distinct que le simulateur reconnaît comme relevant de son gestionnaire
> Vertex AI. En pratique, la série `openai` représente donc le trafic combiné de `sim-openai` et de
> `sim-bedrock`.

### Limitations connues

> [!NOTE]
> **Les modèles externes apparaissent uniquement dans Usage — pas dans LLM Traffic / LLM Performance / Models**
>
> Dans le tableau de bord d'observabilité (**Observe & monitor → Dashboard**), les modèles du simulateur apparaissent
> dans l'onglet **Usage** (compteurs de jetons des abonnements MaaS, suivis au niveau de la passerelle), mais
> sont absents des onglets **LLM Traffic**, **LLM Performance** et **Models**. Ces onglets interrogent
> les métriques des pods KServe et vLLM (`kserve_vllm:*`, `inference_model_request_*`), qui n'existent que
> pour les charges de travail `LLMInferenceService` servies localement avec un sidecar vLLM. Les modèles du simulateur sont
> un serveur écho externe sans vLLM — aucune métrique de pod n'est donc collectée. Ce comportement est
> normal : **Usage** est l'endroit approprié pour observer la consommation des modèles externes.

## Récapitulatif du module

**Ce que vous avez accompli :**

- Vous avez déployé le simulateur écho llm-katan dans le cluster — un seul pod léger qui imite OpenAI, Anthropic, Azure OpenAI, Bedrock et Vertex AI, sans véritable clé d'API de fournisseur ni accès Internet externe
- Vous avez publié les modèles du simulateur dans le catalogue MaaS avec `MaaSModelRef`, un `MaaSSubscription` et une `MaaSAuthPolicy` — le même modèle de gouvernance que pour les modèles servis localement au Module 5
- Vous avez appelé chaque fournisseur via la passerelle MaaS avec une seule clé d'API, dans les deux modes de routage — basé sur le corps (modèle dans le corps JSON) et basé sur le chemin (modèle dans l'URL) — et observé dans les tableaux de bord le nombre de requêtes et la consommation de jetons par fournisseur

**Points clés à retenir :**

- Les modèles externes bénéficient d'une gouvernance identique à celle des modèles servis localement — clés d'API, abonnements, limites de débit et télémétrie sont tous appliqués au niveau de la passerelle MaaS, quel que soit l'endroit où le modèle s'exécute réellement
- Les identifiants du fournisseur sont transmis dans un `Secret` doté d'un label, que le processeur de charge utile injecte dans les requêtes en amont — remplacer le simulateur par un véritable fournisseur ne modifie que la valeur du Secret et le point de terminaison
- Dans RHOAI 3.5+, la CR `ExternalModel` de haut niveau `maas.opendatahub.io` se développe automatiquement en ressources fournisseur/modèle de bas niveau, mais Vertex AI nécessite la forme de bas niveau — son chemin de requête paramétré requiert une `config` de fournisseur pour laquelle la CRD de haut niveau n'a pas de champ
- La consommation des modèles externes apparaît dans l'onglet **Usage** du tableau de bord d'observabilité — les onglets **LLM Traffic** et **LLM Performance** interrogent les métriques des pods vLLM, que les modèles externes ne produisent pas

**Étapes suivantes :**

Pour orienter ce workflow vers un véritable fournisseur, remplacez la valeur factice du Secret par la vraie clé d'API et mettez à jour le point de terminaison — tout le reste (passerelle, gouvernance, télémétrie) reste inchangé. Passez au [Module 6](module-06-llmd-scaling.md) pour ajouter la mise à l'échelle automatique : déployez `Granite-3.3-2B-Instruct` en tant que `LLMInferenceService` llm-d et configurez un `ScaledObject` KEDA qui effectue la mise à l'échelle en fonction de la profondeur de la file d'attente vLLM.

## Références

- Documentation produit Red Hat :
  - [Gouverner l'accès aux LLM avec Models-as-a-Service](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/govern_llm_access_with_models-as-a-service/index) (modèles externes)
- Code de référence :
  - [redhat-et/llm-katan](https://github.com/redhat-et/llm-katan) (simulateur écho)
  - [opendatahub-io/models-as-a-service](https://github.com/opendatahub-io/models-as-a-service) (projet upstream)

---

[← Module 5 : Gouvernance MaaS](module-05-maas-governance.md) | [Sommaire](README.md) | [Module 6 : Mise à l'échelle avec llm-d →](module-06-llmd-scaling.md)
