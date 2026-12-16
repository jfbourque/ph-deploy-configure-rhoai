<!-- Traduction française de docs/module-04-vllm-serving.md (source : content/modules/ROOT/pages/module-04-vllm-serving.adoc). Mettre à jour lorsque la version anglaise change. -->

# Module 4 : Service de modèles avec vLLM

vLLM est le runtime de service de LLM par défaut dans Red Hat OpenShift AI 3.5. Dans ce module, vous déployez un modèle
sur un cluster **uniquement CPU** et vous envoyez des requêtes d'inférence compatibles OpenAI — aucun GPU n'est nécessaire.

## Objectifs d'apprentissage

À la fin de ce module, vous serez en mesure de :

- Déployer `Granite-3.3-2B-Instruct` (nœud unique, sans ordonnanceur) sur le runtime vLLM
- Exposer le modèle sur une route externe authentifiée par jeton
- Envoyer une requête d'inférence authentifiée au point de terminaison compatible OpenAI
- Comparer les options de contrôle d'accès au modèle (interne, externe, authentification par jeton, gouverné/MaaS)
- Lire le YAML de l'`InferenceService` / du `ServingRuntime` pour comprendre les arguments de vLLM

## Prérequis

- La plateforme de service de modèles est configurée ([Module 3](module-03-model-serving-platform.md) terminé)
- Une connexion de stockage ou une URI pour le modèle

## Choisir le modèle CPU

L'atelier sert **Granite-3.3-2B-Instruct** par défaut. **Qwen2.5-0.5B-Instruct** est disponible comme
modèle CPU alternatif : les mêmes manifestes existent pour les deux, choisissez-en un et utilisez-le
dans les modules 4, 5 et 6.

|  | Granite-3.3-2B-Instruct (par défaut) | Qwen2.5-0.5B-Instruct (alternative) |
|---|---|---|
| Fournisseur / licence | IBM (États-Unis), Apache-2.0 | Alibaba Cloud, Apache-2.0 |
| Taille et ressources | 2B paramètres, ~5 Go de poids, demande de 4Gi / limite de 12Gi | 0,5B paramètre, ~1 Go de poids, demande de 2Gi / limite de 8Gi |
| Temps de réponse CPU (4 cœurs) | Quelques secondes pour les réponses courtes ; les réponses longues approchent le délai d'expiration de 30 s de la route | Environ 2 secondes pour les réponses courtes |
| Noms des ressources | `granite-33-2b`, `granite-33-2b-maas`, `granite-33-2b-llmd`, ... | `qwen25-05b`, `qwen25-05b-maas`, `qwen25-05b-llmd`, ... |
| Répertoires de manifestes | `04-vllm/granite-33-2b`, `05-maas/model`, `05-maas/subscription`, `06-llmd/service`, `06-llmd/maas-subscription`, `06-llmd/autoscaling-keda` | `04-vllm/qwen25-05b`, et les mêmes répertoires des modules 5 et 6 avec le suffixe `-qwen` (par exemple `05-maas/model-qwen`) |

