<!-- Traduction française de docs/module-02-install-disconnected.md (source : content/modules/ROOT/pages/module-02-install-disconnected.adoc). Mettre à jour lorsque la version anglaise change. -->

# Module 2 : Installer RHOAI (environnement déconnecté / air-gapped)

> [!IMPORTANT]
> Ce module est fourni **à titre de référence uniquement** en raison de contraintes de temps et de stockage.
> Vous n'avez pas besoin de le réaliser pour terminer l'atelier.
> Nous utiliserons plutôt le chemin d'installation connecté.
> Ce module aboutit au même état final « RHOAI Ready » que le [Module 1](module-01-install-connected.md).

De nombreux clusters de production fonctionnent en mode air-gapped, derrière un pare-feu. Dans ce module, vous installez Red Hat OpenShift AI
3.5 sans accès direct à Internet, en mettant en miroir les images des opérateurs dans un registre local puis en
procédant à l'installation depuis un `CatalogSource` local. Un cache pull-through en mode proxy Quay.io est proposé comme
alternative plus légère.

**Prévoyez 2 à 4 heures, voire plus.** Les phases mirror-to-disk et disk-to-registry téléchargent et traitent environ 314 Go
d'images d'opérateurs et d'archives tar. Le workflow est fonctionnellement complet (chaque étape s'exécute
de bout en bout), mais les phases limitées par les E/S (création de l'archive tar, push vers le registre) prennent un temps
réel considérable. Organisez-vous en conséquence.

**Périmètre : RHOAI uniquement.** Ce module met en miroir uniquement RHOAI (le `rhods-operator` et les images
des opérateurs dont il dépend) vers un cluster sur lequel OpenShift est **déjà installé** en mode déconnecté. Il ne met **pas**
en miroir le contenu de la release de la plateforme OpenShift. La mise en miroir de l'ensemble d'OpenShift pour une installation
air-gapped à partir de zéro est un exercice plus vaste qui prend souvent plusieurs jours ; consultez les références en fin de module pour le
workflow OpenShift déconnecté complet.

## Prérequis

- Un cluster OpenShift Container Platform en fonctionnement, avec un accès cluster-admin
- Un pull secret de cluster disposant des droits sur `registry.redhat.io` (utilisé par oc-mirror dans l'exercice 1)
- Environ 315 Go de capacité PVC pour l'espace de travail du miroir et l'archive tar (exercice 1)
- Un registre miroir Quay côté déconnecté, ou une organisation Quay.io avec le cache proxy
  activé (exercices 3 et 7)

## Objectifs d'apprentissage

À la fin de ce module, vous serez en mesure de :

- Installer la CLI oc-mirror v2 et lui fournir des identifiants de registre à partir du pull secret du cluster
- Aligner la configuration imageset sur la version OpenShift du cluster
- Mettre en miroir l'opérateur RHOAI et les images dépendantes avec oc-mirror v2 (vers le disque, puis vers un registre)
- Déployer un registre miroir Quay et y pousser l'archive disque
- Installer un `CatalogSource` local avec un `ImageDigestMirrorSet` / `ImageTagMirrorSet`
- Réaliser une installation `DataScienceCluster` hors ligne
- Utiliser un cache pull-through en mode proxy Quay.io comme approche alternative de mise en miroir

## Vue d'ensemble

L'installation déconnectée suit un workflow en deux phases qui sépare le côté _connecté_
(accès Internet, récupération des images) du côté _déconnecté_ (cluster air-gapped, push vers un
registre local) :

```
Connected ("lowside")                    Air gap                Disconnected ("highside")
 ┌──────────────────────┐                  ║                  ┌──────────────────────────┐
 │ 1. Install oc-mirror │                  ║                  │ 4. Deploy Quay registry  │
 │ 2. Pull secret       │                  ║                  │ 5. Push tar → Quay       │
 │ 3. oc-mirror → tar   │ ── discomedia ──>║──── transfer ──> │ 6. CatalogSource + IDMS  │
 └──────────────────────┘                  ║                  │ 7. Install RHOAI offline │
                                           ║                  └──────────────────────────┘
```

Dans ce lab, les deux côtés s'exécutent sur le même cluster par commodité : un pod doté d'un grand PVC simule
l'hôte miroir connecté, et le registre Quay interne au cluster simule le registre privé
déconnecté.

## Exercice 1 : Préparer l'hôte miroir (lowside)

Mettez en place un hôte connecté simulé : créez un pod avec du stockage, installez la CLI oc-mirror v2 et
fournissez-lui des identifiants de registre.

> [!NOTE]
> Le tag du catalogue `redhat-operator-index` dans la configuration imageset doit correspondre à la version mineure d'OpenShift de votre cluster (par exemple, un cluster 4.22.x nécessite `v4.22`). Ce lab est figé sur `v4.22`. Si votre cluster est différent, mettez à jour le tag `catalog:` avant d'exécuter oc-mirror.

1. Vérifiez la version mineure d'OpenShift du cluster afin de confirmer qu'elle correspond au tag du catalogue :

   ```bash
   oc get clusterversion version -o jsonpath='{.status.desired.version}{"\n"}'
   ```

   Résultat attendu : la version complète du cluster, par exemple `4.22.9` ; la version mineure doit correspondre au tag `catalog:`.

1. Créez un PVC et un pod pour simuler l'hôte miroir connecté. Le PVC doit disposer de suffisamment d'espace pour
   l'espace de travail du miroir (environ 315 Go pour les opérateurs RHOAI et leurs dépendances) ainsi que pour l'archive tar :

   ```bash
   oc apply -k manifests/02-disconnected/mirror-host
   ```

   Résultat attendu : les ressources PVC, pod et namespace de l'hôte miroir indiquent `created`.

1. Comme le pod ne peut pas joindre directement le serveur OAuth, utilisez un jeton obtenu en dehors du pod `image-download` :

   ```bash
   TOKEN=$(oc whoami -t)
   echo $TOKEN
   ```

1. Attendez que le pod démarre, puis ouvrez un shell à l'intérieur :

   ```bash
   oc rollout status deploy/image-download -n rhoai-deploy --timeout=120s
   oc rsh -n rhoai-deploy deploy/image-download
   ```

   Résultat attendu : `deployment "image-download" successfully rolled out`, puis une invite de shell dans le pod.

1. Définissez le répertoire de travail et installez oc-mirror v2 :

   ```bash
   export HOME=/mnt && cd /mnt
   export PATH=$HOME/.local/bin/:$PATH
   ```

   ```bash
   mkdir -p $HOME/.local/bin
   curl -L -O https://mirror.openshift.com/pub/cgw/oc-mirror/latest/oc-mirror-rhel9-linux-amd64.tar.gz
   tar xzvf oc-mirror-rhel9-linux-amd64.tar.gz
   mv oc-mirror $HOME/.local/bin/
   ```

   ```bash
   oc-mirror --v2 --help | head -n 1
   ```

1. Connectez-vous au cluster depuis l'intérieur du pod.

   ```bash
   # Back INSIDE the pod — paste the token:
   mkdir -p $HOME/.kube
   oc login --token=<paste-token-here> \
     --server=https://api.cluster.example.com:6443 \
     --insecure-skip-tls-verify=true
   ```

   Résultat attendu : le cluster confirme `Logged into "<server>" as ...` pour l'utilisateur du jeton.

1. Fournissez les identifiants de registre. oc-mirror lit `$HOME/.docker/config.json` ; alimentez-le à partir du
   pull secret du cluster lui-même afin que les récupérations depuis `registry.redhat.io` soient authentifiées :

   ```bash
   mkdir -v $HOME/.docker
   oc get secret pull-secret -n openshift-config \
     --template='{{index .data ".dockerconfigjson" | base64decode}}' > $HOME/.docker/config.json
   ```

1. Clonez le dépôt des manifestes de l'atelier :

   ```bash
   git clone https://github.com/jfbourque/ph-deploy-configure-rhoai /mnt/rhoai-deploy-configure
   cd /mnt/rhoai-deploy-configure
   ls manifests
   ```

### Vérification

- `oc-mirror --v2 --help` s'exécute sans erreur
- `$HOME/.docker/config.json` existe et contient une entrée `registry.redhat.io`
- La version mineure du cluster renvoyée par `oc get clusterversion` correspond au tag `catalog:` de l'opérateur (`v4.x`)
  dans la configuration imageset

## Exercice 2 : Mettre en miroir les images sur disque (lowside)

Récupérez le catalogue de l'opérateur RHOAI et toutes les images dépendantes dans une archive tar locale.

1. Examinez la configuration imageset (opérateur RHOAI et dépendances) :

   ```bash
   cat manifests/02-disconnected/imageset-config-35.yaml
   ```

   La configuration met en miroir huit opérateurs (rhods-operator, rhcl-operator, cert-manager,
   leader-worker-set, job-set, cluster-observability-operator, opentelemetry-product et
   custom-metrics-autoscaler) ainsi que trois images de runtime (vLLM CPU, le modelcar et PostgreSQL).

1. Exécutez la phase mirror-to-disk. Elle récupère toutes les images et les regroupe dans une archive tar :

   ```bash
   export HOME=/mnt && cd /mnt/rhoai-deploy-configure
   export PATH=$HOME/.local/bin/:$PATH

   oc-mirror --config manifests/02-disconnected/imageset-config-35.yaml \
     file:///mnt/oc-mirror-workspace --v2
   ```

   Comptez environ 5 minutes de téléchargement et 18 minutes pour créer l'archive tar (environ 23
   minutes au total). Sortie attendue :

   ```
   196 / 196 (31m53s) [============================] 100 %
   ✓  193 / 193 operator images mirrored successfully
   ✓  3 / 3 additional images mirrored successfully
   📦 Preparing the tarball archive...
   mirror time     : 39m27s
   👋 Goodbye, thank you for using oc-mirror
   ```

1. Vérifiez que l'archive tar a bien été créée :

   ```bash
   ls -lh /mnt/oc-mirror-workspace/mirror_000001.tar
   df -h /mnt
   ```

   L'archive pèse environ 314 Go. Le répertoire de travail utilise de l'espace supplémentaire pendant la
   construction, mais il peut être nettoyé une fois l'archive tar confirmée :

   ```bash
   rm -rf /mnt/.oc-mirror
   ```

1. Quittez le pod `image-download`.

### Vérification

- `mirror_000001.tar` existe dans `/mnt/oc-mirror-workspace/` (environ 314 Go)
- oc-mirror a signalé que toutes les images ont été mises en miroir avec succès, sans erreur

> [!TIP]
> Dans un véritable scénario air-gapped, vous transféreriez maintenant l'archive tar (ainsi que le fichier YAML de configuration imageset) sur un support amovible pour la faire passer de l'autre côté de l'air gap, vers l'environnement déconnecté.

## Exercice 3 : Déployer le registre miroir Quay (highside)

Côté déconnecté, déployez un registre Quay pour recevoir les images mises en miroir. Dans ce lab,
l'opérateur Quay a déjà été installé via le chart Helm `bootstrap-infra` ; vous initialisez l'utilisateur
administrateur et créez une organisation miroir.

> [!NOTE]
> Dans un environnement déconnecté de production, vous utiliseriez généralement un registre miroir dédié (l'outil `mirror-registry`, une appliance Quay autonome ou un registre d'entreprise existant). Ce lab utilise le Quay interne au cluster par commodité.

1. Récupérez le point de terminaison du registre Quay :

   ```bash
   export QUAY_URL=$(oc get quayregistry registry -n quay -o jsonpath='{.status.registryEndpoint}')
   echo $QUAY_URL
   ```

1. Initialisez l'utilisateur administrateur Quay (cela ne fonctionne qu'à la première exécution, lorsque `FEATURE_USER_INITIALIZE` est
   activé) :

   ```bash
   curl -sSk -X POST "${QUAY_URL}/api/v1/user/initialize" \
     -H "Content-Type: application/json" \
     -d '{"username":"quayadmin","password":"quayadmin","email":"quayadmin@example.com","access_token":true}'
   ```

   Résultat attendu : une réponse JSON contenant un champ `access_token`.

   Conservez l'`access_token` de la réponse : vous en aurez besoin à l'étape suivante.

