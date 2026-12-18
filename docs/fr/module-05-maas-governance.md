<!-- Traduction française de docs/module-05-maas-governance.md (source : content/modules/ROOT/pages/module-05-maas-governance.adoc). Mettre à jour lorsque la version anglaise change. -->

# Module 5 : Gouverner l'accès avec Models-as-a-Service (MaaS)

Servir un modèle ne suffit pas dans un environnement partagé : l'accès doit être gouverné. Models-as-a-Service ajoute
une couche d'abonnements et de limitation de débit au-dessus du service de modèles, en s'appuyant sur une passerelle d'API
(Red Hat Connectivity Link / Kuadrant) et sur un magasin de clés d'API adossé à PostgreSQL.

## Objectifs d'apprentissage

À la fin de ce module, vous serez en mesure de :

- Activer Models-as-a-Service dans le `DataScienceCluster` et dans le tableau de bord
- Provisionner la base de données PostgreSQL de MaaS et le secret `maas-db-config`
- Installer Red Hat Connectivity Link, enregistrer Kuadrant et initialiser la passerelle
- Installer les opérateurs de service natifs de la passerelle (Leader Worker Set, JobSet) et déployer un modèle en tant que
  `LLMInferenceService` rattaché à la passerelle MaaS
- Le publier et le gouverner à l'aide des ressources personnalisées `MaaSModelRef`, `MaaSSubscription` et `MaaSAuthPolicy`
- Générer une clé d'API, appeler le modèle via la passerelle et démontrer la limitation du débit de jetons (HTTP 429)
- Activer User Workload Monitoring afin que les métriques des modèles servis parviennent au tableau de bord, puis consulter les métriques
  du moteur vLLM et la télémétrie des jetons MaaS par abonnement

## Prérequis

- [Module 4](module-04-vllm-serving.md) terminé (service mono-modèle KServe fonctionnel)
- Droits cluster-admin pour activer Models-as-a-Service dans le `DataScienceCluster` ; Red Hat Connectivity Link et cert-manager installables

## Exercice 1 : Provisionner PostgreSQL et les secrets

L'API MaaS a besoin de sa base de données **avant** d'être activée, sinon `maas-api` redémarrera en boucle (crash-loop).

1. Créez les identifiants de la base de données et le secret de connexion :

   ```bash
   POSTGRES_PASSWORD=$(openssl rand -base64 16 | tr -d '=+/')
   # The Red Hat rhel9/postgresql-15 image reads POSTGRESQL_* env vars (not POSTGRES_*)
   # to create the user, password, and database on first start.
   oc create secret generic postgres-creds -n redhat-ods-applications \
     --from-literal=POSTGRESQL_USER=maas \
     --from-literal=POSTGRESQL_PASSWORD="${POSTGRES_PASSWORD}" \
     --from-literal=POSTGRESQL_DATABASE=maas
   oc create secret generic maas-db-config -n redhat-ods-applications \
     --from-literal=DB_CONNECTION_URL="postgresql://maas:${POSTGRES_PASSWORD}@postgres:5432/maas?sslmode=disable"
   ```

1. Déployez PostgreSQL :

   ```bash
   oc apply -k manifests/05-maas/postgres -n redhat-ods-applications
   oc rollout status deploy/postgres -n redhat-ods-applications
   ```

### Vérification

- Le déploiement `postgres` est `Available` et les deux secrets existent dans `redhat-ods-applications`.

La base de données étant opérationnelle, installons la couche de passerelle d'API que MaaS utilise pour appliquer les abonnements.

![Déploiement PostgreSQL de MaaS](../../content/modules/ROOT/assets/images/09-maas-postgres-deployment.png)

## Exercice 2 : Installer Red Hat Connectivity Link et initialiser la passerelle

L'ordre est important ici. La ressource personnalisée Kuadrant et la passerelle dépendent toutes deux de
ressources qui n'existent qu'une fois l'installation des opérateurs terminée ; chaque étape
ci-dessous attend donc que son prérequis soit satisfait avant de poursuivre.

1. Installez les opérateurs Red Hat Connectivity Link et cert-manager (abonnements uniquement). L'abonnement RHCL
   inclut un réglage du délai d'expiration du service ext_authz d'Authorino :

1. Examinez le manifeste d'abonnement de Red Hat Connectivity Link :

   ```bash
   cat manifests/05-maas/connectivity-link/connectivity-link-subscription.yaml
   ```

   ```yaml
   apiVersion: operators.coreos.com/v1alpha1
   kind: Subscription
   metadata:
     name: rhcl-operator
     namespace: openshift-operators
   spec:
     channel: stable
     name: rhcl-operator
     source: redhat-operators
     sourceNamespace: openshift-marketplace
     config:
       env:
         - name: AUTH_SERVICE_TIMEOUT    # <1>
           value: "10s"
   ```
   - `<1>` Porte le délai d'expiration ext_authz d'Authorino de la valeur par défaut (200 ms) à 10 s. Sous charge, le délai par défaut est trop court : Authorino n'a pas le temps de valider la clé d'API, et la passerelle renvoie une erreur HTTP 500 intermittente au lieu de réessayer.

   ```bash
   oc apply -k manifests/05-maas/connectivity-link
   ```

1. Attendez que les deux CSV d'opérateurs atteignent l'état `Succeeded` ; le CRD Kuadrant n'est enregistré
   qu'une fois l'installation de l'opérateur Red Hat Connectivity Link terminée :

   ```bash
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/rhcl-operator -n openshift-operators --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription rhcl-operator -n openshift-operators -o jsonpath='{.status.currentCSV}') \
     -n openshift-operators --timeout=5m
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/openshift-cert-manager-operator -n cert-manager-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription openshift-cert-manager-operator -n cert-manager-operator -o jsonpath='{.status.currentCSV}') \
     -n cert-manager-operator --timeout=5m
   ```

   Dans la console OpenShift, vous pouvez voir les opérateurs installés.

   ![Opérateur RHCL](../../content/modules/ROOT/assets/images/10-rhcl-operator.png)

1. Enregistrez Kuadrant maintenant que son CRD existe. La CR `Kuadrant` initialise Authorino
   (authentification) et Limitador (limitation de débit) dans le namespace `kuadrant-system` :

1. Examinez le manifeste Kuadrant :

   ```bash
   cat manifests/05-maas/connectivity-link/kuadrant.yaml
   ```

   ```yaml
   apiVersion: kuadrant.io/v1beta1
   kind: Kuadrant
   metadata:
     name: kuadrant
     namespace: kuadrant-system
   spec:
     observability:
       enable: true   # <1>
   ```
   - `<1>` Crée des ServiceMonitors/PodMonitors qui collectent les métriques de Limitador et d'Authorino dans le MonitoringStack data-science. Sans cela, l'onglet **Usage** du tableau de bord d'observabilité ne contient aucune donnée de consommation de jetons.

   ```bash
   oc apply -f manifests/05-maas/connectivity-link/kuadrant.yaml
   oc wait --for=condition=Ready kuadrant/kuadrant -n kuadrant-system --timeout=5m
   ```

1. Faites en sorte qu'Authorino fasse confiance à l'autorité de certification (CA) de service du cluster ; sans cela, Authorino ne peut pas vérifier le
   certificat TLS de `maas-api` et chaque requête avec clé d'API renvoie une erreur 500 de la passerelle.

   > [!WARNING]
   > Cette étape ajoute uniquement des éléments de CA de confiance. N'activez **pas** le TLS du `listener` ou de l'`oidcServer` d'Authorino et ne définissez **pas** `mtls.authorino: true` sur la CR Kuadrant : le namespace `kuadrant-system` ne dispose d'aucun sidecar Istio, de sorte que le filtre `ext_authz` de Kuadrant communique en gRPC non chiffré sur `:50051`. L'activation de l'une ou l'autre forme de TLS empêche la passerelle de joindre Authorino et transforme chaque requête en erreur `500`.

   ```bash
   oc apply -f manifests/05-maas/connectivity-link/authorino-service-ca-trust.yaml
   # Give the service-ca / network operators a moment to populate the ConfigMaps, then mount them.
   oc wait --for=jsonpath='{.data.service-ca\.crt}' configmap/authorino-service-ca \
     -n kuadrant-system --timeout=2m
   oc patch authorino authorino -n kuadrant-system --type=merge -p '{"spec":{"volumes":{"items":[{"name":"ca-trust","mountPath":"/etc/pki/tls/certs","configMaps":["authorino-trusted-ca-bundle","authorino-service-ca"]}]}}}'
   oc rollout status deploy/authorino -n kuadrant-system --timeout=5m
   ```