Les commandes de cet atelier utilisent Granite-3.3-2B-Instruct. Pour utiliser Qwen à la place,
appliquez les répertoires `qwen` et remplacez `granite-33-2b` par `qwen25-05b` dans les noms de
ressources (par exemple `oc wait inferenceservice/qwen25-05b ...` et l'abonnement `qwen25-05b-demo`).
Vous pouvez aussi déployer les deux modèles côte à côte ; le catalogue MaaS les liste alors tous les deux.

> [!TIP]
> Le script d'installation (`scripts/install.sh`) choisit le modèle avec `CPU_MODEL=granite` (par défaut) ou `CPU_MODEL=qwen`.

## Exercice 1 : Déployer le modèle CPU

Déployez `Granite-3.3-2B-Instruct` en tant qu'`InferenceService` lié au runtime vLLM. Le manifeste ne demande que
du CPU et désactive l'ordonnanceur pour un service sur nœud unique. Il expose également le modèle de manière **sécurisée** :

- `networking.kserve.io/visibility: exposed` — KServe crée une route externe gérée (équivalent à
  cocher **Make deployed models available through an external route** dans le tableau de bord).
- `security.opendatahub.io/enable-auth: "true"` — cette route **exige un jeton bearer** (option
  **Require token authentication** du tableau de bord). ODH injecte un sidecar `kube-rbac-proxy` devant
  vLLM. Le manifeste crée aussi un `ServiceAccount` (`granite-33-2b-caller`) ainsi qu'un `Role`/`RoleBinding`
  lui accordant la seule permission vérifiée par le proxy — `get` sur cet `InferenceService` — afin que vous disposiez
  d'une identité pour effectuer les appels.

Vous retrouverez tous ces éléments dans l'exercice 3. Examinez les champs clés avant d'appliquer le manifeste :

1. Inspectez le manifeste :

   ```bash
   cat manifests/04-vllm/granite-33-2b/inferenceservice.yaml
   ```

   ```yaml
   apiVersion: serving.kserve.io/v1beta1
   kind: InferenceService
   metadata:
     name: granite-33-2b
     annotations:
       serving.kserve.io/deploymentMode: RawDeployment  # <1>
       security.opendatahub.io/enable-auth: "true"      # <2>
     labels:
       networking.kserve.io/visibility: exposed          # <3>
   spec:
     predictor:
       minReplicas: 1
       maxReplicas: 1
       model:
         modelFormat:
           name: vLLM
         runtime: vllm-cpu-x86-runtime                  # <4>
         storageUri: "oci://quay.io/.../granite-3.3-2b-instruct"  # <5>
         args:
           - "--max-model-len=8192"                      # <6>
           - "--max-num-seqs=8"                          # <7>
         env:
           - name: OMP_NUM_THREADS
             value: "4"                                  # <8>
           - name: VLLM_CPU_OMP_THREADS_BIND
             value: "0-3"                                # <9>
         resources:
           limits:
             cpu: "4"
             memory: 12Gi                                # <10>
   ```
   - `<1>` Mode Raw Deployment — KServe crée un Deployment standard (sans Knative).
   - `<2>` Injecte un sidecar `kube-rbac-proxy` ; chaque requête doit porter un jeton de ServiceAccount autorisé à effectuer `get` sur cet InferenceService.
   - `<3>` KServe crée et possède une Route externe à terminaison edge.
   - `<4>` Référence le modèle de ServingRuntime préinstallé `vllm-cpu-x86-runtime`.
   - `<5>` Image modelcar OCI contenant les poids du modèle — ni S3 ni PVC nécessaires.
   - `<6>` Limite la longueur de contexte. Sans cela, vLLM alloue un cache KV pour 32K jetons et tombe en OOM.
   - `<7>` Limite le nombre de séquences simultanées — borne la consommation mémoire et fait entrer les requêtes en file d'attente plus tôt (visible dans les métriques de profondeur de file KEDA du module 6).
   - `<8>` Aligne le nombre de threads OpenMP sur la limite CPU — évite la contention sur l'ensemble des cœurs de l'hôte.
   - `<9>` Lie les threads aux cœurs 0-3 (un seul nœud NUMA) pour un accès mémoire rapide.
   - `<10>` La mémoire est bornée par `--max-model-len` + le cache KV ; 12Gi suffisent pour le modèle 2B (~5 Go de poids bf16 plus le cache KV).

1. Appliquez le manifeste :

   ```bash
   oc apply -k manifests/04-vllm/granite-33-2b -n rhoai-deploy
   ```

   > [!TIP]
   > Vous utilisez Qwen ? Appliquez plutôt `manifests/04-vllm/qwen25-05b`, et utilisez `qwen25-05b` dans les commandes qui suivent.

1. Attendez que le modèle soit prêt :

   ```bash
   oc wait inferenceservice/granite-33-2b -n rhoai-deploy --for=condition=Ready --timeout=15m
   ```

### Vérification

- L'`InferenceService` indique `READY=True` :

  ```bash
  oc get inferenceservice granite-33-2b -n rhoai-deploy
  ```

Le modèle est déployé et à l'écoute. Envoyons maintenant votre première requête d'inférence authentifiée.

![Service du modèle CPU](../../content/modules/ROOT/assets/images/06-serving-cpu-model.png)

## Exercice 2 : Interroger l'API compatible OpenAI

1. Comme le modèle est exposé (exercice 1), `.status.url` correspond à la route HTTPS **externe**, joignable
   depuis le bastion. Elle exige un jeton : générez-en un pour le ServiceAccount `granite-33-2b-caller` et
   envoyez-le comme jeton bearer :

   ```bash
   URL=$(oc get inferenceservice granite-33-2b -n rhoai-deploy -o jsonpath='{.status.url}')
   # -> https://granite-33-2b-rhoai-deploy.apps.<cluster-domain>
   TOKEN=$(oc create token granite-33-2b-caller -n rhoai-deploy --duration=1h)
   curl -sk $URL/v1/completions \
     -H "Authorization: Bearer ${TOKEN}" \
     -H "Content-Type: application/json" \
     -d '{"model":"granite-33-2b","prompt":"Red Hat OpenShift AI is","max_tokens":16}' | jq .
   ```

   > [!TIP]
   > Pour utiliser plutôt le point de terminaison **interne** (dans le cluster), utilisez `.status.address.url` — il se résout en
   > `http://granite-33-2b-predictor.rhoai-deploy.svc.cluster.local:8080` et ne fonctionne que depuis un pod ou un
   > terminal dans le cluster, pas depuis le bastion.

   Une requête réussie renvoie la complétion du modèle :

   ![Interrogation du modèle CPU](../../content/modules/ROOT/assets/images/07-query-cpu-model.png)

> [!NOTE]
> La **première** requête après le démarrage du pod sert à préchauffer vLLM et peut prendre ~30 s ; si elle expire, relancez-la
> simplement. En régime établi, les réponses prennent quelques secondes. (Le manifeste aligne `OMP_NUM_THREADS` sur
> la limite CPU — sans cela, vLLM sursouscrit tous les cœurs de l'hôte, est bridé à ~0,5 jeton/s, et
> chaque réponse dépasse le délai d'expiration de 30 s de la route.)

### Vérification

- L'appel authentifié renvoie HTTP 200 avec le texte généré dans `choices[0].text`.
- La **même** requête sans en-tête `Authorization` renvoie **HTTP 401** :

  ```bash
  curl -sk -o /dev/null -w "%{http_code}\n" $URL/v1/models
  ```

Maintenant que vous avez appelé le modèle avec succès, voyons précisément où se situe ce déploiement dans l'éventail des options de contrôle d'accès — et pourquoi c'est important avant de passer en production.

## Exercice 3 : Comprendre les options de contrôle d'accès

La façon dont vous avez déployé le modèle dans l'exercice 1 n'est qu'un point sur un éventail. L'accès est contrôlé par deux
paramètres indépendants de l'`InferenceService` — la **visibilité** (route interne ou externe) et l'**authentification par jeton** (non authentifié ou protégé par RBAC) — que vous pouvez combiner modèle par modèle :

> [!NOTE]
> Ces deux paramètres sont orthogonaux. Vous pouvez exposer un modèle à l'extérieur sans exiger de jeton, ou garder un modèle authentifié accessible uniquement en interne. La combinaison choisie dans l'exercice 1 — externe **et** authentifié par jeton — est le bon choix par défaut pour tout modèle que vous ne voulez pas laisser grand ouvert.

| Niveau | Comment | Accessible par |
|---|---|---|
| **Interne uniquement** | Omettez le label `networking.kserve.io/visibility`. Seul le Service headless interne au cluster existe. | Pods / terminaux dans le cluster (via `.status.address.url`) |
| **Externe, non authentifié** | `networking.kserve.io/visibility: exposed` seulement. | **Quiconque** peut atteindre l'ingress du cluster — sans identifiants |
| **Externe + authentification par jeton** (ce que vous avez déployé) | `visibility: exposed` **et** `security.opendatahub.io/enable-auth: "true"`. | Appelants disposant d'un jeton bearer de ServiceAccount valide et autorisé par RBAC |
| **Gouverné (MaaS)** — [Module 5](module-05-maas-governance.md) | Republiez le modèle en tant que `LLMInferenceService` derrière la passerelle MaaS. | Utilisateurs disposant d'une **clé d'API** en libre-service, soumis à des **limites de débit** |

1. Inspectez ce que le manifeste a créé. KServe possède la `Route` externe (vous ne l'écrivez jamais vous-même),
   et l'activation de l'authentification a injecté un sidecar `kube-rbac-proxy` et configuré l'identité de l'appelant :

   ```bash
   # KServe-managed edge route + the external URL it points at
   oc get route -n rhoai-deploy -l inferenceservice-name=granite-33-2b
   oc get inferenceservice granite-33-2b -n rhoai-deploy -o jsonpath='{.status.url}{"\n"}'
   ```

   > [!NOTE]
   > La `data-science-gateway` du cluster sert d'entrée à l'interface du tableau de bord RHOAI et à la connexion OAuth — ce
   > n'est **pas** une passerelle d'inférence. MaaS provisionne sa propre `maas-default-gateway` pour le trafic
   > des modèles gouvernés.

1. Vérifiez les conteneurs du pod

   ```bash
   # The auth proxy runs alongside the vLLM container
   oc get pod -n rhoai-deploy -l serving.kserve.io/inferenceservice=granite-33-2b \
     -o jsonpath='{.items[0].spec.containers[*].name}{"\n"}'   # -> kserve-container kube-rbac-proxy ...
   ```

   > [!NOTE]
   > Le proxy autorise chaque requête au moyen d'une SubjectAccessReview pour
   > `get inferenceservices/granite-33-2b`. C'est pourquoi l'appelant a besoin du `Role`/`RoleBinding` — un jeton
   > seul (authentifié mais non autorisé) renvoie **HTTP 403**, et non 200. Pour exposer plutôt le modèle **sans**
   > authentification, définissez `security.opendatahub.io/enable-auth` sur `"false"` (ou supprimez-la) ; pour le rendre
   > accessible uniquement en interne, retirez le label `visibility`.

1. Vérifiez le ServiceAccount et le RoleBinding

   ```bash
   # The identity + RBAC that make a token acceptable
   oc get sa granite-33-2b-caller -n rhoai-deploy
   oc get rolebinding granite-33-2b-caller-inference-get -n rhoai-deploy
   ```

   > [!WARNING]
   > L'authentification par jeton protège le point de terminaison, mais il s'agit toujours d'une sécurité **par modèle et autogérée** : vous distribuez
   > des jetons de ServiceAccount, sans limitation de débit ni comptabilisation de l'utilisation. Pour un usage partagé ou en production,
   > il vous faut un accès **gouverné** — clés d'API en libre-service, abonnements et limites de débit en jetons sur
   > de nombreux modèles derrière une seule passerelle. C'est exactement ce qu'apporte le [Module 5](module-05-maas-governance.md)
   > avec Models-as-a-Service, et c'est là que l'accès externe devrait, à terme, être centralisé.

### Vérification

- La route existe, le pod comporte un conteneur `kube-rbac-proxy`, et le `ServiceAccount` ainsi que le
  `RoleBinding` sont présents — autrement dit, le modèle est joignable de l'extérieur **et** protégé par jeton.

## Exercice 4 (facultatif) : Inspecter les arguments du runtime vLLM

1. Inspectez le manifeste de l'`InferenceService` :

   ```bash
   oc get inferenceservice granite-33-2b -n rhoai-deploy -o yaml | less
   ```

1. Inspectez le manifeste du `ServingRuntime` :

   ```bash
   oc get servingruntime -n rhoai-deploy -o yaml | less
   ```

Observez les `args` de vLLM (par exemple `--max-model-len`, `--dtype`) et la façon dont le profil CPU omet les demandes
de ressources GPU.

![Arguments du runtime vLLM CPU](../../content/modules/ROOT/assets/images/08-vllm-cpu-runtime-args.png)

Vous trouverez la documentation upstream des **arguments du moteur vLLM** disponibles [ici](https://docs.vllm.ai/en/stable/configuration/engine_args/).

## Résumé du module

**Ce que vous avez accompli :**

- Déployé `Granite-3.3-2B-Instruct` sur vLLM CPU et vérifié que l'`InferenceService` a atteint l'état `Ready`
- Envoyé une requête d'inférence authentifiée au point de terminaison compatible OpenAI `/v1/completions`
- Examiné l'éventail complet des options de contrôle d'accès, de l'accès interne uniquement à l'authentification par jeton, jusqu'à MaaS gouverné

**Points clés à retenir :**

- KServe crée et gère la `Route` externe — vous la configurez au moyen d'annotations sur l'`InferenceService`, et non d'une ressource Route distincte
- Le sidecar `kube-rbac-proxy` applique l'autorisation à chaque requête via une SubjectAccessReview — un jeton valide ne suffit pas ; le ServiceAccount a besoin du `Role` RBAC correspondant
- L'authentification par jeton modèle par modèle convient aux déploiements isolés, mais l'accès gouverné (module 5) est la bonne destination pour les points de terminaison partagés ou de production

**Étapes suivantes :**

L'authentification par jeton protège le point de terminaison, mais vous laisse gérer les limites de débit et la comptabilisation de l'utilisation. Passez au [Module 5](module-05-maas-governance.md) pour ajouter Models-as-a-Service : clés d'API en libre-service, limites de débit par abonnement et télémétrie centralisée pour l'ensemble de vos modèles.

## Références

- Documentation produit Red Hat :
  - [Déploiement de modèles](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/deploying_models/index) (envoi de requêtes d'inférence)
  - [Gestion et surveillance des modèles](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/managing_and_monitoring_models/index)
  - [Configuration de votre plateforme de service de modèles](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/configuring_your_model-serving_platform/index) (ServingRuntime vLLM)
- Code de référence :
  - [vllm-project/vllm](https://github.com/vllm-project/vllm)


---

[← Module 3 : Plateforme de service de modèles](module-03-model-serving-platform.md) | [Sommaire](README.md) | [Module 5 : Gouvernance MaaS →](module-05-maas-governance.md)