1. Créez une organisation `mirror` pour héberger les images mises en miroir :

   ```bash
   TOKEN="<access_token from previous step>"
   ```

   ```bash
   curl -sSk -X POST "${QUAY_URL}/api/v1/organization/" \
     -H "Authorization: Bearer ${TOKEN}" \
     -H "Content-Type: application/json" \
     -d '{"name":"mirror","email":"mirror@example.com"}'
   ```

Résultat attendu : une réponse JSON confirmant la création de l'organisation `mirror`.

### Vérification

- La route Quay est accessible : `curl -sSk ${QUAY_URL}/health/instance | jq .status_code`
  renvoie `200`
- L'organisation `mirror` existe dans l'interface Quay

## Exercice 4 : Pousser l'archive tar vers Quay (highside)

Poussez l'archive disque dans le registre miroir Quay à l'aide du workflow diskToMirror d'oc-mirror.

1. Le pod miroir doit pouvoir joindre le registre Quay par son nom d'hôte. Sur ce cluster, le routeur
   interne sert les routes `*.apps` : modifiez le déploiement avec une entrée `hostAliases` afin que le pod
   résolve le nom d'hôte Quay vers le routeur interne :

   ```bash
   ROUTER_IP=$(oc get svc router-internal-default -n openshift-ingress -o jsonpath='{.spec.clusterIP}')
   CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
   QUAY_HOST="registry-quay-quay.${CLUSTER_DOMAIN}"
   echo $QUAY_HOST
   ```

   ```bash
   oc patch deploy image-download -n rhoai-deploy --type=json \
     -p "[{\"op\":\"add\",\"path\":\"/spec/template/spec/hostAliases\",\"value\":[{\"ip\":\"${ROUTER_IP}\",\"hostnames\":[\"${QUAY_HOST}\"]}]}]"

   oc rollout status deploy/image-download -n rhoai-deploy --timeout=120s
   ```

   > [!NOTE]
   > Cette étape est propre à l'environnement de ce lab, dans lequel le réseau des pods ne peut pas atteindre la VIP d'ingress externe du cluster. Dans un environnement déconnecté de production, l'hôte miroir résoudrait normalement le nom d'hôte du registre.