1. Créez la passerelle MaaS. Les manifestes contiennent un espace réservé `${CLUSTER_DOMAIN}` ; ils sont donc
   générés avec `oc kustomize` et rendus via `envsubst` avant d'être appliqués. Le nom de la passerelle,
   le namespace et la `GatewayClass` sont des valeurs fixes attendues par le contrôleur MaaS et ne doivent pas être modifiés.

   Deux modes sont possibles ; choisissez celui qui correspond à votre cluster :

   **ClusterIP + Route (par défaut — RHDP, bare-metal, sur site, déconnecté).** Ces clusters ne disposent d'aucun
   fournisseur LoadBalancer : le `Service` de la passerelle est donc créé en tant que `ClusterIP` et exposé par une `Route`
   OpenShift qui le rechiffre (le même modèle que celui utilisé par la `data-science-gateway` intégrée) :

   > [!IMPORTANT]
   > L'utilisation d'un type de service `ClusterIP` avec Gateway API n'est pas actuellement une configuration prise en charge.
   > Une exception de support est requise ; consultez
   > [RFE-9734](https://redhat.atlassian.net/browse/RFE-9734) pour connaître l'état de la demande et savoir quand cette configuration
   > sera entièrement prise en charge.

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')
   oc kustomize manifests/05-maas/gateway/clusterip | envsubst '${CLUSTER_DOMAIN}' | oc apply -f -
   # On clusters without a LoadBalancer provider, the gateway Service is type LoadBalancer
   # but stays <pending> externally. Manually set the service status with the Route hostname
   # so the gateway reports the external URL and the maas-api can discover it.
   SVC=$(oc get svc -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].metadata.name}')
   oc patch svc "${SVC}" -n openshift-ingress --subresource=status --type=merge \
     -p "{\"status\":{\"loadBalancer\":{\"ingress\":[{\"hostname\":\"maas.${CLUSTER_DOMAIN}\"}]}}}"
   oc wait --for=condition=Programmed gateway/maas-default-gateway \
     -n openshift-ingress --timeout=5m
   # The maas-ui pod caches the gateway URL at startup. Restart it so it
   # re-discovers the gateway through the new Route.
   oc rollout restart deploy/maas-ui -n redhat-ods-applications
   oc rollout status deploy/maas-ui -n redhat-ods-applications --timeout=60s
   ```

   Appliquez un correctif à `maas-ui` afin que le pod puisse joindre le nom d'hôte externe de la passerelle. Sur ce cluster, le réseau
   des pods ne peut pas acheminer le trafic vers la VIP d'ingress externe : modifiez le déploiement avec une entrée `hostAliases`
   afin que le pod résolve directement le nom d'hôte de la passerelle vers le service de la passerelle :

   ```bash
   GW_IP=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].spec.clusterIP}')
   GW_HOST=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')

   oc patch deploy maas-ui -n redhat-ods-applications --type=json \
     -p "[{\"op\":\"add\",\"path\":\"/spec/template/spec/hostAliases\",\"value\":[{\"ip\":\"${GW_IP}\",\"hostnames\":[\"${GW_HOST}\"]}]}]"

   oc rollout status deploy/maas-ui -n redhat-ods-applications --timeout=60s
   ```

   > [!NOTE]
   > Cette étape est propre à cet environnement de lab, dans lequel le réseau des pods ne peut pas atteindre la VIP d'ingress externe du cluster. En production, le pod `maas-ui` résoudrait normalement le nom d'hôte de la passerelle.

   **LoadBalancer (cloud — AWS/ROSA/OSD, ou sur site avec MetalLB). N'UTILISEZ PAS CE MODE DANS CE LAB.** N'utilisez ce mode que si votre cluster dispose d'un
   fournisseur LoadBalancer ; sinon, le `Service` de la passerelle reste `<pending>` et la passerelle n'atteint jamais
   `Programmed=True` :

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')
   oc kustomize manifests/05-maas/gateway/loadbalancer | envsubst '${CLUSTER_DOMAIN}' | oc apply -f -
   oc wait --for=condition=Programmed gateway/maas-default-gateway \
     -n openshift-ingress --timeout=5m
   ```

### Vérification

- Les deux CSV d'opérateurs indiquent `Succeeded`, `kuadrant/kuadrant` est `Ready` et
  `gateway/maas-default-gateway` dans `openshift-ingress` indique `Programmed=True`.
- En mode ClusterIP, la route de la passerelle est `Admitted` et le secret `maas-gw-service-tls` a été
  provisionné par l'opérateur service-ca :

  ```bash
  oc get route maas-gateway-route -n openshift-ingress
  ```

> [!TIP]
> La `maas-default-gateway` est désormais votre point d'entrée unique pour tout le trafic de modèles gouverné. Chaque modèle publié via MaaS partage cette passerelle, qui applique l'authentification par clé d'API, les limites de débit des abonnements et la télémétrie au niveau de la couche réseau, avant même qu'une requête n'atteigne vLLM.

La passerelle étant programmée, préparons la pile d'observabilité, puis activons MaaS lui-même.

> [!TIP]
> **Activez le plugin de console Connectivity Link (facultatif, pratique pour le débogage).** Red Hat Connectivity Link fournit un
> `ConsolePlugin` `kuadrant-console-plugin` qui est **présent mais non activé** après l'installation. Son activation
> ajoute une section **Connectivity Link** à la console OpenShift Container Platform, avec un tableau de bord Overview : santé
> des passerelles, analyse du trafic par passerelle, stratégies, `HTTPRoutes` et clés d'API. Il devient ainsi beaucoup
> plus facile de comprendre pourquoi une passerelle est `Unknown`/en mauvaise santé ou pourquoi une stratégie n'est pas `Enforced` plus loin dans ce
> module.
>
> Activez-le dans la console : *Administration -> Cluster Settings -> Configuration -> Console
> (operator.openshift.io) -> Console plugins*, puis définissez `kuadrant-console-plugin` sur **Enabled**. Ou
> depuis la CLI (ajout à la liste de plugins existante) :
>
> ```bash
> oc patch console.operator.openshift.io cluster --type=json \
>   -p '[{"op":"add","path":"/spec/plugins/-","value":"kuadrant-console-plugin"}]'
> ```
>
> La console se recharge après quelques secondes ; vous devrez peut-être vous reconnecter ;
> les menus **Connectivity Link** et **Connectivity Link API Catalog** apparaissent alors dans la navigation de gauche.

![Tableau de bord RHCL](../../content/modules/ROOT/assets/images/11-rhcl-dashboard.png)

## Exercice 3a : Activer User Workload Monitoring

RHOAI crée des ressources `ServiceMonitor` / `PodMonitor` à côté de chaque modèle servi. User Workload Monitoring (UWM) les collecte et fédère les métriques dans le Thanos Querier du cluster, que lit le tableau de bord. Activez-le dès maintenant, avant qu'un modèle ne soit servi, afin que la pile soit prête lorsque vous en aurez besoin.

> [!NOTE]
> Sans UWM, le tableau de bord **Observe & monitor** s'affiche, mais tous les panneaux de modèles restent vides. L'autoscaler KEDA du Module 6 lit également ses données depuis UWM : il s'agit donc d'un prérequis pour la mise à l'échelle automatique, et pas seulement pour l'observabilité.

1. Activez UWM :

   ```bash
   oc apply -k manifests/05-maas/uwm
   ```

1. Attendez que la pile de monitoring user-workload soit opérationnelle :

   ```bash
   until oc get statefulset prometheus-user-workload -n openshift-user-workload-monitoring >/dev/null 2>&1; do
     echo "waiting for the user-workload monitoring stack to be created..."; sleep 5
   done
   oc rollout status statefulset/prometheus-user-workload -n openshift-user-workload-monitoring --timeout=5m
   ```

### Vérification

