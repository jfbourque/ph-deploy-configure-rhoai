<!-- Traduction française de docs/module-07-litellm-gateway.md (source : content/modules/ROOT/pages/module-07-litellm-gateway.adoc). Mettre à jour lorsque la version anglaise change. -->

# Module 7 : Passerelle LiteLLM (facultatif)

Dans le Module 5, vous avez gouverné l'accès aux modèles avec Models-as-a-Service, la passerelle d'inférence intégrée à RHOAI.
Certaines équipes exécutent également **LiteLLM**, un proxy open source compatible OpenAI. LiteLLM offre aux applications
un point de terminaison et une API uniques pour de nombreux back ends : modèles vLLM auto-hébergés, fournisseurs externes tels
qu'OpenAI ou Gemini, et autres passerelles. Les applications choisissent un modèle par son nom et n'appellent jamais directement
l'API d'un fournisseur. C'est la **portabilité des modèles** : vous pouvez changer de back end ou en combiner plusieurs sans modifier
le code applicatif.

Dans ce module facultatif, vous déployez LiteLLM sur OpenShift Container Platform devant les modèles que vous avez déjà servis dans
cet atelier, et vous utilisez son routage de repli pour qu'une application continue de fonctionner lorsqu'un modèle
tombe en panne.

## Comment LiteLLM s'articule avec Models-as-a-Service

Les deux passerelles répondent à des problèmes différents et peuvent être combinées :

|  | Models-as-a-Service (Module 5) | LiteLLM (ce module) |
|---|---|---|
| Rôle | Gouvernance : abonnements, clés d'API en libre-service, limitation de débit en jetons, télémétrie d'utilisation | Portabilité : une API unique compatible OpenAI pour de nombreux back ends, avec repli et répartition de charge |
| Back ends | Ressources `LLMInferenceService` et `ExternalModel` sur le cluster | Tout point de terminaison compatible OpenAI, plus de 100 API de fournisseurs |
| Support | Fait partie de Red Hat OpenShift AI (Technology Preview) | Projet communautaire, non pris en charge par Red Hat |

Dans ce module, LiteLLM sert les modèles de l'atelier de deux manières :

- **Directement** : LiteLLM appelle, à l'intérieur du cluster, les points de terminaison `InferenceService` protégés par jeton du Module 4 (et le
  modèle GPU du Module 0, si vous l'avez déployé).
- **Via Models-as-a-Service** : LiteLLM appelle les modèles du Module 5 via la passerelle MaaS avec une clé d'API MaaS.
  Les abonnements, la limitation de débit et la télémétrie continuent de s'appliquer derrière LiteLLM.

| Nom du modèle LiteLLM | Back end | Chemin |
|---|---|---|
| `granite-33-2b` | `InferenceService` du Module 4 (CPU, modèle par défaut) | Direct, jeton de ServiceAccount |
| `qwen25-05b` | `InferenceService` du Module 4 (CPU, modèle alternatif) | Direct, jeton de ServiceAccount |
| `gemma-4-26b-a4b` | `InferenceService` GPU (Module 0 / overlay GPU) | Direct, jeton de ServiceAccount |
| `granite-33-2b-maas` | `LLMInferenceService` du Module 5 | Passerelle MaaS, clé d'API MaaS |
| `qwen25-05b-maas` | `LLMInferenceService` du Module 5 (modèle alternatif) | Passerelle MaaS, clé d'API MaaS |
| `gemma-4-26b-a4b-maas` | `LLMInferenceService` GPU du Module 5 (Exercice 10) | Passerelle MaaS, clé d'API MaaS |
| `ministral-3-14b`, `ministral-3-14b-maas` | Modèle GPU alternatif (Module 5, note de l'exercice 10) | Direct, ou passerelle MaaS |

Les entrées Qwen et Gemma sont **facultatives** : appliquez la variante qui correspond aux modèles que vous avez déployés.

| Répertoire | Entrées de modèles |
|---|---|
| `manifests/07-litellm` | Granite uniquement (par défaut) |
| `manifests/07-litellm-qwen` | Granite + Qwen, avec le repli de Granite vers Qwen utilisé à l'exercice 5 |
| `manifests/07-litellm-gemma` | Granite + Gemma (en direct et via MaaS) |
| `manifests/07-litellm-qwen-gemma` | Granite + Qwen + Gemma |
| `manifests/07-litellm-ministral` | Granite + Ministral 3 14B (modèle GPU alternatif, direct et via MaaS) |

La base contient les entrées Granite et les paramètres sous forme de fragments de configuration
(`manifests/07-litellm/config/`). Les variantes ajoutent les fragments Qwen et Gemma, ainsi que les `RoleBindings`
correspondants, via des composants kustomize (`manifests/07-litellm/components/`). Pour Ministral,
ajoutez `../07-litellm/components/ministral` à la liste `components` d'une variante. Un conteneur d'initialisation
assemble les fragments dans le fichier de configuration de LiteLLM. Dans une variante, l'entrée `-maas` d'un modèle
ne fonctionne que si vous avez aussi publié ce modèle via MaaS dans le Module 5. Appeler une entrée dont le back
end est absent renvoie une erreur.

## Prérequis

- Au moins un modèle du Module 4 est `Ready` (`granite-33-2b` ou `qwen25-05b`)
- Facultatif : Module 5 terminé, pour les entrées gouvernées `-maas`
- Accès sortant à `docker.litellm.ai` pour récupérer l'image LiteLLM (mettez-la en miroir sur un cluster
  déconnecté)