1. Ouvrez de nouveau un shell dans le pod :

   ```bash
   oc rsh -n rhoai-deploy deploy/image-download
   ```

1. Vérifiez la résolution DNS et connectez-vous à Quay. La variable `QUAY_HOST` a été définie à l'étape précédente.

   ```bash
   export HOME=/mnt
   export PATH=$HOME/.local/bin/:$PATH
   export XDG_RUNTIME_DIR=/mnt/.runtime
   mkdir -p ${XDG_RUNTIME_DIR}/containers
   CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
   QUAY_HOST="registry-quay-quay.${CLUSTER_DOMAIN}"

   # Verify the hostname resolves to the internal router
   grep ${QUAY_HOST} /etc/hosts

   # Login to Quay
   skopeo login --tls-verify=false -u quayadmin -p quayadmin ${QUAY_HOST}
   ```

1. Exécutez la phase diskToMirror, qui pousse toutes les images de l'archive tar vers Quay (journaux dans /mnt/oc-mirror-push.log) :

   ```bash
   cd /mnt/rhoai-deploy-configure

   oc-mirror -c manifests/02-disconnected/imageset-config-35.yaml \
     --from file:///mnt/oc-mirror-workspace \
     docker://${QUAY_HOST}/mirror \
     --dest-tls-verify=false \
     --v2
   ```

   Ce téléversement est long : comptez environ 60 minutes ou plus selon le débit du stockage et
   du réseau.

   ![Chargement dans Quay](../../content/modules/ROOT/assets/images/35-quay-load.png)

   Vous pouvez vous connecter à l'interface Quay avec l'utilisateur et le mot de passe administrateur Quay pour voir les dépôts se remplir.

   ![Dépôts Quay](../../content/modules/ROOT/assets/images/34-quay-repos.png)
   - L'interface Quay affiche les dépôts sous l'organisation `mirror`