- Le StatefulSet `prometheus-user-workload` est `Ready` dans `openshift-user-workload-monitoring` :

  ```bash
  oc get statefulset prometheus-user-workload -n openshift-user-workload-monitoring
  ```

Maintenant que les métriques vont circuler, installons les opérateurs du chemin de service et d'observabilité dont dépend MaaS.

## Exercice 3b : Installer les opérateurs du chemin de service et d'observabilité

> [!IMPORTANT]
> Installez les opérateurs du chemin de service **avant** d'activer MaaS dans le `DataScienceCluster`. Si vous activez MaaS alors que Leader Worker Set ou JobSet sont absents, le DSC signale un avertissement `LeaderWorkerSet not installed` et le `maas-controller` ne démarre pas correctement.

1. Installez **Leader Worker Set** et **JobSet**, les opérateurs du chemin de service dont dépend le `LLMInferenceService`.
   (Ce sont également les prérequis de llm-d réutilisés dans le [Module 6 : Mise à l'échelle avec llm-d](module-06-llmd-scaling.md).) :

   ```bash
   oc apply -k manifests/05-maas/serving-operators
   ```

1. Attendez que les deux CSV d'opérateurs atteignent l'état `Succeeded` :

   ```bash
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/leader-worker-set -n openshift-lws-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription leader-worker-set -n openshift-lws-operator -o jsonpath='{.status.currentCSV}') \
     -n openshift-lws-operator --timeout=5m
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/job-set -n openshift-jobset-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription job-set -n openshift-jobset-operator -o jsonpath='{.status.currentCSV}') \
     -n openshift-jobset-operator --timeout=5m
   ```

1. Activez les deux opérateurs en créant leurs CR singletons `cluster`. Leurs CRD ne sont enregistrés qu'une fois que les CSV ci-dessus indiquent `Succeeded`, c'est pourquoi cette étape est distincte des abonnements :

   ```bash
   oc apply -f manifests/05-maas/serving-operators/operator-config.yaml
   ```

1. Installez les opérateurs du backend d'observabilité : **Cluster Observability Operator** (COO) et
   **Red Hat build of OpenTelemetry**. Ils fournissent le backend Perses / `MonitoringStack` derrière
   l'onglet **Observe & monitor -> Dashboard** du tableau de bord ; sans eux, l'onglet se charge mais affiche
   **Service Unavailable** :

   ```bash
   oc apply -k manifests/05-maas/observability-operators
   ```

1. Attendez que les deux CSV d'opérateurs atteignent l'état `Succeeded`, puis attendez que l'opérateur RHOAI construise le `MonitoringStack` :

   ```bash
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/cluster-observability-operator -n openshift-cluster-observability-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription cluster-observability-operator -n openshift-cluster-observability-operator -o jsonpath='{.status.currentCSV}') \
     -n openshift-cluster-observability-operator --timeout=5m
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/opentelemetry-product -n openshift-opentelemetry-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription opentelemetry-product -n openshift-opentelemetry-operator -o jsonpath='{.status.currentCSV}') \
     -n openshift-opentelemetry-operator --timeout=5m
   until oc get configmap prometheus-web-tls-ca -n redhat-ods-monitoring >/dev/null 2>&1; do
     echo "waiting for the RHOAI operator to build the MonitoringStack..."; sleep 10
   done
   ```

### Vérification

- Les CSV LWS et JobSet indiquent `Succeeded` :

  ```bash
  oc get csv -n openshift-lws-operator
  oc get csv -n openshift-jobset-operator
  ```
- Le `data-science-monitoringstack` est `Available` et Prometheus est en cours d'exécution :

  ```bash
  oc get monitoringstack data-science-monitoringstack -n redhat-ods-monitoring
  oc get pod -l app.kubernetes.io/name=prometheus -n redhat-ods-monitoring
  ```

La pile d'observabilité étant saine, activons MaaS dans la plateforme et affichons-le dans le tableau de bord.

## Exercice 3c : Activer MaaS dans le DSC et le tableau de bord

1. Activez MaaS dans le `DataScienceCluster` et dans le tableau de bord. Le correctif du DSC active le
   sous-système MaaS, volontairement laissé à l'état `Removed` lors de l'installation :

1. Examinez le manifeste de correctif MaaS du DSC :

   ```bash
   cat manifests/05-maas/enable/dsc-maas-patch-35.yaml
   ```

   ```yaml
   # dsc-maas-patch-35.yaml (3.5)
   spec:
     components:
       aigateway:
         managementState: Managed         # <1>
         modelsAsAService:
           managementState: Managed       # <2>
   ```
   - `<1>` Composant AI Gateway : gère l'infrastructure de la passerelle (Envoy, IPP, routage).
   - `<2>` Sous-système MaaS : déploie le contrôleur MaaS, `maas-api` et les mécanismes d'abonnement et d'authentification. Il était à l'état `Removed` dans le Module 1, car l'activer avant que RHCL et la passerelle n'existent bloque le DSC avec `AIGatewayReady=False`.

   ```bash
   oc patch datasciencecluster default-dsc --type merge \
     --patch-file manifests/05-maas/enable/dsc-maas-patch-35.yaml
   oc patch datasciencecluster default-dsc --type merge \
     --patch-file manifests/05-maas/enable/dsc-genai-patch.yaml
   oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type merge \
     --patch-file manifests/05-maas/enable/dashboard-maas-patch.yaml
   oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type merge \
     --patch-file manifests/05-maas/enable/dashboard-genai-patch.yaml
   ```

   Cela active `aigateway.modelsAsAService` dans le DSC et active les indicateurs de fonctionnalité `modelAsService`,
   `observabilityDashboard` et `genAiStudio` du tableau de bord. Les fonctionnalités de Gen AI Studio
   (notamment **AI asset endpoints**) font partie du workflow MaaS principal dans
   RHOAI 3.5.

1. Redémarrez le tableau de bord pour qu'il prenne en compte les nouveaux indicateurs de fonctionnalité. Les pods du tableau de bord ont démarré avant l'activation de MaaS ; sans ce redémarrage, la vue **Models as a Service** et la navigation **Observe & monitor** n'apparaissent pas :

   ```bash
   oc rollout restart deploy/rhods-dashboard -n redhat-ods-applications
   oc rollout status deploy/rhods-dashboard -n redhat-ods-applications --timeout=3m
   ```
1. Sur les clusters ClusterIP, redémarrez le pod `maas-ui` afin qu'il redécouvre l'URL de la passerelle, maintenant
   que la passerelle et MaaS sont tous deux actifs. Sans ce redémarrage, la page **API keys** affiche
   « maas-api is not available » :

   ```bash
   oc rollout restart deploy/maas-ui -n redhat-ods-applications
   oc rollout status deploy/maas-ui -n redhat-ods-applications --timeout=2m
   ```

1. Appliquez de nouveau le correctif `hostAliases` afin que le pod `maas-ui` puisse joindre le nom d'hôte de la passerelle
   (le redémarrage ci-dessus réinitialise la spécification du déploiement) :

   ```bash
   GW_IP=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].spec.clusterIP}')
   GW_HOST=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')

   oc patch deploy maas-ui -n redhat-ods-applications --type=json \
     -p "[{\"op\":\"add\",\"path\":\"/spec/template/spec/hostAliases\",\"value\":[{\"ip\":\"${GW_IP}\",\"hostnames\":[\"${GW_HOST}\"]}]}]"

   oc rollout status deploy/maas-ui -n redhat-ods-applications --timeout=60s
   ```

   > [!NOTE]
   > Cette étape est propre à cet environnement de lab, dans lequel le réseau des pods ne peut pas atteindre la VIP d'ingress externe du cluster. En production, le pod `maas-ui` résoudrait normalement le nom d'hôte de la passerelle.

1. Créez le tenant MaaS par défaut si le cluster n'en a pas encore. Models-as-a-Service a besoin d'un `AITenant` :
   à partir de celui-ci, le contrôleur crée le namespace `models-as-a-service` (où se trouvent les abonnements),
   la configuration `default-tenant` et le service d'API du tenant. Tant qu'il n'existe pas, le DSC signale
   `default AITenant not yet created` :

   ```bash
   oc get aitenant -A
   # Only if the command above returns nothing:
   oc apply -k manifests/05-maas/tenant
   oc wait --for=condition=ModelsAsAServiceReady datasciencecluster/default-dsc --timeout=10m
   ```

### Vérification

- Le monitoring est prêt : `default-monitoring` indique `True` et le `data-science-monitoringstack`
  est `Available`, avec son pod Prometheus à l'état `3/3 Running` :

  ```bash
  oc get monitoring default-monitoring -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
  oc get monitoringstack data-science-monitoringstack -n redhat-ods-monitoring
  ```
- Après une actualisation du navigateur, le tableau de bord RHOAI affiche la vue **Models as a Service** (AI
  asset endpoints, API keys) ainsi qu'un élément de navigation **Observe & monitor -> Dashboard**.
- Dans **Observe & monitor -> Dashboard**, l'onglet **Cluster** affiche des données en temps réel. L'onglet **Usage**
  devrait également s'afficher (sans erreur `No datasource found`) grâce au `PersesGlobalDatasource`
  créé dans l'exercice 3b.
- Le menu Settings ne contient plus directement d'éléments MaaS. Les abonnements et les stratégies d'authentification
  sont gérés via l'interface MaaS autonome. Les modèles déployés apparaissent dans *Gen AI studio -> AI
  asset endpoints* après les exercices 4 et 5.

Le backend MaaS étant actif et le tableau de bord actualisé, déployons un modèle avec un accès gouverné.

![Tableau de bord d'observabilité MaaS](../../content/modules/ROOT/assets/images/12-maas-observability-dashboard.png)

## Exercice 4 : Déployer le modèle en tant que LLMInferenceService

> [!NOTE]
> Un `LLMInferenceService` est l'objet de service natif de la passerelle utilisé par MaaS : un sur-ensemble de l'`InferenceService` utilisé dans le Module 4. La différence essentielle : il s'enregistre directement auprès de `maas-default-gateway`, de sorte que chaque requête passe par l'application des limites de débit avant d'atteindre vLLM. La CR `MaaSModelRef` n'accepte qu'un `LLMInferenceService` ou un `ExternalModel` ; l'`InferenceService` standard du Module 4 continue d'être servi derrière sa propre route à authentification par jeton et reste inchangé.

Publiez `Granite-3.3-2B-Instruct` sous forme de `LLMInferenceService`, raccordé à la passerelle MaaS.

1. Déployez le modèle en tant que `LLMInferenceService` raccordé à la passerelle MaaS :

   ```bash
   oc apply -k manifests/05-maas/model -n rhoai-deploy
   oc wait --for=condition=Ready llminferenceservice/granite-33-2b-maas -n rhoai-deploy --timeout=15m
   ```

   > [!TIP]
   > Vous utilisez Qwen (voir [Choisir le modèle CPU](module-04-vllm-serving.md#choisir-le-modèle-cpu)) ? Appliquez `manifests/05-maas/model-qwen` et, à l'exercice 5, `manifests/05-maas/subscription-qwen`. Les ressources se nomment `qwen25-05b-maas` et `qwen25-05b-demo`.

### Vérification

- Le `LLMInferenceService` indique `Ready=True` ; le modèle est chargé depuis le modelcar OCI
  (`oci://quay.io/redhat-ai-services/modelcar-catalog:granite-3.3-2b-instruct`) sur l'image vLLM CPU
  prise en charge et rattache sa route à `maas-default-gateway` :

  ```bash
  oc get llminferenceservice granite-33-2b-maas -n rhoai-deploy
  ```

> [!NOTE]
> **Acquittez la barrière de mise à niveau kserve (mises à jour z-stream uniquement). VOUS N'AVEZ PAS BESOIN DE LE FAIRE DANS CE LAB.** Lorsqu'une mise à jour z-stream est disponible
> (par exemple 3.5.0 → 3.5.1), le mécanisme de barrière de mise à niveau de l'opérateur détecte les charges de travail `LLMInferenceService`
> et vérifie si Authorino a activé le TLS applicatif sur son listener gRPC. Dans l'architecture
> Kuadrant, le namespace `kuadrant-system` ne dispose d'aucun sidecar Istio et le TLS du listener d'Authorino est
> volontairement désactivé : l'EnvoyFilter `ext_authz` de Kuadrant se connecte à Authorino en gRPC
> non chiffré. La barrière écrit `Authorino TLS readiness blocking llm-d workloads` dans la clé `ack-3.5-kserve`
> et le DSC signale `AdminAckRequired`, ce qui bloque la réconciliation de tous les composants. Si vous constatez cela,
> acquittez la barrière :
>
> ```bash
> oc patch configmap odh-upgrade-acks -n redhat-ods-operator --type=merge \
>   -p '{"data":{"ack-3.5-kserve":"true"}}'
> ```
>
> Cette opération est sans risque : l'authentification par clé d'API et la limitation de débit de MaaS sont appliquées par le pipeline Kuadrant
> `AuthPolicy` / `TokenRateLimitPolicy`, et non par l'EnvoyFilter `odh-model-controller` que
> vérifie la barrière.

Le modèle est servi via la passerelle. Vous pouvez voir le modèle déployé dans le tableau de bord RHOAI.

![Service du modèle CPU via MaaS](../../content/modules/ROOT/assets/images/13-serving-cpu-model-maas.png)

Mettons maintenant en place la couche de gouvernance : abonnement, stratégie d'authentification et télémétrie.

## Exercice 5 : Publier et gouverner le modèle

Publiez le `LLMInferenceService` via MaaS et gouvernez-le avec un abonnement et une limite de débit
de jetons.

1. Appliquez les CR de gouvernance. Trois ressources fonctionnent ensemble pour publier le modèle via la
   passerelle avec authentification et limitation de débit :

1. Examinez les manifestes des CR de gouvernance :

   ```bash
   ls manifests/05-maas/subscription/
   ```

   ```yaml
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSModelRef                      # <1>
   metadata:
     name: granite-33-2b-maas
     namespace: rhoai-deploy             # <2>
   spec:
     modelRef:
       kind: LLMInferenceService
       name: granite-33-2b-maas
   ---
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSSubscription                  # <3>
   metadata:
     name: granite-33-2b-demo
     namespace: models-as-a-service        # <4>
   spec:
     owner:
       groups:
         - name: system:authenticated:oauth  # <5>
     tokenMetadata:
       costCenter: na                       # <6>
       organizationId: na
     modelRefs:
       - name: granite-33-2b-maas
         namespace: rhoai-deploy
         tokenRateLimits:
           - limit: 100
             window: 1m                     # <7>
   ---
   apiVersion: maas.opendatahub.io/v1alpha1
   kind: MaaSAuthPolicy                    # <8>
   metadata:
     name: granite-33-2b-auth
     namespace: models-as-a-service
   spec:
     subjects:
       groups:
         - name: system:authenticated:oauth
     modelRefs:
       - name: granite-33-2b-maas
         namespace: rhoai-deploy
   ```
   - `<1>` Publie le modèle via MaaS : il apparaît alors dans `/maas-api/v1/models`.
   - `<2>` Doit se trouver dans le **même namespace** que le `LLMInferenceService` qu'elle référence.
   - `<3>` Accorde un budget de jetons et une limite de débit aux appelants.
   - `<4>` Doit se trouver dans `models-as-a-service`, le seul namespace dans lequel `maas-api` lit les abonnements. Un abonnement situé dans tout autre namespace est ignoré sans avertissement.
   - `<5>` `system:authenticated:oauth` : le groupe présenté par les utilisateurs OAuth d'OpenShift. Le groupe `system:authenticated` seul ne correspond jamais à l'AuthPolicy générée, et chaque appel reçoit une erreur 403.
   - `<6>` Valeurs d'espace réservé pour `tokenMetadata`. RHCL 1.4.2 évalue strictement les expressions de label CEL : sans elles, Limitador n'enregistre jamais `authorized_hits` et les panneaux de jetons du tableau de bord Usage restent vides.
   - `<7>` 100 jetons par minute : une valeur volontairement basse pour démontrer la limitation de débit (HTTP 429) dans l'exercice 7.
   - `<8>` Associe l'authentification par clé d'API (Authorino) au modèle publié. Les sujets doivent correspondre aux `owner.groups` de l'abonnement.

   ```bash
   oc apply -k manifests/05-maas/subscription
   ```

   > [!NOTE]
   > Chaque manifeste fixe son propre namespace : la commande n'a donc **pas** d'option `-n`. La `MaaSModelRef` est créée
   > dans le projet du workshop (`rhoai-deploy`, où réside le `LLMInferenceService`), tandis que
   > `MaaSSubscription` et `MaaSAuthPolicy` sont créées dans `models-as-a-service`, le seul namespace
   > dans lequel `maas-api` lit les abonnements (son `MAAS_SUBSCRIPTION_NAMESPACE`).

   Vous pouvez voir l'abonnement et la stratégie d'authentification dans le tableau de bord RHOAI.

   ![Abonnement MaaS et modèle MaaS](../../content/modules/ROOT/assets/images/14-maas-subscription-maas-model.png)

1. Mettez en place la télémétrie par abonnement afin que l'utilisation des jetons sur la passerelle soit ventilée par abonnement. Les deux
   CR ciblent `maas-default-gateway` et s'appuient sur la `MaaSAuthPolicy` que vous venez de créer ; elles sont donc
   appliquées après la gouvernance. Vous **consulterez** ces métriques dans l'exercice 8, après avoir généré du trafic :

1. Examinez les manifestes de télémétrie :

   ```bash
   ls manifests/05-maas/telemetry/
   ```

   ```yaml
   apiVersion: extensions.kuadrant.io/v1alpha1
   kind: TelemetryPolicy                  # <1>
   metadata:
     name: maas-telemetry
     namespace: openshift-ingress
   spec:
     metrics:
       default:
         labels:
           model: responseBodyJSON("/model")       # <2>
           user: auth.identity.userid              # <3>
           subscription: auth.identity.selected_subscription
           organization_id: auth.identity.subscription_info.organizationId
           cost_center: auth.identity.subscription_info.costCenter
     targetRef:
       kind: Gateway
       name: maas-default-gateway
   ---
   apiVersion: telemetry.istio.io/v1
   kind: Telemetry                         # <4>
   metadata:
     name: latency-per-subscription
     namespace: openshift-ingress
   spec:
     selector:
       matchLabels:
         gateway.networking.k8s.io/gateway-name: maas-default-gateway
     metrics:
       - overrides:
           - match:
               metric: REQUEST_DURATION
             tagOverrides:
               subscription:
                 value: request.headers["x-maas-subscription"]  # <5>
   ```
   - `<1>` `TelemetryPolicy` Kuadrant : ajoute au compteur Limitador `authorized_hits` des labels contenant des champs d'identité extraits de la requête authentifiée.
   - `<2>` Nom du modèle extrait du corps de la réponse : alimente la ventilation Usage par modèle.
   - `<3>` Le nom d'utilisateur, l'abonnement, l'organisation et le centre de coûts sont injectés dans les en-têtes de la requête par la `MaaSAuthPolicy` ; la stratégie les relit ici.
   - `<4>` `Telemetry` Istio : ajoute un tag `subscription` à l'histogramme `REQUEST_DURATION` de la passerelle afin que la latence puisse être ventilée par abonnement.
   - `<5>` L'en-tête `x-maas-subscription` est défini par la couche d'authentification après résolution de l'abonnement associé à la clé d'API.

   ```bash
   oc apply -k manifests/05-maas/telemetry
   ```

### Vérification

- Les trois ressources personnalisées MaaS existent et sont prêtes :

  Le modèle apparaît dans **Gen AI studio -> AI asset endpoints** du tableau de bord RHOAI sous le nom `publishers/rhoai-deploy/models/granite-33-2b`, dans le projet `rhoai-deploy`. Vous devrez peut-être actualiser la page pour voir le modèle.

  ![Points de terminaison des ressources d'IA MaaS](../../content/modules/ROOT/assets/images/15-maas-ai-asset-endpoints.png)

  ```bash
  oc get maasmodelref -n rhoai-deploy
  # The subscription and auth policy land in the tenant namespace.
  oc get maassubscription,maasauthpolicy -n models-as-a-service
  ```
- Le tenant par défaut (exercice 3c) est prêt : un `AITenant` nommé
  `models-as-a-service` qui possède le namespace dans lequel sont créés votre abonnement et votre stratégie d'authentification,
  le service `maas-api` propre au tenant et le raccordement authentification/limitation de débit à `maas-default-gateway` :

  ```bash
  oc get aitenant -A
  ```

  > [!NOTE]
  > `AITenant` est l'objet de multi-tenancy de Models-as-a-Service (Technology Preview). Une CR = un tenant : le contrôleur crée le namespace du tenant, déploie le service d'API propre au tenant et le rattache à la passerelle ; la passerelle et le fournisseur d'identité sont des prérequis externes. Ce lab utilise le tenant par défaut (créé à l'exercice 3c s'il manquait) ; des tenants supplémentaires isolent les uns des autres les modèles, les clés d'API et les données d'utilisation. * Les ressources de télémétrie listent `latency-per-subscription` et `maas-telemetry` :

  ```bash
  oc get telemetry,telemetrypolicy -n openshift-ingress
  ```
- Dans le tableau de bord RHOAI, ouvrez **Observe & monitor -> Dashboard**. Les onglets
  **Cluster**, **Models**, **LLM Traffic**, **LLM Utilization**, **Usage** et **LLM Performance**
  devraient désormais tous être présents. L'onglet **Usage** se remplira de données de consommation de jetons une fois
  que vous aurez généré du trafic dans les exercices 6 et 7.

  ![Observabilité MaaS prête](../../content/modules/ROOT/assets/images/44-maas-observe-ready.png)

La gouvernance est en place. Générons une clé d'API et envoyons votre première requête d'inférence gouvernée.

## Exercice 6 : Générer une clé d'API et appeler le modèle

Les clés d'API MaaS peuvent être créées depuis le tableau de bord RHOAI ou depuis la CLI. Nous allons utiliser la CLI pour cet exercice,
mais pour vous montrer la démarche : vous pouvez créer une clé d'API depuis le tableau de bord en cliquant sur l'onglet "API Keys" et en sélectionnant un abonnement dans la liste déroulante. Essayez dès maintenant.

![Création d'une clé d'API MaaS](../../content/modules/ROOT/assets/images/26-maas-api-key-create.png)

Cliquez ensuite sur le bouton "Create API Key". Lorsque vous utilisez le tableau de bord, copiez la clé d'API dans votre presse-papiers pour un usage ultérieur.

![Clé d'API MaaS](../../content/modules/ROOT/assets/images/27-maas-api-key.png)

Utilisons maintenant la CLI pour générer une clé d'API ; exécutez les commandes suivantes dans l'onglet Terminal :

Avec la CLI, MaaS émet les clés d'API via le point de terminaison `maas-api`. Authentifiez-vous avec
votre jeton OpenShift pour générer une clé liée à l'abonnement, puis appelez le modèle via la
passerelle.

1. Déterminez l'hôte de la passerelle et générez une clé d'API (elle n'est renvoyée qu'une seule fois) :

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
   export HOST="https://maas.${CLUSTER_DOMAIN}"
   export API_KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
     -H "Authorization: Bearer $(oc whoami -t)" \
     -H "Content-Type: application/json" \
     -d '{"name":"workshop-key","expiresIn":"1h","subscription":"granite-33-2b-demo"}' | jq -r .key)
   echo "API key: ${API_KEY:0:12}..."
   ```

   La clé d'API doit être renvoyée dans la réponse.

1. Découvrez l'identifiant du modèle publié à partir du catalogue.

   ```bash
   # The gateway and maas-api may still be warming up the first time you call them, so the very first
   # /models request can return a transient non-JSON body (jq then errors with "Invalid numeric
   # literal"). Retry until the catalog parses and reports a ready model.
   for attempt in $(seq 1 20); do
     MODEL_JSON=$(curl -sSk "${HOST}/maas-api/v1/models" -H "Authorization: Bearer ${API_KEY}")
     echo "$MODEL_JSON" | jq -e '[.data[]? | select(.ready==true)][0]' >/dev/null 2>&1 && break
     echo "models catalog not ready yet (attempt ${attempt}/20); retrying..."; sleep 5
   done
   if ! echo "$MODEL_JSON" | jq -e '[.data[]? | select(.ready==true)][0]' >/dev/null 2>&1; then
     echo "ERROR: no ready models in catalog after retries. Check:"
     echo "  oc get maasmodelref,maassubscription -A"
     echo "  oc get authpolicy maas-gateway-auth -n openshift-ingress -o jsonpath='{.status.conditions[?(@.type==\"Enforced\")].status}'"
     echo "Raw catalog response: $MODEL_JSON"
   fi
   # MODEL_ID: the full catalog id (publishers/<ns>/models/<name>) — used for body-based routing.
   export MODEL_ID=$(echo "$MODEL_JSON" | jq -re '[.data[] | select(.ready==true)][0].id')
   # MODEL_NAME: the short name vLLM serves — last segment of the catalog id.
   export MODEL_NAME=$(echo "$MODEL_ID" | sed 's|.*/||')
   # MODEL_PATH: the gateway path for path-based routing (/<namespace>/<resource-name>).
   export MODEL_PATH=$(echo "$MODEL_JSON" | jq -re '[.data[] | select(.ready==true)][0] | ((.url | gsub("^https?://[^/]+"; "")) | if length > 1 then . else null end) // ("/"+.owned_by)')
   echo "Model ID:   $MODEL_ID"
   echo "Model name: $MODEL_NAME"
   echo "Model path: ${HOST}${MODEL_PATH}"
   ```

   La passerelle prend en charge deux modes de routage : **basé sur le corps** (recommandé) et **basé sur le chemin**.

   **Routage basé sur le corps (recommandé).** Envoyez toutes les requêtes vers `${HOST}/v1/chat/completions` et
   indiquez le modèle dans le corps JSON à l'aide de l'`id` complet du catalogue : c'est le même
   modèle compatible OpenAI que celui utilisé par les SDK et les frameworks applicatifs :

   ```bash
   curl -sSk "${HOST}/v1/chat/completions" \
     -H "Authorization: Bearer ${API_KEY}" \
     -H "Content-Type: application/json" \
     -d "{\"model\":\"${MODEL_ID}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}],\"max_tokens\":50}" | jq .
   ```

   ![Réussite d'un appel au modèle MaaS avec routage basé sur le corps](../../content/modules/ROOT/assets/images/16-maas-model-success.png)

   > [!NOTE]
   > **Le routage basé sur le corps exige l'`id` complet du catalogue** (par exemple publishers/rhoai-deploy/models/granite-33-2b), et non le nom court du modèle (`granite-33-2b`). La
   > passerelle résout le modèle à partir du corps et le compare au catalogue : le nom court
   > renvoie une erreur 404. Le routage basé sur le chemin utilise le nom court dans le **corps** et le chemin du namespace
   > dans l'**URL**.

   **Routage basé sur le chemin.** Encodez le modèle dans le chemin de l'URL. Pratique pour le débogage (chaque modèle
   possède une URL distincte), mais cela lie le client à l'organisation des namespaces du cluster :

   ```bash
   curl -sSk "${HOST}${MODEL_PATH}/v1/chat/completions" \
     -H "Authorization: Bearer ${API_KEY}" \
     -H "Content-Type: application/json" \
     -d "{\"model\":\"${MODEL_NAME}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}],\"max_tokens\":50}" | jq .
   ```

> [!NOTE]
> **Le premier appel peut échouer pendant que la passerelle monte en charge.** Juste après le démarrage de la pile MaaS (ou
> la génération d'une nouvelle clé), la toute première requête `/maas-api/v1/models` peut renvoyer un corps non JSON
> transitoire : `jq` signale `Invalid numeric literal` et `MODEL_ID`/`MODEL_PATH` sont vides. Il s'agit
> d'une phase de préchauffage, pas d'un échec : la boucle de nouvelle tentative ci-dessus relance la requête jusqu'à ce que le catalogue soit analysable, et les
> appels suivants réussissent. De même, la première complétion **chat** peut être lente (moteur vLLM à froid, ~30 s) et peut
> même expirer une fois : relancez-la et elle répondra en quelques secondes.

### Vérification

- La requête de chat renvoie **HTTP 200** avec une complétion. Une requête sans en-tête `Authorization`
  renvoie **HTTP 401**. Si vous obtenez une erreur `jq: parse error`, vous rencontrez peut-être une erreur **HTTP 429 - Too Many Requests** : attendez quelques secondes et réessayez.

Vérifions maintenant que la limite de l'abonnement est réellement appliquée, et pas seulement définie.

## Exercice 7 : Démontrer la limitation de débit

1. Envoyez des requêtes au-delà de la limite de jetons de l'abonnement et observez la limitation. Cette étape réutilise les
   variables `$HOST`, `$API_KEY`, `$MODEL_ID` et `$MODEL_PATH` exportées à l'étape précédente :

   ```bash
   for i in $(seq 1 16); do
     curl -sSk -o /dev/null -w "%{http_code}\n" "${HOST}/v1/chat/completions" \
       -H "Authorization: Bearer ${API_KEY}" -H "Content-Type: application/json" \
       -d "{\"model\":\"${MODEL_ID}\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":32}"
   done | sort | uniq -c
   ```

### Vérification

- Les requêtes dépassant la limite de l'abonnement renvoient **HTTP 429**.

Le limiteur de débit fonctionne. Voyons maintenant ces erreurs 429, ainsi que la consommation de jetons qui les sous-tend, dans la pile de métriques.

![Limitation de débit MaaS](../../content/modules/ROOT/assets/images/17-maas-rate-limit.png)

## Exercice 8 : Consulter les métriques du moteur et la télémétrie MaaS

> [!NOTE]
> Deux chemins de métriques distincts convergent ici vers le tableau de bord. Les **métriques du moteur** (séries `kserve_vllm:*`) circulent de vLLM → `ServiceMonitor` → User Workload Monitoring (exercice 3a) → Thanos Querier → la page **Observe -> Metrics** de la console OpenShift Container Platform. La **télémétrie MaaS** (`authorized_hits`, `limited_calls`) circule du limiteur de débit Limitador → `Telemetry` Istio + `TelemetryPolicy` Kuadrant (exercice 5) → la vue **Observe & monitor** du tableau de bord RHOAI. Elles mesurent des choses différentes : les métriques du moteur montrent ce que vLLM a traité ; la télémétrie MaaS montre ce que la passerelle a décompté au titre de la limite de l'abonnement.

Le trafic des exercices 6 et 7 a alimenté ces deux chemins.

1. Consultez le **débit du moteur vLLM**. Dans la console OpenShift Container Platform, accédez à **Observe -> Metrics** et exécutez ces
   requêtes. Le workshop sollicite le modèle par courtes rafales manuelles : un `rate(...)` instantané
   affiche donc 0 la plupart du temps ; un `increase(...)` sur une fenêtre capture les jetons réellement
   traités par le moteur au cours des 15 dernières minutes :

   ```promql
   sum(increase(kserve_vllm:prompt_tokens_total[15m]))
   ```

   ```promql
   sum(increase(kserve_vllm:generation_tokens_total[15m]))
   ```

   ```promql
   kserve_vllm:kv_cache_usage_perc
   ```

   ![Métriques vLLM](../../content/modules/ROOT/assets/images/18-maas-vllm-metrics.png)

   > [!NOTE]
   > Il s'agit d'expressions PromQL : collez-les dans le champ de requête **Observe -> Metrics** de la console OpenShift, et non dans le terminal. Les `prompt_tokens` sont les jetons d'entrée lus par le moteur ; les `generation_tokens` sont les jetons de sortie qu'il a produits. `kv_cache_usage_perc` est la jauge du cache KV (l'ancien nom `gpu_cache_usage_perc` n'existe plus dans cette version de vLLM) ; elle reste proche de 0 pour un modèle CPU faiblement chargé et augmente sous charge simultanée. La profondeur de file d'attente (`kserve_vllm:num_requests_waiting`) n'augmente qu'avec du trafic simultané ; elle reste donc à 0 ici. Vous la ferez monter et l'utiliserez pour la mise à l'échelle dans le [Module 6 : Mise à l'échelle avec llm-d](module-06-llmd-scaling.md).

1. Consultez la **télémétrie MaaS par abonnement**, c'est-à-dire les métriques directement liées à la limite de débit de jetons
   de l'abonnement (100 jetons / 1 minute). Elles proviennent de Limitador (le limiteur de débit de Models-as-a-Service)
   et sont étiquetées par abonnement par la `TelemetryPolicy` de l'exercice 5 ; contrairement aux métriques du moteur
   ci-dessus, elles sont donc ventilées par `subscription` :

   ```promql
   authorized_hits{subscription="granite-33-2b-demo"}
   ```

   ```promql
   increase(authorized_hits{subscription="granite-33-2b-demo"}[1m])
   ```

   ```promql
   limited_calls{subscription="granite-33-2b-demo"}
   ```

   `authorized_hits` est le total cumulé des jetons décomptés au titre de l'abonnement : c'est le
   compteur sur lequel la limite est appliquée ; il s'agit donc des décomptes de jetons du moteur vus du côté de la gouvernance.
   `increase(authorized_hits[...][1m])` correspond aux jetons consommés au cours de la dernière minute, soit exactement la fenêtre d'une minute
   mesurée par la règle `limit: 100 / window: 1m` : observez cette valeur approcher 100 à mesure que vous envoyez du trafic.
   `limited_calls` est le nombre de requêtes rejetées avec HTTP 429 une fois cette fenêtre épuisée,
   c'est-à-dire ce que vous avez déclenché dans l'exercice 7.

   ![Métriques des limites MaaS](../../content/modules/ROOT/assets/images/19-maas-limits-metrics.png)

1. Consultez la même télémétrie dans le tableau de bord. Dans le tableau de bord RHOAI, ouvrez *Observe &
   monitor -> Dashboard* ; les panneaux d'utilisation des jetons ventilent le compteur `authorized_hits` par
   abonnement. Si le tableau de bord n'affiche que l'utilisation agrégée, vérifiez que la `Telemetry` Istio et la
   `TelemetryPolicy` Kuadrant de l'exercice 5 existent :

   ```bash
   oc get telemetry,telemetrypolicy -n openshift-ingress
   ```

   ![Métriques du tableau de bord Observe MaaS](../../content/modules/ROOT/assets/images/20-maas-observe-dashboard-metrics.png)

### Vérification

- `sum(increase(kserve_vllm:generation_tokens_total[15m]))` renvoie un nombre de jetons non nul pour le
  modèle servi `granite-33-2b`.
- `authorized_hits{subscription="granite-33-2b-demo"}` renvoie le total cumulé de jetons, et
  `limited_calls{subscription="granite-33-2b-demo"}` est non nul (les erreurs 429 de l'exercice 7).
- Le tableau de bord Models-as-a-Service affiche la consommation de jetons par abonnement reflétant le trafic des exercices 6 et 7.

## Exercice 9 : Tester dans le playground Gen AI

Le playground Gen AI est une fonctionnalité distincte de RHOAI, reposant sur
l'opérateur **OGX**.
Les modules précédents ne l'activent pas ; cet exercice l'active donc, puis converse avec le modèle
servi. Le modèle `granite-33-2b` a déjà été publié en tant que point de terminaison de ressource d'IA dans le Module 4 (le
label `opendatahub.io/genai-asset` sur son `InferenceService`) ; une fois le playground activé, le
modèle peut donc y être sélectionné sans autre modification.

1. Activez le backend Gen AI studio dans le `DataScienceCluster` et affichez l'entrée de navigation dans le
   tableau de bord (`genAiStudio` a déjà été défini dans l'exercice 3c pour la version 3.5) :

   ```bash
   oc patch datasciencecluster default-dsc --type merge \
     --patch-file manifests/05-maas/enable/dsc-genai-patch-35.yaml
   ```

1. Attendez que le backend soit opérationnel :

   ```bash
   oc wait --for=condition=OGXReady datasciencecluster/default-dsc --timeout=5m
   ```

1. Avant d'utiliser le playground pour interroger le modèle, nous devons mettre à jour la limite de débit de jetons.

   > [!IMPORTANT]
   > Mettez à jour la limite de débit de jetons (100 jetons / 1 minute) dans le menu **Settings -> MaaS Governance -> Subscriptions**. Le playground passe par la passerelle MaaS : il est donc lui aussi soumis à la limite d'abonnement de 100 jetons/min, et même une courte conversation peut déclencher une erreur **HTTP 429**.

   Modifiez l'abonnement :

   ![Modification de l'abonnement MaaS](../../content/modules/ROOT/assets/images/46-edit-subscription.png)

   pour mettre à jour la limite de débit de jetons :

   ![Modification de l'abonnement MaaS](../../content/modules/ROOT/assets/images/47-update-rate-limit.png)

   à 1000 jetons / 1 minute :

   ![Modification de l'abonnement MaaS](../../content/modules/ROOT/assets/images/48-save-rate-limit.png)

1. Dans le tableau de bord RHOAI, ouvrez **Gen AI studio -> Playground** (rechargez le tableau de bord si
   l'entrée de navigation n'est pas encore apparue). Utilisez le projet rhoai-deploy. Si c'est la première fois que le projet utilise le playground, cliquez sur
   **Create playground** pour provisionner la distribution
   OGX
   propre au projet, puis sélectionnez le modèle `granite-33-2b`.

   ![Création du playground MaaS](../../content/modules/ROOT/assets/images/45-create-playground.png)

   Le provisionnement du playground prend une à deux minutes.

1. Appliquez un correctif au playground afin que son backend Llama Stack puisse joindre la passerelle. Le déploiement
   du playground appelle la passerelle via son nom d'hôte externe et, sur ce cluster, le réseau des pods
   ne peut pas atteindre la VIP d'ingress externe : ajoutez une entrée `hostAliases` afin que le pod
   résolve directement le nom d'hôte de la passerelle vers le service de la passerelle :

   ```bash
   GW_IP=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].spec.clusterIP}')
   GW_HOST=$(oc get svc -n openshift-ingress \
     -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
     -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')

   oc patch deploy lsd-genai-playground -n rhoai-deploy --type=merge \
     -p '{"spec":{"template":{"spec":{"hostAliases":[{"ip":"'"${GW_IP}"'","hostnames":["'"${GW_HOST}"'"]}]}}}}'

   oc rollout status deploy/lsd-genai-playground -n rhoai-deploy --timeout=120s
   ```

   > [!NOTE]
   > Il s'agit du même contournement propre à l'environnement que le correctif `maas-ui` de l'exercice 3 du Module 5. Sans lui, chaque conversation dans le playground échoue avec `[server_error] An unexpected error occurred while generating the response`, car la requête n'atteint jamais la passerelle.

1. Dans le Playground, le modèle et l'abonnement devraient être sélectionnés et prêts à l'emploi. Envoyez un prompt ; dans cet exemple, nous demandons `why is the sky blue?`.

   ![Playground Gen AI MaaS](../../content/modules/ROOT/assets/images/21-maas-genai-playground.png)

   La réponse devrait s'afficher dans le playground. Si vous commencez à obtenir une erreur `429 Too Many Requests`, vous avez dépassé la limite de débit de jetons.

### Vérification

- Le `DataScienceCluster` indique que le backend est prêt :

  ```bash
  oc get datasciencecluster default-dsc \
    -o jsonpath='{.status.conditions[?(@.type=="OGXReady")].status}{"\n"}'
  ```

  > [!NOTE]
  > Si `OGXReady` est `False` et que le message du DSC mentionne un `spec.selector` immuable, le déploiement
  > OGX a été créé par une version précédente de RHOAI avec des labels supplémentaires. Corrigez-le par une suppression
  > ponctuelle ; l'opérateur le recrée correctement :
  >
  > ```bash
  > oc delete deployment ogx-k8s-operator-controller-manager -n redhat-ods-applications
  > oc wait --for=condition=OGXReady datasciencecluster/default-dsc --timeout=3m
  > ```

  Cette commande renvoie `True`.
- Le modèle `granite-33-2b` apparaît comme point de terminaison sélectionnable dans le playground et renvoie une réponse.

## Exercice 10 (facultatif, GPU) : Publier le modèle Gemma via MaaS

Si votre cluster dispose d'un GPU NVIDIA ([Module 0](module-00-gpu-prerequisites.md)), vous pouvez publier
**Gemma 4 26B-A4B** via MaaS à côté du modèle CPU. MaaS gouverne les ressources `LLMInferenceService` et
`ExternalModel`, et non les simples ressources `InferenceService` : cet exercice déploie donc Gemma comme
`LLMInferenceService` GPU relié à la passerelle MaaS. Il utilise le même modelcar Red Hat issu du catalogue de
modèles RHOAI et la même image vLLM CUDA que l'`InferenceService` GPU.

> [!IMPORTANT]
> Le `LLMInferenceService` demande un GPU entier. Sur un cluster à un seul GPU, arrêtez d'abord
> l'`InferenceService` Gemma, car les deux ne peuvent pas occuper le même GPU :
>
> ```bash
> oc annotate inferenceservice gemma-4-26b-a4b -n rhoai-deploy serving.kserve.io/stop=true --overwrite
> ```
>
> Avec deux GPU ou plus, les deux fonctionnent côte à côte.

1. Examinez le manifeste du modèle :

   ```bash
   cat manifests/05-maas/model-gemma/llminferenceservice.yaml
   ```

   ```yaml
   metadata:
     annotations:
       opendatahub.io/hardware-profile-name: nvidia-gpu                                     # <5>
       opendatahub.io/hardware-profile-namespace: redhat-ods-applications
   spec:
     model:
       uri: "oci://registry.redhat.io/rhai/modelcar-redhatai-gemma-4-26b-a4b-it-nvfp4:3.0"  # <1>
       name: gemma-4-26b-a4b                                                                # <2>
     router:
       gateway:
         refs:
           - name: maas-default-gateway                                                     # <3>
             namespace: openshift-ingress
     template:
       containers:
         - name: main
           image: registry.redhat.io/rhaii/vllm-cuda-rhel9@sha256:b75c...                   # <4>
   ```
   - `<1>` Version NVFP4 (environ 16 Go), dimensionnée pour les GPU de 24 Go comme le L4. Sur les GPU de 40 Go ou plus, appliquez plutôt `manifests/05-maas/model-gemma-h100` (H100) ou `manifests/05-maas/model-gemma-large` (A100, L40S) : version FP8, contexte de 32K.
   - `<2>` L'identifiant de modèle OpenAI que les clients envoient.
   - `<3>` Rattache le modèle à la passerelle MaaS, comme le modèle CPU de l'Exercice 4.
   - `<4>` L'image vLLM CUDA du `vllm-cuda-runtime-template` de RHOAI 3.5.
   - `<5>` Le profil matériel `nvidia-gpu` ([Module 3](module-03-model-serving-platform.md), Exercice 6). Le webhook d'admission renseigne ses ressources (4 CPU, 32Gi, un GPU entier), son sélecteur de nœud GPU et sa tolérance : le manifeste n'en définit donc aucun. Créez d'abord les profils.

1. Déployez le modèle et ses ressources de gouvernance. L'abonnement autorise 100 000 jetons par minute,
   car le GPU sert bien plus de jetons que les modèles CPU :

   ```bash
   oc apply -k manifests/05-maas/model-gemma -n rhoai-deploy
   oc wait --for=condition=Ready llminferenceservice/gemma-4-26b-a4b-maas -n rhoai-deploy --timeout=30m
   oc apply -k manifests/05-maas/subscription-gemma
   ```

   > [!NOTE]
   > Sur un cluster à un seul GPU, réappliquer un manifeste de modèle *modifié* reste bloqué : l'ancien pod garde le GPU jusqu'à ce que le nouveau soit prêt, et le nouveau attend le GPU. Supprimez le modèle (`oc delete -k manifests/05-maas/model-gemma -n rhoai-deploy`), puis appliquez-le de nouveau.

1. Créez une clé d'API pour l'abonnement Gemma et appelez le modèle via la passerelle :

   ```bash
   export GEMMA_KEY=$(curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
     -H "Authorization: Bearer $(oc whoami -t)" -H "Content-Type: application/json" \
     -d '{"name":"gemma-key","expiresIn":"1h","subscription":"gemma-4-26b-a4b-demo"}' | jq -r .key)
   curl -sSk "${HOST}/rhoai-deploy/gemma-4-26b-a4b-maas/v1/chat/completions" \
     -H "Authorization: Bearer ${GEMMA_KEY}" -H "Content-Type: application/json" \
     -d '{"model":"gemma-4-26b-a4b","messages":[{"role":"user","content":"Why is the sky blue? One sentence."}],"max_tokens":60}' \
     | jq -r '.choices[0].message.content'
   ```

### Vérification

- `oc get llminferenceservice gemma-4-26b-a4b-maas -n rhoai-deploy` indique `READY=True`, le catalogue
  MaaS liste `publishers/rhoai-deploy/models/gemma-4-26b-a4b`, et l'appel renvoie une réponse
  en une ou deux secondes.

> [!NOTE]
> **Modèle GPU alternatif.** `manifests/05-maas/model-ministral` et `manifests/05-maas/subscription-ministral` publient **Ministral 3 14B Instruct** (FP8, environ 16 Go, catalogue de modèles RHOAI) de la même manière, sous le nom `ministral-3-14b-maas`. Il tient lui aussi sur un seul GPU de 24 Go comme le L4 ; sur un seul GPU, il remplace Gemma. Sur des GPU H100 (Hopper), utilisez plutôt `manifests/05-maas/model-ministral-h100` : même modèle et même abonnement, avec un contexte de 64K et le profil matériel `nvidia-h100`. **Mistral Large 3** (675B) ne tient pas sur des GPU L4 : sa plus petite version nécessite environ 403 Go de mémoire GPU (8x H100 ou A100 80 Go, ou plus).

## Résumé du module

**Ce que vous avez accompli :**

- Mise en place de la pile Models-as-a-Service complète : PostgreSQL, passerelle (Red Hat Connectivity Link/Kuadrant), User Workload Monitoring, opérateurs du chemin de service et backend d'observabilité
- Publication de `Granite-3.3-2B-Instruct` en tant que `LLMInferenceService` gouverné par une `MaaSSubscription` avec une limite de débit de 100 jetons/minute
- Génération d'une clé d'API, appel du modèle via la passerelle, déclenchement de la limitation de débit (HTTP 429) et observation de la télémétrie des jetons par abonnement

**Points clés à retenir :**

- L'ordre est essentiel : la base de données doit être opérationnelle avant l'activation de MaaS dans le DSC, et les opérateurs du chemin de service (LWS, JobSet) doivent être installés avant l'activation de MaaS
- `LLMInferenceService` est l'objet natif de la passerelle utilisé par MaaS : il s'enregistre directement auprès de la passerelle ; `MaaSModelRef` n'accepte pas un `InferenceService` standard
- Tout repose sur un `AITenant` par défaut (`models-as-a-service`) : l'objet de multi-tenancy dont le contrôleur crée le namespace du tenant, le service `maas-api` propre au tenant et le rattachement à la passerelle ; des tenants supplémentaires (Technology Preview) isolent les modèles, les clés d'API et les données d'utilisation
- Deux chemins de métriques alimentent le tableau de bord : les métriques du moteur vLLM via User Workload Monitoring → Thanos, et la télémétrie des jetons MaaS via Limitador → `TelemetryPolicy` Kuadrant

**Étapes suivantes :**

Passez au [Module 5a : Modèles externes](module-05a-external-models.md) pour publier des modèles externes.

## Références

- Documentation produit Red Hat :
  - [Gouverner l'accès aux LLM avec Models-as-a-Service](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/govern_llm_access_with_models-as-a-service/index)
  - [Expérimenter avec des modèles dans le playground Gen AI](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/experimenting_with_models_in_the_gen_ai_playground/index)
  - [Gestion et surveillance des modèles](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/managing_and_monitoring_models/index)
  - [Red Hat Connectivity Link 1.4 — Installation de Connectivity Link](https://docs.redhat.com/en/documentation/red_hat_connectivity_link/1.4/html/installing_connectivity_link/index)
- Code de référence :
  - [opendatahub-io/models-as-a-service](https://github.com/opendatahub-io/models-as-a-service) (upstream)
  - [vllm-project/vllm](https://github.com/vllm-project/vllm) (métriques du moteur)

---

[← Module 4 : Service de modèles avec vLLM](module-04-vllm-serving.md) | [Sommaire](README.md) | [Module 5a : Modèles externes →](module-05a-external-models.md)
