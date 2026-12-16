<!-- Traduction française de docs/module-06-llmd-scaling.md (source : content/modules/ROOT/pages/module-06-llmd-scaling.adoc). Mettre à jour lorsque la version anglaise change. -->

# Module 6 : Mise à l'échelle de l'inférence distribuée (llm-d + KEDA)

Un service à réplique unique ne tient pas face à un trafic réel. Red Hat OpenShift AI 3.5 exécute l'inférence
distribuée avec **llm-d**, et ce module la met à l'échelle automatiquement avec le *Custom Metrics
Autoscaler* (KEDA) — en ajoutant des répliques à partir d'un signal d'inférence (la profondeur de file d'attente) plutôt que de métriques génériques
CPU/mémoire, et sans GPU. Le modèle est publié via la **passerelle MaaS** du
[Module 5](module-05-maas-governance.md) : le trafic de mise à l'échelle est donc gouverné et sa consommation de jetons
alimente la même télémétrie par abonnement — l'autoscaler bénéficie gratuitement de l'observabilité.

> [!NOTE]
> **Deux autoscalers, un même objectif.** Sur les clusters GPU, Red Hat OpenShift AI 3.5 propose le *Workload Variant
> Autoscaler (WVA)*, qui met llm-d à l'échelle à partir des signaux de cache KV et de file d'attente et crée en interne un
> `ScaledObject` KEDA pour vous. Cet atelier uniquement CPU pilote directement cette même couche KEDA. WVA est présenté
> à titre de référence GPU dans [Exercice 6 (Référence) : Workload Variant Autoscaler sur GPU](#exercice-6-référence--workload-variant-autoscaler-sur-gpu).

## Objectifs d'apprentissage

À la fin de ce module, vous serez en mesure de :

- Installer le Custom Metrics Autoscaler (les opérateurs de service llm-d proviennent du module 5)
- Déployer un modèle en tant que `LLMInferenceService` rattaché à la passerelle MaaS
- Le publier via MaaS avec un abonnement dédié à limite élevée pour les tests de charge
- Autoriser KEDA à lire les métriques d'inférence depuis la surveillance des charges de travail utilisateur
- Mettre le déploiement à l'échelle avec un `ScaledObject` KEDA piloté par la profondeur de file d'attente de vLLM
- Générer de la charge via la passerelle MaaS et observer un changement du nombre de répliques, en le corrélant avec les métriques
  de file d'attente et de cache KV — ainsi qu'avec la télémétrie de jetons par abonnement — qui l'ont déclenché
- Comprendre comment le Workload Variant Autoscaler fournit la même fonctionnalité sur GPU

## Prérequis

- La plateforme de service de modèles est activée ([Module 3](module-03-model-serving-platform.md))
- Models-as-a-Service est activé et la passerelle est en cours d'exécution ([Module 5](module-05-maas-governance.md)) — le
  `LLMInferenceService` de ce module se rattache à `maas-default-gateway` plutôt qu'à une passerelle
  d'inférence dédiée, de sorte que son trafic est gouverné et mesuré comme celui de tout autre modèle MaaS
- La surveillance des charges de travail utilisateur (User Workload Monitoring) est activée, afin que les métriques vLLM parviennent à Thanos
  ([Module 5, exercice 3](module-05-maas-governance.md)) — KEDA se base sur ces métriques pour la mise à l'échelle

## Exercice 1 : Installer le Custom Metrics Autoscaler

Les opérateurs de service natifs de la passerelle dont le `LLMInferenceService` de ce module a besoin — *Leader Worker
Set* et **JobSet** — ont été installés dans le [Module 5](module-05-maas-governance.md). Si vous avez sauté
le module 5, appliquez-les maintenant avec `oc apply -k manifests/05-maas/serving-operators` puis
`oc apply -f manifests/05-maas/serving-operators/operator-config.yaml` (voir le module 5, exercice 4).

Vous ajoutez ici le **Custom Metrics Autoscaler** (KEDA). Le manifeste crée uniquement un namespace,
un groupe d'opérateurs et un abonnement.

1. Appliquez l'abonnement :

   ```bash
   oc apply -k manifests/06-llmd/operators
   ```

1. Attendez que le CSV de l'opérateur atteigne l'état `Succeeded` :

   ```bash
   oc wait csv -n openshift-keda \
     -l operators.coreos.com/openshift-custom-metrics-autoscaler-operator.openshift-keda= \
     --for=create --timeout=5m
   oc wait csv -n openshift-keda \
     -l operators.coreos.com/openshift-custom-metrics-autoscaler-operator.openshift-keda= \
     --for=jsonpath='{.status.phase}'=Succeeded --timeout=5m
   ```

1. Activez KEDA en créant le `KedaController` (sa Custom Resource Definition (CRD) n'existe qu'une fois que le CSV ci-dessus est
   `Succeeded`, c'est pourquoi il est appliqué séparément de l'abonnement) :

   ```bash
   oc apply -f manifests/06-llmd/operators/kedacontroller.yaml
   oc rollout status deploy/keda-operator -n openshift-keda --timeout=5m
   ```

### Vérification

- Le CSV KEDA indique `Succeeded` et les pods du contrôleur KEDA et du metrics-apiserver sont
  `Running` :

  ```bash
  oc get csv -n openshift-keda | grep -Ei 'custom-metrics'
  oc get pods -n openshift-keda
  ```

KEDA étant en cours d'exécution, déployons le modèle qu'il va mettre à l'échelle.

## Exercice 2 : Déployer un LLMInferenceService

Déployez le modèle CPU en tant que `LLMInferenceService`, ce qui démarre l'Endpoint Picker (EPP) de llm-d
et les pods vLLM. Le manifeste comporte des annotations `prometheus.io/scrape` afin que la surveillance des charges de travail utilisateur
collecte la métrique de profondeur de file d'attente sur laquelle KEDA s'appuie.

Le `router` du service se rattache à la `maas-default-gateway` **existante** du module 5
(`scheduler: {}` démarre l'EPP et l'InferencePool, `route: {}` crée la HTTPRoute, et
`gateway.refs` la lie à cette passerelle) au lieu de mettre en place une passerelle `openshift-ai-inference`
dédiée. Cela permet de réutiliser un seul proxy Envoy — économisant du CPU sur un nœud unique — et place le modèle sous la
gouvernance MaaS : vous le publiez avec un abonnement dans l'exercice 3, et sa consommation de jetons alimente la
télémétrie du module 5.

Examinez les champs clés du `LLMInferenceService` avant de l'appliquer :

1. Inspectez le manifeste :

   ```bash
   cat manifests/06-llmd/service/llminferenceservice.yaml
   ```

   ```yaml
   apiVersion: serving.kserve.io/v1alpha1
   kind: LLMInferenceService
   metadata:
     name: granite-33-2b-llmd
   spec:
     model:
       uri: "oci://quay.io/.../granite-3.3-2b-instruct"  # <1>
       name: granite-33-2b-llmd                             # <2>
     # spec.replicas is intentionally OMITTED            <3>
     router:
       scheduler: {}                                    # <4>
       route: {}                                        # <5>
       gateway:
         refs:
           - name: maas-default-gateway                 # <6>
             namespace: openshift-ingress
     template:
       containers:
         - name: main
           args:
             - "--max-model-len=8192"                    # <7>
             - "--max-num-seqs=8"                        # <8>
           resources:
             limits:
               cpu: "4"
               memory: 12Gi                             # <9>
   ```
   - `<1>` Image modelcar OCI contenant les poids du modèle — récupérée au démarrage du pod.
   - `<2>` Le nom de modèle que vLLM sert sur `/v1/completions` et `/v1/chat/completions`. Il diffère volontairement du modèle du module 5 (`granite-33-2b`) afin que les deux génèrent des alias `publishers/` distincts et que leurs HTTPRoutes n'entrent pas en conflit sur la passerelle.
   - `<3>` `replicas` n'est **pas défini** afin que KEDA (exercice 4) puisse gérer le nombre de répliques. S'il est défini, le contrôleur KServe écrase la mise à l'échelle de KEDA à chaque réconciliation.
   - `<4>` Déploie l'Endpoint Picker (EPP) de llm-d — l'ordonnanceur sensible aux préfixes qui achemine les requêtes vers le worker vLLM optimal.
   - `<5>` Crée une HTTPRoute pour le modèle sur la passerelle.
   - `<6>` Se rattache à la passerelle MaaS existante (module 5) au lieu d'en créer une distincte.
   - `<7>` Limite la longueur de contexte du cache KV. Sans cela, vLLM alloue de la mémoire pour le contexte complet de 32K du modèle et tombe en OOM sur les nœuds CPU.
   - `<8>` Limite les séquences simultanées à 8 — les requêtes entrent plus tôt en file d'attente, ce qui fournit à KEDA un signal `num_requests_waiting` mesurable pour la mise à l'échelle.
   - `<9>` La mémoire est bornée par `--max-model-len` + la taille du cache KV. 12Gi suffisent pour le modèle 2B.

1. Appliquez le `LLMInferenceService` et observez le démarrage des pods :

   ```bash
   oc apply -k manifests/06-llmd/service -n rhoai-deploy
   oc get pods -n rhoai-deploy -w
   ```

   > [!TIP]
   > Vous utilisez Qwen (voir [Choisir le modèle CPU](module-04-vllm-serving.md#choisir-le-modèle-cpu)) ? Appliquez ici `manifests/06-llmd/service-qwen`, puis `manifests/06-llmd/maas-subscription-qwen` (exercice 3) et `manifests/06-llmd/autoscaling-keda-qwen` (exercice 4). Les ressources se nomment `qwen25-05b-llmd`, `qwen25-05b-llmd-demo` et `qwen25-05b-llmd-keda`.

   Dans le tableau de bord RHOAI, vous pouvez voir le modèle déployé.

   ![Déploiement du modèle LLM Inference](../../content/modules/ROOT/assets/images/28-llmd-inference-model.png)

1. Notez le nom du Deployment créé par KServe — l'autoscaler le cible dans l'exercice 4
   (valeur attendue : `granite-33-2b-llmd-kserve`). Exportez-le dès maintenant pour l'avoir sous la main :

   ```bash
   oc get deploy -n rhoai-deploy -l app.kubernetes.io/name=granite-33-2b-llmd,kserve.io/component=workload
   export DEPLOY_NAME=$(oc get deploy -n rhoai-deploy \
     -l app.kubernetes.io/name=granite-33-2b-llmd,kserve.io/component=workload \
     -o jsonpath='{.items[0].metadata.name}')
   echo "Target deployment: $DEPLOY_NAME"
   ```

   > [!NOTE]
   > **Le `LLMInferenceService` omet volontairement `spec.replicas`** afin que le `ScaledObject` KEDA de
   > l'exercice 4 puisse gérer le nombre de répliques. Le contrôleur llm-d de KServe ne cède le nombre de répliques du Deployment
   > de la charge de travail à un autoscaler externe que lorsque `spec.replicas` n'est pas défini ; l'apiserver attribue alors par défaut
   > la valeur `1` au Deployment lors de sa création, et KEDA effectue la mise à l'échelle à partir de là. Si vous **définissez** `spec.replicas`, le contrôleur
   > réécrit le nombre à chaque réconciliation et entre en conflit avec KEDA — les pods nouvellement ajoutés passent à `Terminating` et le
   > nombre revient à votre valeur fixe (la file d'attente se remplit, mais les répliques ne se maintiennent jamais). *N'ajoutez pas
   > `spec.replicas` à ce manifeste.* La forme `spec.scaling.wva`, réservée aux GPU ([Exercice 6 (Référence) : Workload Variant Autoscaler sur GPU](#exercice-6-référence--workload-variant-autoscaler-sur-gpu)), constitue l'alternative mutuellement exclusive.

### Vérification

- Le pod de l'Endpoint Picker (EPP) de llm-d et le ou les pods vLLM sont `Running` :

  ```bash
  oc get pods -n rhoai-deploy -l app.kubernetes.io/name=granite-33-2b-llmd
  ```

  ![Pod EPP de LLM Inference](../../content/modules/ROOT/assets/images/29-llmd-epp-pod.png)

- Le `LLMInferenceService` atteint `Ready=True` — sa HTTPRoute est acceptée par
  `maas-default-gateway` (un statut `WaitingForGateway` signifie ici que le router n'est pas rattaché à une
  passerelle en cours d'exécution ; vérifiez que la passerelle du module 5 est `Programmed`) :

  ```bash
  oc wait --for=condition=Ready llminferenceservice/granite-33-2b-llmd -n rhoai-deploy --timeout=15m
  oc get llminferenceservice granite-33-2b-llmd -n rhoai-deploy
  ```

Le modèle est servi derrière la passerelle. Publions-le maintenant via MaaS afin que le trafic du test de charge soit gouverné et mesuré.

## Exercice 3 : Publier le modèle de mise à l'échelle via MaaS

Le modèle est désormais servi derrière la passerelle MaaS, qui **refuse par défaut** — chaque requête doit porter une clé d'API
liée à un abonnement, sinon elle est rejetée avant même d'atteindre la file d'attente. Publiez le modèle et
attribuez-lui un budget afin que le test de charge de l'exercice 5 puisse librement remplir la file d'attente.

1. Appliquez les CR de gouvernance MaaS pour le modèle llm-d. Le principe reprend celui du module 5, exercice 5,
   mais avec une limite de jetons volontairement élevée :

   Examinez les manifestes :

   ```bash
   ls manifests/06-llmd/maas-subscription/
   ```

   ```yaml
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSModelRef
   metadata:
     name: granite-33-2b-llmd
     namespace: rhoai-deploy                # <1>
   spec:
     modelRef:
       kind: LLMInferenceService            # <2>
       name: granite-33-2b-llmd
   ---
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSSubscription
   metadata:
     name: granite-33-2b-llmd-demo
     namespace: models-as-a-service         # <3>
   spec:
     owner:
       groups:
         - name: system:authenticated:oauth
     tokenMetadata:
       costCenter: na                        # <4>
       organizationId: na
     modelRefs:
       - name: granite-33-2b-llmd
         namespace: rhoai-deploy
         tokenRateLimits:
           - limit: 5000000
             window: 1m                      # <5>
   ```
   - `<1>` Même namespace que le `LLMInferenceService` — le `MaaSModelRef` n'a pas de champ namespace dans son `modelRef` ; il doit donc se trouver dans le même namespace.
   - `<2>` `kind: LLMInferenceService` — et non `InferenceService`. Le catalogue MaaS en déduit le chemin du modèle sur la passerelle.
   - `<3>` `models-as-a-service` — le seul namespace dans lequel `maas-api` lit les abonnements.
   - `<4>` Les `tokenMetadata` fictives maintiennent la validité des expressions CEL de la TelemetryPolicy, afin que Limitador enregistre `authorized_hits` (sinon le tableau de bord Usage reste vide).
   - `<5>` 5 millions de jetons par minute — pratiquement illimité pour un petit modèle CPU. Contrairement au plafond de 100 jetons du module 5 (qui illustre la limitation de débit), cela permet au test de charge de remplir une file de requêtes sur laquelle KEDA peut s'appuyer, sans être bridé.

1. Appliquez les manifestes :

   ```bash
   oc apply -k manifests/06-llmd/maas-subscription
   ```

   Dans le tableau de bord RHOAI, vous pouvez voir l'abonnement MaaS créé.

   ![Abonnement MaaS de LLM Inference](../../content/modules/ROOT/assets/images/30-llmd-maas-subscription.png)

> [!NOTE]
> **Pourquoi un abonnement distinct à limite élevée ?** L'abonnement `granite-33-2b-demo` du module 5 est plafonné à
> 100 jetons par minute pour **illustrer** la limitation de débit (HTTP 429). Ce plafond briderait ce test de
> charge avant qu'une file de requêtes ne puisse se former. `granite-33-2b-llmd-demo` accorde un budget pratiquement illimité
> (5 000 000 jetons par minute) afin que le générateur de charge fasse monter `num_requests_waiting` et que KEDA
> puisse mettre à l'échelle **sans** bridage — tandis que Limitador continue de le mesurer, de sorte que la télémétrie des jetons
> reste alimentée. La démonstration de limitation de débit du module 5 n'est pas modifiée.

### Vérification

- Les trois ressources personnalisées MaaS sont `Active`/`Ready`, et le point de terminaison du modèle sur la passerelle est
  publié :

  ```bash
  oc get maasmodelref granite-33-2b-llmd -n rhoai-deploy
  # Query both kinds in one command with the type/name form; a bare
  # `oc get maassubscription NAME1 NAME2` would treat every argument as a MaaSSubscription name.
  oc get maassubscription/granite-33-2b-llmd-demo maasauthpolicy/granite-33-2b-llmd-auth -n models-as-a-service
  ```

Avec un abonnement à limite élevée en place, connectons KEDA à la métrique de profondeur de file d'attente et définissons les bornes de mise à l'échelle.

## Exercice 4 : Mise à l'échelle automatique avec KEDA

Accordez à KEDA un accès en lecture à la surveillance des charges de travail utilisateur, puis créez un `ScaledObject` qui met à l'échelle le
Deployment vLLM en fonction de la profondeur de file d'attente (`vllm:num_requests_waiting`) récupérée depuis Thanos.

Examinez le `ScaledObject` — c'est lui qui indique à KEDA **quand** et **jusqu'où** mettre à l'échelle :

1. Inspectez le manifeste :

   ```bash
   cat manifests/06-llmd/autoscaling-keda/scaledobject.yaml
   ```

   ```yaml
   apiVersion: keda.sh/v1alpha1
   kind: ScaledObject
   metadata:
     name: granite-33-2b-llmd-keda
   spec:
     scaleTargetRef:
       kind: Deployment
       name: granite-33-2b-llmd-kserve              # <1>
     minReplicaCount: 1                           # <2>
     maxReplicaCount: 4                           # <3>
     pollingInterval: 15                          # <4>
     cooldownPeriod: 60                           # <5>
     triggers:
       - type: prometheus
         metadata:
           serverAddress: https://thanos-querier  # <6>
           query: >-
             sum(vllm:num_requests_waiting
             {namespace="rhoai-deploy"})           # <7>
           threshold: "5"                          # <8>
         authenticationRef:
           name: ai-inference-keda-thanos          # <9>
   ```
   - `<1>` Le Deployment que KServe crée pour le `LLMInferenceService` (`<name>-kserve`).
   - `<2>` Ne jamais descendre en dessous de 1 — maintient le modèle chaud pour une réponse immédiate.
   - `<3>` 4 répliques au maximum (chacune nécessite jusqu'à 4 CPU + 12Gi — dimensionnez le nœud en conséquence).
   - `<4>` KEDA interroge la métrique toutes les 15 secondes.
   - `<5>` Une fois que la métrique repasse sous le seuil, KEDA attend 60 s avant de réduire le nombre de répliques — cela évite les oscillations en cas de trafic en rafales.
   - `<6>` Querier Thanos interne au cluster (port 9091, protégé par le contrôle d'accès basé sur les rôles (RBAC)).
   - `<7>` Somme de `vllm:num_requests_waiting` sur tous les pods vLLM du namespace — il s'agit de la profondeur de la file d'inférence. Les requêtes sont mises en file d'attente lorsque `--max-num-seqs` (8) est saturé.
   - `<8>` Mise à l'échelle lorsque la profondeur moyenne de file par réplique dépasse 5. Avec `--max-num-seqs=8` et une concurrence de 16, ~8 requêtes sont en attente → `ceil(8/5) = 2` répliques.
   - `<9>` `ClusterTriggerAuthentication` qui fournit un jeton de ServiceAccount disposant du RBAC `cluster-monitoring-view` — permet à KEDA de lire depuis Thanos.

1. Appliquez les ressources de mise à l'échelle automatique :

   ```bash
   oc apply -k manifests/06-llmd/autoscaling-keda
   ```

Cette seule commande crée :

- un ServiceAccount `keda-metrics-reader` (lié à `cluster-monitoring-view`) et un Secret contenant le jeton,
  dans `openshift-keda` ;
- une `ClusterTriggerAuthentication` (`ai-inference-keda-thanos`) qui transmet ce jeton à KEDA ; et
- un `ScaledObject` (`granite-33-2b-llmd-keda`) ciblant le Deployment `granite-33-2b-llmd-kserve`,
  avec `minReplicaCount: 1` et `maxReplicaCount: 4`.

> [!NOTE]
> Le `ScaledObject` cible `granite-33-2b-llmd-kserve`. Si la valeur de `$DEPLOY_NAME` obtenue à l'exercice 2 est différente, modifiez le manifeste avant de l'appliquer : `sed -i "s/granite-33-2b-llmd-kserve/$DEPLOY_NAME/g" manifests/06-llmd/autoscaling-keda/scaledobject.yaml`

### Vérification

- Le `ScaledObject` indique `READY=True` et crée un Horizontal Pod Autoscaler (HPA) sous-jacent :

  ```bash
  oc get scaledobject -n rhoai-deploy
  oc get hpa -n rhoai-deploy
  ```

  ![ScaledObject KEDA de LLM Inference](../../content/modules/ROOT/assets/images/31-llmd-scaled-object.png)

  Dans la console, vous pouvez voir le HPA créé.

  ![HPA de mise à l'échelle KEDA](../../content/modules/ROOT/assets/images/32-llmd-scale-hpa.png)

> [!NOTE]
> **Laissez au HPA une minute pour se remplir.** Le `ScaledObject` passe à `READY=True` presque immédiatement, mais
> le HPA qu'il crée affiche d'abord `TARGETS` à `<unknown>/5` et `REPLICAS 0` — l'adaptateur de métriques de KEDA
> n'a pas encore récupéré la métrique de profondeur de file depuis Thanos. Au bout de ~30 à 60 secondes, il indique une cible
> numérique (`0/5` pour un modèle inactif) et applique `minReplicaCount`, de sorte que `REPLICAS` passe à `1`. Un
> `<unknown>` persistant est normal pendant ce préchauffage ; s'il ne se résout jamais, vérifiez la
> `ClusterTriggerAuthentication` et la surveillance des charges de travail utilisateur configurées aux étapes précédentes. Attendez que la
> cible devienne numérique avant de générer de la charge :
>
> ```bash
> oc get hpa keda-hpa-granite-33-2b-llmd-keda -n rhoai-deploy -w
> ```

KEDA surveille la file d'attente. Donnons-lui de quoi surveiller.

## Exercice 5 : Générer de la charge et observer la mise à l'échelle

La charge passe par la passerelle MaaS : générez donc d'abord une clé d'API liée à l'abonnement à limite élevée
de l'exercice 3, puis déterminez le chemin du modèle sur la passerelle — selon la même procédure que dans le
[Module 5, exercice 6](module-05-maas-governance.md), mais en sélectionnant le modèle `granite-33-2b-llmd`.

1. Générez une clé d'API et déterminez le chemin du modèle sur la passerelle :

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
   export HOST="https://maas.${CLUSTER_DOMAIN}"
   export API_KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
     -H "Authorization: Bearer $(oc whoami -t)" \
     -H "Content-Type: application/json" \
     -d '{"name":"llmd-scale-key","expiresIn":"1h","subscription":"granite-33-2b-llmd-demo"}' | jq -r .key)
   # The gateway/maas-api may still be warming up, so the first /models call can return a transient
   # non-JSON body (jq errors with "Invalid numeric literal"). Retry until the llm-d model appears.
   # Use owned_by to pick the llm-d entry from the catalog.
   for attempt in $(seq 1 10); do
     MODEL_JSON=$(curl -sSk "${HOST}/maas-api/v1/models" -H "Authorization: Bearer ${API_KEY}")
     echo "$MODEL_JSON" | jq -e '[.data[]? | select(.owned_by | test("granite-33-2b-llmd"))][0]' >/dev/null 2>&1 && break
     echo "llm-d model not in catalog yet (attempt ${attempt}); retrying..."; sleep 3
   done
   # owned_by is "namespace/model-name"; the gateway path prefix is /namespace/model-name.
   # MODEL_NAME comes from the id field (publishers/.../models/<name>), which is the name
   # vLLM serves the model under.
   export MODEL_OWNED=$(echo "$MODEL_JSON" | jq -re '[.data[] | select(.owned_by | test("granite-33-2b-llmd"))][0].owned_by')
   export MODEL_NAME=$(echo "$MODEL_JSON" | jq -re '[.data[] | select(.owned_by | test("granite-33-2b-llmd"))][0].id' | sed 's|.*/||')
   export MODEL_PATH="/${MODEL_OWNED}"
   echo "Model: $MODEL_NAME  ->  ${HOST}${MODEL_PATH}"
   ```

   > [!NOTE]
   > **La première requête après le démarrage du modèle est lente — c'est normal.** Une réplique vLLM fraîchement démarrée (ou
   > fraîchement ajoutée par mise à l'échelle) a des caches froids : sa **première** complétion peut prendre ~30 secondes et
   > même dépasser le délai d'expiration par défaut de 30 s de la route de la passerelle et renvoyer `504`/`500`. Il s'agit d'un préchauffage
   > ponctuel, pas d'une panne : une fois le moteur chaud, les complétions sont renvoyées en ~2 secondes. Si votre premier
   > appel expire, relancez-le simplement — les requêtes suivantes (et la boucle de charge ci-dessous) sont rapides.

   > [!TIP]
   > Utilisez une charge **soutenue**, et non une rafale. Une rafale ponctuelle envoie toutes les requêtes en même temps et se vide avant que la collecte UWM (~30 s) et l'interrogation KEDA (15 s) ne puissent observer la file — la métrique ne franchit donc jamais le seuil et rien n'est mis à l'échelle. Le générateur ci-dessous maintient un nombre fixe de requêtes en cours pendant toute la durée, ce qui garde `num_requests_waiting` au-dessus du seuil du `ScaledObject` suffisamment longtemps pour que KEDA réagisse. Avec une concurrence de `16` face à `--max-num-seqs=8`, environ 8 requêtes restent en attente → le déploiement passe à 2 répliques (`ceil(8 / threshold 5)`). Augmentez la concurrence à `-c 32` pour vous rapprocher de `maxReplicaCount` (4).

1. Générez une charge concurrente soutenue via la passerelle. Nous exécutons le script de charge avec 32 workers pendant 300 s. Le script lit `HOST`, `MODEL_PATH`, `MODEL_NAME` et `API_KEY` depuis l'environnement que vous avez exporté ci-dessus (Python avec la bibliothèque standard uniquement, sans `pip install`) :

   ```bash
   python3 manifests/06-llmd/load/load-test.py -c 32 -d 300 > /tmp/llmd-load.log 2>&1 &
   ```

1. Observez le HPA piloter le nombre de répliques. Lorsque `num_requests_waiting` franchit le seuil, la valeur `TARGETS` du HPA
   dépasse `5` et `REPLICAS` augmente (jusqu'à `2` avec `-c 16`), puis revient à
   `minReplicaCount` (`1`) une fois la charge arrêtée et le délai de refroidissement de 60 s écoulé. Surveillez le HPA et le
   Deployment ensemble (suivez `/tmp/llmd-load.log` dans un autre terminal pour obtenir le décompte
   `ok`/`throttled`/`other` du générateur) :

   ```bash
   oc get hpa keda-hpa-granite-33-2b-llmd-keda -n rhoai-deploy -w
   ```

   ou surveillez directement le nombre de répliques du Deployment :

   ```bash
   oc get deploy granite-33-2b-llmd-kserve -n rhoai-deploy -w
   ```

   ![HPA de mise à l'échelle KEDA](../../content/modules/ROOT/assets/images/32-llmd-scale-hpa.png)

1. Corrélez l'événement de mise à l'échelle avec les métriques qui l'ont déclenché. Dans la console OpenShift Container Platform, sous
   **Observe -> Metrics** (https://console-openshift-console.apps.cluster.example.com/monitoring), superposez la profondeur de file et l'utilisation du cache KV
   avec le nombre de répliques sur la même fenêtre de temps :

   ```promql
   kserve_vllm:num_requests_waiting
   ```

   ```promql
   kserve_vllm:kv_cache_usage_perc
   ```

   Il s'agit des mêmes métriques de charges de travail utilisateur que KEDA lit depuis Thanos (activées dans le
   [Module 5, exercice 3](module-05-maas-governance.md)) ; le nombre de répliques augmente après que
   `num_requests_waiting` a franchi le seuil du `ScaledObject`.

1. Comme le trafic est passé par la passerelle MaaS, la charge apparaît également dans la télémétrie de jetons par abonnement
   du [Module 5, exercice 8](module-05-maas-governance.md) — sans aucune configuration supplémentaire. Exécutez
   cette requête sur l'abonnement llm-d (`limited_calls` reste à 0 ici, puisque la limite élevée n'est jamais
   dépassée) :

   ```promql
   increase(authorized_hits{subscription="granite-33-2b-llmd-demo"}[5m])
   ```

   ![Nombre de requêtes en attente KEDA](../../content/modules/ROOT/assets/images/33-llmd-num-wait-requests.png)

### Vérification

- Le nombre de répliques augmente sous la charge (jusqu'à `maxReplicaCount`) et redescend une fois la
  file vidée. Il peut falloir 5 à 10 minutes pour que le nombre de répliques revienne à un après l'arrêt de la charge.
- Vous pouvez identifier le franchissement du seuil `kserve_vllm:num_requests_waiting` qui a déclenché
  l'augmentation du nombre de répliques.
- `authorized_hits{subscription="granite-33-2b-llmd-demo"}` est non nul — le trafic de mise à l'échelle a été
  gouverné et mesuré par MaaS, et le modèle llm-d apparaît désormais dans les panneaux de télémétrie du module 5.

## Exercice 6 (Référence) : Workload Variant Autoscaler sur GPU

> [!NOTE]
> **Cet exercice est fourni à titre de référence uniquement — il ne peut pas être exécuté sur ce cluster uniquement CPU.** La CRD `VariantAutoscaling` n'est pas enregistrée ici (`spec.components.wva` est absent du `DataScienceCluster` de ce cluster). Lisez-le comme un guide pour les environnements équipés de GPU ; les exercices 1 à 5 ci-dessus constituent le parcours pratique.

Sur un cluster Red Hat OpenShift AI 3.5 équipé de GPU, le **Workload Variant Autoscaler (WVA)** est la
méthode recommandée pour mettre llm-d à l'échelle. Il lit l'utilisation du cache KV et la profondeur de file d'attente, et crée un
`ScaledObject` KEDA pour vous — le même moteur que vous avez piloté directement dans les exercices 3 et 4.

WVA **ne peut pas être exécuté sur cette version CPU** : le `DataScienceCluster` ne comporte ici aucun champ `spec.components.wva`,
la CRD `VariantAutoscaling` n'est donc jamais enregistrée, et WVA cible du matériel accéléré.
Les manifestes sont conservés à titre de guide pour les GPU :

- `manifests/06-llmd/autoscaling/dsc-wva-patch.yaml` — active WVA dans le `DataScienceCluster`
  (`spec.components.wva.managementState: Managed`).
- `manifests/06-llmd/autoscaling/variantautoscaling.yaml` — une CR `VariantAutoscaling` et (en
  commentaires) la forme privilégiée `LLMInferenceService.spec.scaling.wva.keda` avec une image GPU
  `vllm-cuda-rhel9` et un label d'accélérateur.

Sur un tel cluster, la procédure serait la suivante : activer WVA dans le DSC → déployer le `LLMInferenceService` avec
`spec.scaling.wva` (ou appliquer une CR `VariantAutoscaling`) → WVA crée automatiquement le `ScaledObject`.
Aucun `ScaledObject`, RBAC ou `ClusterTriggerAuthentication` n'est à écrire à la main.

## Résumé du module

**Ce que vous avez accompli :**

- Installé le Custom Metrics Autoscaler (KEDA) et déployé `Granite-3.3-2B-Instruct` en tant que `LLMInferenceService` rattaché à `maas-default-gateway`
- Publié le modèle via MaaS avec un abonnement à limite élevée et autorisé KEDA à lire les métriques de profondeur de file depuis la surveillance des charges de travail utilisateur
- Généré une charge concurrente soutenue via la passerelle, observé la mise à l'échelle des répliques, et corrélé l'événement de mise à l'échelle avec la profondeur de file de vLLM et la télémétrie de jetons par abonnement

**Points clés à retenir :**

- KEDA effectue la mise à l'échelle à partir de signaux d'inférence (profondeur de file) plutôt que de métriques génériques CPU/mémoire — `spec.replicas` doit rester **non défini** dans le `LLMInferenceService`, sinon le contrôleur llm-d entre en conflit avec KEDA et les répliques ne se maintiennent jamais
- Une charge soutenue est indispensable : une rafale ponctuelle se vide avant que la collecte UWM (~30 s) et l'interrogation KEDA (15 s) ne puissent observer la file — rien n'est mis à l'échelle
- Publier le modèle mis à l'échelle via MaaS combine mise à l'échelle automatique et gouvernance — le trafic du test de charge alimente la même télémétrie par abonnement que celle mise en place dans le module 5

**Étapes suivantes :**

Passez à la [Conclusion](07-conclusion.md) pour un récapitulatif de la plateforme complète que vous avez construite, puis au [Nettoyage](08-cleanup.md) pour la démanteler une fois terminé.

## Références

- Documentation produit Red Hat :
  - [Déployer des modèles avec l'inférence distribuée llm-d](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/deploy_models_using_distributed_inference_with_llm-d/index) (chapitre 7 — mise à l'échelle automatique)
  - [OpenShift Container Platform 4.22 — Charges de travail d'IA](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/ai_workloads/index) (Leader Worker Set)
  - [Opérateur Custom Metrics Autoscaler](https://docs.redhat.com/en/documentation/red_hat_openshift_container_platform/4.22/html/nodes/automatically-scaling-pods-with-the-custom-metrics-autoscaler-operator)
- Code de référence :
  - [llm-d/llm-d](https://github.com/llm-d/llm-d) (guide de mise à l'échelle automatique des charges de travail)


---

[← Module 5a : Modèles externes](module-05a-external-models.md) | [Sommaire](README.md) | [Module 7 : Passerelle LiteLLM (facultatif) →](module-07-litellm-gateway.md)