1. À ce stade, vous pouvez laisser le pod s'exécuter ou l'arrêter dès maintenant, puis passer au module suivant. Les étapes
   restantes sont fournies à titre de référence uniquement dans ce lab, car notre cluster est déjà installé avec RHOAI via le chemin connecté. N'hésitez
   pas à examiner les manifestes et les ressources générés par oc-mirror.

### Vérification

- oc-mirror signale que toutes les images ont été poussées avec succès
- L'interface Quay affiche les dépôts sous l'organisation `mirror`
- oc-mirror génère des ressources de cluster sous
  `oc-mirror-workspace/working-dir/cluster-resources/`

## Exercice 5 : Installer le CatalogSource local

> [!IMPORTANT]
> oc-mirror génère les manifestes `ImageDigestMirrorSet`, `ImageTagMirrorSet` et `CatalogSource`
> dans le répertoire `cluster-resources/`. Dans ce lab, **ne les appliquez pas** : le registre Quay est
> hébergé sur le même cluster, et rediriger les récupérations d'images vers lui crée une dépendance circulaire (si
> Quay tombe, le cluster ne peut plus récupérer les images nécessaires pour le relancer). Dans un environnement déconnecté
> de production, le registre miroir s'exécute sur une infrastructure distincte et ces manifestes seraient
> appliqués pour configurer le cluster.