## Objectifs d'apprentissage

À la fin de ce module, vous serez en mesure de :

- Expliquer quand utiliser LiteLLM en complément de Models-as-a-Service
- Donner au ServiceAccount d'une passerelle l'accès aux points de terminaison `InferenceService` protégés par jeton
- Déployer LiteLLM sur OpenShift Container Platform avec une liste de modèles couvrant des back ends directs et gouvernés
- Appeler plusieurs modèles via un point de terminaison unique compatible OpenAI
- Configurer un routage de repli pour que les applications survivent à l'indisponibilité d'un modèle
- Utiliser l'interface d'administration LiteLLM pour émettre des clés virtuelles à portée limitée et consulter l'utilisation

## Exercice 1 : Donner à LiteLLM l'accès aux modèles

Les modèles du Module 4 exigent un jeton bearer autorisé à effectuer un `get` sur l'`InferenceService`
(`kube-rbac-proxy` le vérifie à chaque requête). LiteLLM dispose de son propre ServiceAccount, d'un jeton
de longue durée et d'un `RoleBinding` vers le `Role` existant de chaque modèle.

1. Examinez les manifestes d'identité et d'autorisations :

   ```bash
   cat manifests/07-litellm/serviceaccount.yaml manifests/07-litellm/rbac-models.yaml
   ```

   ```yaml
   apiVersion: v1
   kind: Secret
   metadata:
     name: litellm-model-token
     namespace: litellm
     annotations:
       kubernetes.io/service-account.name: litellm   # <1>
   type: kubernetes.io/service-account-token
   ---
   apiVersion: rbac.authorization.k8s.io/v1
   kind: RoleBinding
   metadata:
     name: litellm-granite-33-2b
     namespace: rhoai-deploy                          # <2>
   roleRef:
     apiGroup: rbac.authorization.k8s.io
     kind: Role
     name: granite-33-2b-inference-get                # <3>
   subjects:
     - kind: ServiceAccount
       name: litellm
       namespace: litellm
   ```
   - `<1>` Le contrôleur de jetons alimente ce Secret avec un jeton de longue durée pour le ServiceAccount `litellm`.
   - `<2>` Le binding se trouve dans le projet de l'atelier, à côté des modèles.
   - `<3>` Le `Role` créé par le Module 4 : `get` sur cet `InferenceService` précis. Les bindings Qwen et Gemma sont fournis avec leurs composants (`manifests/07-litellm/components/`).