oc-mirror génère deux types de ressources qui configurent le cluster pour qu'il récupère les images depuis votre registre miroir
plutôt que depuis Internet. Dans un environnement déconnecté de production, vous appliqueriez les deux ; dans ce lab,
des copies de référence sont fournies sous `manifests/02-disconnected/catalog/`.

Le **`CatalogSource`** indique à OLM où trouver l'image d'index des opérateurs : votre registre miroir
au lieu de `registry.redhat.io` :

1. Examinez le manifeste de référence du CatalogSource :

   ```bash
   cat manifests/02-disconnected/catalog/catalogsource.yaml
   ```

   ```yaml
   apiVersion: operators.coreos.com/v1alpha1
   kind: CatalogSource
   metadata:
     name: cs-redhat-operator-index              # <1>
     namespace: openshift-marketplace
   spec:
     sourceType: grpc
     image: REGISTRY_URL/redhat/redhat-operator-index:v4.22  # <2>
     displayName: Mirrored Red Hat Operators
     publisher: Red Hat
     updateStrategy:
       registryPoll:
         interval: 10m                            # <3>
   ```
   - `<1>` oc-mirror le nomme `cs-redhat-operator-index` ; il remplace (ou complète) le catalogue `redhat-operators` par défaut.
   - `<2>` Remplacez `REGISTRY_URL` par le nom d'hôte de votre registre miroir. La version générée par oc-mirror utilise le digest exact qu'il a poussé.
   - `<3>` Le pod du catalogue interroge de nouveau l'image du registre toutes les 10 minutes pour détecter les bundles d'opérateurs mis à jour.

1. Examinez le manifeste de référence de l'ImageDigestMirrorSet (IDMS). L'IDMS redirige les récupérations d'images
   à l'échelle du cluster : tout pod qui demande une image provenant de `registry.redhat.io` ou de `quay.io` la récupère
   de manière transparente depuis votre miroir :

   ```bash
   cat manifests/02-disconnected/catalog/idms.yaml
   ```

   ```yaml
   apiVersion: config.openshift.io/v1
   kind: ImageDigestMirrorSet
   metadata:
     name: rhoai-disconnected
   spec:
     imageDigestMirrors:
       - source: registry.redhat.io              # <1>
         mirrors:
           - REGISTRY_URL                        # <2>
       - source: quay.io
         mirrors:
           - REGISTRY_URL
   ```
   - `<1>` Toute récupération d'image qui irait normalement vers `registry.redhat.io` est redirigée.
   - `<2>` L'URL du registre miroir. La version générée par oc-mirror inclut le chemin complet du namespace (par exemple, `registry-quay-quay.apps.cluster.example.com/mirror`).

   > [!NOTE]
   > oc-mirror peut également générer un `ImageTagMirrorSet` (ITMS) pour les images référencées par tag. L'IDMS gère les images référencées par digest ; l'ITMS gère celles référencées par tag. Appliquez les deux s'ils ont été générés.

   > [!WARNING]
   > **N'exécutez pas ces commandes dans ce lab.** Le registre miroir Quay est hébergé sur le même cluster. Appliquer l'IDMS redirigerait toutes les récupérations d'images vers Quay : si Quay redémarre, le cluster ne peut plus récupérer les images nécessaires pour le relancer (problème de l'œuf et de la poule). Dans un environnement déconnecté de production, le registre miroir s'exécute sur une infrastructure distincte et ces étapes pourraient être exécutées sans risque.

1. Appliquez le CatalogSource et les ressources de miroir préconstruits :

   ```bash
   oc apply -k manifests/02-disconnected/catalog
   ```

   Résultat attendu : le CatalogSource et les ressources de miroir indiquent `created`/`configured`.

1. Vérifiez que la source de catalogue passe à l'état `READY` :

   ```bash
   oc get catalogsource -n openshift-marketplace
   ```

   Résultat attendu : le catalogue local affiche `READY` avec une valeur `LAST UPDATED` récente.

### Vérification

- L'opérateur RHOAI peut être installé depuis le catalogue local (visible dans OperatorHub), sans aucune
  récupération d'image externe :

  ```bash
  oc get packagemanifest | grep rhods-operator
  ```

  Résultat attendu : une ligne correspondant à `rhods-operator` avec sa source de catalogue.

Le catalogue servant les images localement, les étapes d'installation sont identiques à celles du chemin connecté.

## Exercice 6 : Finaliser le DataScienceCluster hors ligne

> [!IMPORTANT]
> **N'exécutez pas ces commandes dans ce lab** : RHOAI est déjà installé via le chemin connecté (Module 1). Cet exercice décrit à quoi ressemblerait l'installation déconnectée sur un cluster air-gapped de production disposant d'un registre miroir distinct.

1. Installez l'opérateur depuis le catalogue local et créez le DSC :

   ```bash
   oc apply -k manifests/01-install/operator
   oc wait csv -n redhat-ods-operator -l operators.coreos.com/rhods-operator.redhat-ods-operator \
     --for=create --timeout=5m
   oc wait csv -n redhat-ods-operator -l operators.coreos.com/rhods-operator.redhat-ods-operator \
     --for=jsonpath='{.status.phase}'=Succeeded --timeout=15m
   oc apply -k manifests/01-install/dsc
   oc wait datasciencecluster/default-dsc --for=condition=Ready --timeout=20m
   ```

   Résultat attendu : le CSV atteint `Succeeded` et la condition du DSC devient `Ready`.

### Vérification

- Le DSC indique une phase `Ready`, sans aucune récupération externe :

  ```bash
  oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}{"\n"}'
  ```

  Résultat attendu : `Succeeded`.