1. Créez le namespace (les autres manifestes sont appliqués dans l'Exercice 3) :

   ```bash
   oc apply -f manifests/07-litellm/namespace.yaml
   ```

## Exercice 2 : Créer les secrets LiteLLM

LiteLLM a besoin d'une **clé maître**, que les clients envoient pour s'authentifier, et d'une clé d'API MaaS par
modèle gouverné. L'interface d'administration nécessite également une base de données PostgreSQL ; ses identifiants
sont stockés dans un second secret.

1. Créez le secret. Les clés d'API MaaS sont valides 90 jours au maximum ; cet exemple utilise 30 jours (`720h`) :

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')
   export HOST="https://maas.${CLUSTER_DOMAIN}"
   maas_key() {
     curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
       -H "Authorization: Bearer $(oc whoami -t)" -H "Content-Type: application/json" \
       -d "{\"name\":\"litellm-$1\",\"expiresIn\":\"720h\",\"subscription\":\"$1\"}" | jq -r '.key // empty'
   }
   oc create secret generic litellm-secrets -n litellm \
     --from-literal=LITELLM_MASTER_KEY="sk-litellm-$(openssl rand -hex 16)" \
     --from-literal=MAAS_API_KEY="$(maas_key granite-33-2b-demo)" \
     --from-literal=MAAS_QWEN_API_KEY="$(maas_key qwen25-05b-demo)" \
     --from-literal=MAAS_GEMMA_API_KEY="$(maas_key gemma-4-26b-a4b-demo)"
   ```

   > [!NOTE]
   > Si vous avez ignoré le Module 5, ou si vous n'y avez pas publié un modèle, la clé correspondante est vide. Les entrées directes fonctionnent toujours.

1. Créez le secret de la base de données. Le même mot de passe aléatoire est utilisé dans les paramètres PostgreSQL et
   dans le `DATABASE_URL` de LiteLLM :

   ```bash
   DB_PASSWORD=$(openssl rand -hex 16)
   oc create secret generic litellm-db -n litellm \
     --from-literal=POSTGRESQL_USER=litellm \
     --from-literal=POSTGRESQL_PASSWORD="${DB_PASSWORD}" \
     --from-literal=POSTGRESQL_DATABASE=litellm \
     --from-literal=DATABASE_URL="postgresql://litellm:${DB_PASSWORD}@litellm-db.litellm.svc.cluster.local:5432/litellm"
   ```

### Vérification

- `litellm-secrets` contient quatre clés et `litellm-db` contient quatre clés :

  ```bash
  oc get secret litellm-secrets litellm-db -n litellm -o json | jq -r '.items[] | "\(.metadata.name): \(.data | keys | join(", "))"'
  ```

## Exercice 3 : Configurer et déployer LiteLLM

1. Examinez les fragments de configuration : la base dans `manifests/07-litellm/config/`, et les composants Qwen et
   Gemma dans `manifests/07-litellm/components/`. L'extrait ci-dessous combine des entrées de la base
   et du composant Qwen :

   ```bash
   cat manifests/07-litellm/config/*.yaml manifests/07-litellm/components/qwen/*0-*.yaml
   ```

   ```yaml
   model_list:
     - model_name: granite-33-2b                                  # <1>
       litellm_params:
         model: openai/granite-33-2b                              # <2>
         api_base: https://granite-33-2b-predictor.rhoai-deploy.svc.cluster.local:8443/v1  # <3>
         api_key: os.environ/LOCAL_MODEL_TOKEN                    # <4>
     - model_name: granite-33-2b-maas
       litellm_params:
         model: openai/granite-33-2b
         api_base: https://maas.${CLUSTER_DOMAIN}/rhoai-deploy/granite-33-2b-maas/v1  # <5>
         api_key: os.environ/MAAS_API_KEY
   router_settings:
     fallbacks:
       - granite-33-2b: ["qwen25-05b"]                            # <6>
     num_retries: 0
     timeout: 45
     allowed_fails: 0
     cooldown_time: 60
   general_settings:
     master_key: os.environ/LITELLM_MASTER_KEY                    # <7>
   ```
   - `<1>` Le nom que les clients utilisent dans le champ `model`.
   - `<2>` `openai/` indique à LiteLLM que le back end parle l'API OpenAI (c'est le cas de vLLM). Après la barre oblique vient le nom du modèle servi, qui correspond au nom de l'`InferenceService`.
   - `<3>` Le point de terminaison `kube-rbac-proxy` interne au cluster (`.status.address.url` de l'`InferenceService`). Il utilise un certificat de la CA de service OpenShift (service-CA).
   - `<4>` Le jeton du ServiceAccount de l'Exercice 1, injecté sous forme de variable d'environnement.
   - `<5>` Routage MaaS basé sur le chemin. `${CLUSTER_DOMAIN}` est renseigné avec `envsubst` lors de l'application.
   - `<6>` Portabilité des modèles (variante Qwen uniquement) : si `granite-33-2b` échoue, LiteLLM répond à partir de `qwen25-05b` (Exercice 5).
   - `<7>` Chaque requête client doit comporter cette clé.

1. Déployez LiteLLM avec la variante qui correspond à vos modèles (voir le tableau en haut de ce
   module). Le conteneur d'initialisation du Deployment assemble la configuration et construit un bundle de CA unique
   à partir du bundle de confiance du cluster (CA publiques, pour le nom d'hôte MaaS) et de la CA de service OpenShift
   (pour les points de terminaison `InferenceService`) :

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')
   LITELLM_DIR=manifests/07-litellm        # or -qwen, -gemma, -qwen-gemma
   oc kustomize ${LITELLM_DIR} | envsubst '${CLUSTER_DOMAIN}' | oc apply -f -
   oc rollout status deploy/litellm -n litellm --timeout=5m
   ```

   Les fragments de configuration sont générés sous forme de `ConfigMap` dont le nom porte un hachage du contenu
   (`litellm-config-<hash>`) : appliquer une configuration modifiée redémarre donc automatiquement le proxy.

### Vérification

- Le pod est à l'état `Running`, et la Route répond `401` sans clé :

  ```bash
  oc get pods -n litellm
  export LITELLM_URL="https://$(oc get route litellm -n litellm -o jsonpath='{.spec.host}')"
  curl -sS -o /dev/null -w "%{http_code}\n" "${LITELLM_URL}/v1/models"
  ```

## Exercice 4 : Appeler les modèles via un point de terminaison unique

1. Listez les modèles servis par LiteLLM :

   ```bash
   export LITELLM_KEY=$(oc get secret litellm-secrets -n litellm -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)
   curl -sS "${LITELLM_URL}/v1/models" -H "Authorization: Bearer ${LITELLM_KEY}" | jq -r '.data[].id'
   ```

1. Envoyez la même requête à chaque modèle. Seule la valeur de `model` change :

   ```bash
   for m in $(curl -sS "${LITELLM_URL}/v1/models" -H "Authorization: Bearer ${LITELLM_KEY}" | jq -r '.data[].id'); do
     echo "--- ${m}"
     curl -sS -m 120 "${LITELLM_URL}/v1/chat/completions" \
       -H "Authorization: Bearer ${LITELLM_KEY}" -H "Content-Type: application/json" \
       -d "{\"model\":\"${m}\",\"messages\":[{\"role\":\"user\",\"content\":\"In one sentence, what is OpenShift?\"}],\"max_tokens\":40}" \
       | jq -r '.choices[0].message.content // .error.message'
   done
   ```

   La boucle appelle chaque modèle configuré dans LiteLLM ; les modèles dont le back end n'est pas déployé
   renvoient une erreur. Les appels `-maas` passent par la
   passerelle MaaS : ils sont donc décomptés de la limite de jetons de l'abonnement (100 jetons par minute dans le
   Module 5). Des appels répétés renvoient un `429` de MaaS, que LiteLLM transmet tel quel.

### Vérification

- Chaque modèle déployé répond via `${LITELLM_URL}`, et le champ `model` de la réponse indique le
  modèle qui l'a servie.

## Exercice 5 : Portabilité des modèles avec le repli

Les variantes Qwen (`manifests/07-litellm-qwen` et `-qwen-gemma`) redirigent les requêtes `granite-33-2b` vers
`qwen25-05b` lorsque Granite échoue. Arrêtez Granite et observez un client inchangé continuer à fonctionner. Cet
exercice nécessite les deux modèles du Module 4 et une variante Qwen appliquée.

1. Arrêtez l'`InferenceService` Granite (l'action **Stop** du tableau de bord utilise la même annotation) :

   ```bash
   oc annotate inferenceservice granite-33-2b -n rhoai-deploy serving.kserve.io/stop=true --overwrite
   oc wait --for=delete pod -l serving.kserve.io/inferenceservice=granite-33-2b -n rhoai-deploy --timeout=3m
   ```

1. Appelez `granite-33-2b` deux fois, et regardez quel modèle a répondu :

   ```bash
   for i in 1 2; do
     curl -sS -m 120 -o /tmp/r.json -w "HTTP %{http_code} in %{time_total}s, " "${LITELLM_URL}/v1/chat/completions" \
       -H "Authorization: Bearer ${LITELLM_KEY}" -H "Content-Type: application/json" \
       -d '{"model":"granite-33-2b","messages":[{"role":"user","content":"Say hello in five words."}],"max_tokens":20}'
     jq -r '"answered by: \(.model)"' /tmp/r.json
   done
   ```

   Les deux appels réussissent et reçoivent une réponse de `qwen25-05b`. Le premier peut prendre jusqu'à environ 45 secondes :
   LiteLLM attend l'expiration de son `timeout` par tentative sur la connexion qu'il maintient encore vers l'ancien pod Granite,
   puis bascule sur le repli. Après cet échec, Granite est en **période de refroidissement (cooldown)** pendant 60 secondes : le second appel est donc
   dirigé directement vers Qwen, en une seconde ou deux.

1. Redémarrez Granite. Une fois le refroidissement écoulé, les requêtes `granite-33-2b` sont de nouveau servies par
   Granite :

   ```bash
   oc annotate inferenceservice granite-33-2b -n rhoai-deploy serving.kserve.io/stop-
   oc wait inferenceservice/granite-33-2b -n rhoai-deploy --for=condition=Ready --timeout=10m
   ```

> [!IMPORTANT]
> Sur AWS et les autres clouds, le load balancer placé devant le routeur OpenShift coupe les connexions qui n'envoient aucune donnée pendant 60 secondes, quelle que soit l'annotation de timeout de la Route. C'est pourquoi la configuration utilise `num_retries: 0` et un `timeout` de 45 secondes, afin que le timeout et le repli restent sous les 60 secondes. Pour les réponses longues, demandez une réponse en streaming (`"stream": true`) : les premiers jetons maintiennent alors la connexion active.

### Vérification

- Lorsque Granite est arrêté, les requêtes `granite-33-2b` renvoient `200` et reçoivent une réponse de `qwen25-05b`.
  Une fois Granite revenu et le refroidissement écoulé, elles reçoivent de nouveau une réponse de `granite-33-2b`.

## Exercice 6 : Utiliser l'interface d'administration LiteLLM

Une fois la base de données connectée, LiteLLM dispose d'une interface web pour gérer les modèles, les **clés virtuelles** et l'utilisation.
Les clés virtuelles vous permettent d'attribuer à chaque application ou équipe sa propre clé, limitée à certains modèles et assortie d'une
expiration ou d'un budget, sans partager la clé maître.

1. Récupérez l'adresse de l'interface et les identifiants de connexion. Le nom d'utilisateur est `admin`, et le mot de passe est la
   clé maître :

   ```bash
   echo "UI:       ${LITELLM_URL}/ui"
   echo "Username: admin"
   echo "Password: $(oc get secret litellm-secrets -n litellm -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)"
   ```

1. Ouvrez l'interface dans votre navigateur et connectez-vous. Parcourez la page **Models** (la liste de modèles de l'Exercice 3)
   et la page **Logs**, qui enregistre les requêtes que vous avez envoyées dans les Exercices 4 et 5.

1. Créez une clé virtuelle qui ne peut utiliser que `qwen25-05b` et qui expire dans une heure. Vous pouvez le faire sur la
   page **Virtual Keys**, ou avec l'API :

   ```bash
   export APP_KEY=$(curl -sS -X POST "${LITELLM_URL}/key/generate" \
     -H "Authorization: Bearer ${LITELLM_KEY}" -H "Content-Type: application/json" \
     -d '{"key_alias":"demo-app","models":["qwen25-05b"],"duration":"1h"}' | jq -r .key)
   for m in qwen25-05b granite-33-2b; do
     echo -n "${m}: "
     curl -sS -o /dev/null -w "%{http_code}\n" "${LITELLM_URL}/v1/chat/completions" \
       -H "Authorization: Bearer ${APP_KEY}" -H "Content-Type: application/json" \
       -d "{\"model\":\"${m}\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":5}"
   done
   ```

   La clé fonctionne pour `qwen25-05b` (`200`) et est refusée pour `granite-33-2b` (`403`). Utilisez un modèle que vous avez
   déployé : avec la variante par défaut, limitez plutôt la clé à `granite-33-2b`.

1. Actualisez **Virtual Keys** dans l'interface : la clé `demo-app` apparaît avec sa restriction de modèle, son expiration
   et les requêtes qu'elle a effectuées.

### Vérification

- Vous pouvez vous connecter à l'interface en tant qu'`admin`, et la clé virtuelle n'est acceptée que pour le modèle auquel elle
  est limitée.

## Dépannage

**La connexion à l'interface échoue avec `Not connected to DB!`.** LiteLLM ne parvient pas à joindre PostgreSQL. Vérifiez que le
pod `litellm-db` est à l'état `Running` et que le `DATABASE_URL` du secret `litellm-db` correspond au mot de passe
PostgreSQL, puis redémarrez LiteLLM : `oc rollout restart deploy/litellm -n litellm`. Le point de terminaison
de disponibilité indique l'état de la base de données : `curl -s ${LITELLM_URL}/health/readiness | jq .db`.

**Un modèle direct renvoie `401` ou `403`.** Le `RoleBinding` de ce modèle est manquant, ou le `Role` du modèle
n'existe pas encore (déployez d'abord le modèle). Vérifiez :
`oc get rolebinding -n rhoai-deploy | grep litellm`.

**`SSL: CERTIFICATE_VERIFY_FAILED`.** Le bundle de CA est incomplet. Vérifiez que les deux ConfigMaps sont bien
renseignées (`oc get cm litellm-service-ca litellm-trusted-ca -n litellm -o yaml`), puis redémarrez le pod. Si
votre passerelle MaaS utilise une CA privée, ajoutez cette CA au bundle de confiance du cluster
(`proxy/cluster` `trustedCA`).

**Un modèle `-maas` renvoie `401`.** La clé d'API MaaS est vide ou expirée (les clés sont valides 90 jours au maximum).
Créez une nouvelle clé, mettez à jour `litellm-secrets`, puis exécutez `oc rollout restart deploy/litellm -n litellm`.

**La connexion est coupée au bout d'environ 60 secondes.** Il s'agit du délai d'inactivité du load balancer cloud (voir
l'Exercice 5). Utilisez `"stream": true` pour les réponses longues.

## Résumé du module

**Ce que vous avez accompli :**

- Déploiement de LiteLLM sur OpenShift Container Platform avec son propre ServiceAccount, sa clé maître, son bundle de CA et sa base de données PostgreSQL
- Service des modèles auto-hébergés de l'atelier en direct et des modèles Models-as-a-Service via la passerelle MaaS,
  le tout depuis un point de terminaison unique compatible OpenAI
- Maintien d'un client opérationnel pendant l'indisponibilité d'un modèle grâce au routage de repli et au refroidissement
- Émission, depuis l'interface d'administration LiteLLM, d'une clé virtuelle limitée à un seul modèle

**Points clés à retenir :**

- LiteLLM apporte la portabilité (une API, de nombreux back ends, le repli) ; Models-as-a-Service apporte la gouvernance
  (abonnements, clés, limites de jetons). Placer LiteLLM devant Models-as-a-Service permet de conserver les deux.
- Les points de terminaison `InferenceService` protégés par jeton nécessitent un jeton de ServiceAccount disposant du droit `get` sur
  l'`InferenceService`, ainsi que la confiance envers la CA de service OpenShift.
- Dimensionnez les timeouts de la passerelle pour l'ensemble du chemin, y compris le délai d'inactivité du load balancer cloud.

**Étapes suivantes :**

Passez à la [Conclusion](07-conclusion.md).

## Références

- Red Hat Developer : [Router les LLM externes et locaux avec Models-as-a-Service](https://developers.redhat.com/articles/2026/05/25/route-external-and-local-llms-models-as-a-service)
- Documentation LiteLLM : [Configuration du proxy](https://docs.litellm.ai/docs/proxy/configs) et [Repli, nouvelles tentatives, timeouts et refroidissement](https://docs.litellm.ai/docs/proxy/reliability)

---

[← Module 6 : Mise à l'échelle avec llm-d](module-06-llmd-scaling.md) | [Sommaire](README.md) | [Conclusion →](07-conclusion.md)