> [!NOTE]
> Si vous avez réalisé les exercices 1 à 6 sur un cluster déconnecté de production, vous avez atteint le même état « RHOAI Ready » qu'au Module 1. L'exercice 7 décrit une alternative plus légère pour les environnements de lab ; ignorez-le si votre environnement de production exige le chemin oc-mirror complet.

## Exercice 7 (alternative) : Cache pull-through en mode proxy Quay.io

Pour les environnements de lab, un cache pull-through en mode proxy transparent Quay.io évite une exécution complète d'oc-mirror.

1. Activez le cache proxy sur votre instance Quay en définissant `FEATURE_PROXY_CACHE: true` dans la
   configuration Quay, puis créez l'organisation de cache pointant en amont vers `registry.redhat.io`.

1. Faites pointer le cluster vers le cache à l'aide d'un `ImageDigestMirrorSet` :

   ```bash
   oc apply -f manifests/02-disconnected/proxy-cache-idms.yaml
   ```

   Résultat attendu : l'`ImageDigestMirrorSet` indique `created`.

### Vérification

- La récupération d'une image RHOAI passe par le namespace de cache de votre hôte Quay (la première récupération
  alimente le cache ; les suivantes sont servies localement).

## Récapitulatif du module

**Ce que vous avez accompli :**

- Mise en place d'un hôte miroir connecté simulé avec oc-mirror v2
- Mise en miroir des images de l'opérateur RHOAI dans une archive tar à l'aide du workflow disque en deux phases
- Déploiement d'un registre miroir Quay et push de l'archive dans celui-ci
- Application d'un `CatalogSource` local et d'un `ImageDigestMirrorSet` afin que le cluster résolve les images depuis le registre privé
- Installation hors ligne du `DataScienceCluster`, aboutissant au même état « RHOAI Ready » qu'au Module 1

**Points clés à retenir :**

- Le tag du catalogue `redhat-operator-index` doit correspondre à la version mineure d'OpenShift de votre cluster ; toute discordance entraîne des échecs de dépendances entre opérateurs
- oc-mirror v2 sépare la collecte des images (phase 1, côté connecté) de leur mise à disposition côté cluster (phase 2, côté déconnecté), ce qui permet de véritables workflows air-gapped
- La configuration imageset fige les canaux des opérateurs pour qu'ils correspondent aux canaux de Subscription utilisés par les manifestes de l'atelier ; en cas de discordance, oc-mirror s'interrompt avec le message « a new default channel must be configured »
- Un cache pull-through en mode proxy Quay est une alternative plus simple pour les environnements de lab ou de développement, lorsqu'un workflow oc-mirror complet est trop lourd

**Étapes suivantes :**

Passez au [Module 3](module-03-model-serving-platform.md) pour préparer la plateforme de service de modèles ; la démarche est la même, que vous ayez suivi l'installation connectée ou déconnectée.

## Références

- Documentation produit Red Hat :
  - [Installation et désinstallation d'OpenShift AI Self-Managed dans un environnement déconnecté](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/installing_and_uninstalling_openshift_ai_self-managed_in_a_disconnected_environment/index)
  - [Personnaliser des modèles pour les applications d'IA générative et d'IA agentique](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/customize_models_for_gen_ai_and_agentic_ai_applications/index) (mise en miroir de l'index Python Red Hat)
- Code de référence :
  - [rh-aiservices-bu/disconnected-rhoai](https://github.com/rh-aiservices-bu/disconnected-rhoai)
  - [naps-product-sa/ocp4-disconnected-workshop](https://github.com/naps-product-sa/ocp4-disconnected-workshop) ([guide de l'atelier](https://naps-product-sa.github.io/ocp4-disconnected-workshop) ; workflow disque oc-mirror v2)

---

[← Module 1 : Installation (connectée)](module-01-install-connected.md) | [Sommaire](README.md) | [Module 3 : Plateforme de service de modèles →](module-03-model-serving-platform.md)
