<!-- Traduction française de docs/module-01-install-connected.md (source : content/modules/ROOT/pages/module-01-install-connected.adoc). Mettre à jour lorsque la version anglaise change. -->

# Module 1 : Installation de RHOAI (connectée)

Avant de pouvoir servir le moindre modèle, vous devez installer Red Hat OpenShift AI 3.5. Dans ce module, vous installez
l'opérateur sur un cluster OpenShift Container Platform **connecté** et vous créez un `DataScienceCluster` qui active les
composants dont dépend la suite de l'atelier.

## Prérequis

- Un cluster OpenShift Container Platform **connecté** avec un accès cluster-admin (voir [Connexion à l'environnement](getting-connected.md))
- Une session CLI `oc` connectée au cluster
- Un pull secret de cluster disposant des droits `registry.redhat.io` pour RHOAI
- **Clusters GPU uniquement :** Node Feature Discovery, le NVIDIA GPU Operator et une `ClusterPolicy` prête
  ([Module 0](module-00-gpu-prerequisites.md)). Installez-les avant RHOAI. Les clusters CPU uniquement peuvent ignorer cette étape.

## Objectifs d'apprentissage

À la fin de ce module, vous serez en mesure de :

- Installer l'opérateur Red Hat OpenShift AI dans le namespace `redhat-ods-operator`
- Créer un `DataScienceCluster` (DSC) qui active le dashboard et KServe
- Accéder au dashboard RHOAI et vous y connecter
- Vérifier que les namespaces RHOAI prédéfinis existent

## Exercice 1 : Installer l'opérateur RHOAI

1. Appliquez le namespace, l'operator group et la subscription de l'opérateur :

   ```bash
   oc apply -f manifests/01-install/operator/namespace.yaml
   oc apply -f manifests/01-install/operator/operatorgroup.yaml
   oc apply -f manifests/01-install/operator/subscription-35.yaml
   ```

1. Attendez que la ClusterServiceVersion (CSV) de l'opérateur atteigne l'état `Succeeded` :

   ```bash
   oc wait csv -n redhat-ods-operator \
     -l operators.coreos.com/rhods-operator.redhat-ods-operator \
     --for=create --timeout=5m
   oc wait csv -n redhat-ods-operator \
     -l operators.coreos.com/rhods-operator.redhat-ods-operator \
     --for=jsonpath='{.status.phase}'=Succeeded --timeout=15m
   ```

   > [!NOTE]
   > La CSV n'existe pas tant qu'OLM ne l'a pas créée, quelques instants après la subscription, et `oc wait` n'interroge que des ressources déjà existantes — d'où les deux attentes. `--for` n'accepte qu'une seule condition : les vérifications create et jsonpath ne peuvent donc pas être combinées en une seule commande. Nécessite `oc` 4.20 ou version ultérieure.

   Dans la console OpenShift, vous pouvez constater que l'opérateur est installé.

   ![Installation de l'opérateur RHOAI](../../content/modules/ROOT/assets/images/01-install-rhoai-operator.png)

### Vérification

- La CSV `rhods-operator.*` indique `PHASE=Succeeded` :

  ```bash
  oc get csv -n redhat-ods-operator -o jsonpath='{.items[?(@.spec.displayName=="Red Hat OpenShift AI")].status.phase}{"\n"}'
  ```

Maintenant que l'opérateur fonctionne, indiquons-lui ce qu'il doit faire en créant le `DataScienceCluster`.

## Exercice 2 : Créer le DataScienceCluster

La `DSCInitialization` (DSCI) définit les valeurs par défaut à l'échelle du cluster — supervision, approbation des autorités de certification (CA) et
namespace des applications — tandis que le `DataScienceCluster` (DSC) détermine quels composants sont
actifs.

La DSCI est appliquée une seule fois et change rarement :

1. Examinez le manifeste DSCInitialization (DSCI) :

   ```bash
   cat manifests/01-install/dsc/dscinitialization.yaml
   ```

   ```yaml
   apiVersion: dscinitialization.opendatahub.io/v1
   kind: DSCInitialization
   metadata:
     name: default-dsci
   spec:
     applicationsNamespace: redhat-ods-applications  # <1>
     monitoring:
       managementState: Managed                      # <2>
       metrics:
         retention: 90d
         storage:
           size: 5Gi
       namespace: redhat-ods-monitoring              # <3>
     trustedCABundle:
       managementState: Managed                      # <4>
       customCABundle: ""
   ```
   - `<1>` Le namespace dans lequel s'exécutent les composants principaux de RHOAI (dashboard, contrôleur de modèles).
   - `<2>` Active la MonitoringStack data science (Prometheus + Thanos + Perses) dans le namespace de supervision — nécessaire pour le tableau de bord d'observabilité à partir du Module 5.
   - `<3>` Le namespace de supervision dans lequel sont déployés Prometheus, Thanos et les tableaux de bord Perses.
   - `<4>` Injecte le bundle CA du cluster dans les pods gérés par RHOAI. Laissez `customCABundle` vide pour utiliser la valeur par défaut du cluster ; renseignez-le avec une chaîne PEM pour une CA personnalisée (par exemple un proxy d'entreprise).

1. Examinez le manifeste DataScienceCluster (DSC). Le DSC contrôle chaque sous-système RHOAI
   via `managementState: Managed | Removed` — passez en revue les sections clés avant de l'appliquer :

   ```bash
   cat manifests/01-install/dsc/datasciencecluster.yaml
   ```

   ```yaml
   apiVersion: datasciencecluster.opendatahub.io/v1
   kind: DataScienceCluster
   metadata:
     name: default-dsc
   spec:
     components:
       dashboard:
         managementState: Managed                    # <1>
       kserve:
         managementState: Managed                    # <2>
         nim:
           managementState: Managed
         rawDeploymentServiceConfig: Headless
       aigateway:
         managementState: Managed                    # <3>
         modelsAsAService:
           managementState: Removed                  # <4>
       workbenches:
         managementState: Managed
       datasciencepipelines:
         managementState: Managed
       modelregistry:
         managementState: Managed
         registriesNamespace: rhoai-model-registries  # <5>
       ogx:
         managementState: Removed                    # <6>
   ```
   - `<1>` Dashboard RHOAI — la console web de tous les utilisateurs de la plateforme.
   - `<2>` KServe — le runtime de service mono-modèle utilisé pour les charges de travail vLLM et llm-d.
   - `<3>` AI Gateway — le composant de la version 3.5 qui gère l'infrastructure de passerelle MaaS.
   - `<4>` `modelsAsAService` est volontairement à `Removed` lors de l'installation. Le Module 5 l'active **après** le déploiement de Red Hat Connectivity Link et de la passerelle — l'activer maintenant bloquerait le DSC avec `AIGatewayReady=False`.
   - `<5>` Namespace du Model Registry — doit correspondre à celui que vous référencez à partir du Module 3.
   - `<6>` Gen AI studio (OGX) — activé ultérieurement via un patch distinct dans le Module 5.

1. Appliquez la DSCInitialization et le DataScienceCluster :

   ```bash
   oc apply -k manifests/01-install/dsc
   ```

1. Attendez que le DSC passe à l'état `Ready` :

   ```bash
   oc wait datasciencecluster/default-dsc --for=condition=Ready --timeout=15m
   ```

   Dans la console OpenShift, utilisez `Search` pour trouver les `DataScienceClusters` et vérifiez que `default-dsc` indique `Ready`.

   ![DataScienceCluster prêt](../../content/modules/ROOT/assets/images/02-dsc-ready.png)

### Vérification

- Le DSC indique la phase `Ready` :

  ```bash
  oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}{"\n"}'
  ```

Le cluster étant prêt, ouvrons le dashboard pour découvrir RHOAI du point de vue de l'administrateur de la plateforme.

## Exercice 3 : Ouvrir le dashboard RHOAI

1. Connectez-vous au dashboard RHOAI intégré dans l'onglet showroom du panneau de droite (il peut être nécessaire d'actualiser la page). Vous pouvez également récupérer la route du dashboard et l'ouvrir dans un navigateur (facultatif) :

   ```bash
   oc get route rhods-dashboard -n redhat-ods-applications -o jsonpath='https://{.spec.host}{"\n"}'
   ```

1. Utilisez les identifiants fournis dans le guide de connexion de l'atelier pour vous connecter à la page d'accueil de RHOAI.

### Vérification

La page d'accueil de RHOAI se charge :

![Page d'accueil du dashboard RHOAI](../../content/modules/ROOT/assets/images/03-rhoai-dashboard.png)

- La route du dashboard renvoie HTTP 200 et la page d'accueil s'affiche.

> [!TIP]
> Prenez un moment pour vous familiariser avec le dashboard. La navigation de gauche comprend **Data Science Projects**, **Model Serving** et **Settings**. En tant qu'administrateur de la plateforme, vous voyez également le menu **Settings**, dans lequel vous activerez des fonctionnalités lors des modules suivants. Tout ce que le dashboard expose peut également être contrôlé via `oc` — c'est précisément ce que fait la suite de cet atelier.

Le dashboard étant validé, vérifions la structure de namespaces sur laquelle il repose.

## Exercice 4 : Vérifier les namespaces prédéfinis

1. Vérifiez que les namespaces prédéfinis existent :

   ```bash
   oc get ns redhat-ods-operator redhat-ods-applications rhods-notebooks
   ```

### Vérification

- Les trois namespaces existent et sont à l'état `Active`.

## Exercice 5 (facultatif) : Workbench Code Server

Pour disposer d'une vue IDE des manifestes de l'atelier, déployez un workbench Code Server dans RHOAI.
Le dépôt a déjà été cloné localement dans l'onglet Terminal — cette étape n'est qu'une commodité si vous souhaitez utiliser un éditeur de code (IDE).

1. Dans le dashboard RHOAI, accédez à **Projects**

1. Créez (`Create`) un nouveau projet nommé `code-server` (ou utilisez simplement le projet `rhoai-deploy` s'il existe déjà).

   ![Créer le projet Code Server](../../content/modules/ROOT/assets/images/38-create-code-server-project.png)

1. Cliquez sur **Create workbench** et renseignez les informations suivantes (les autres champs peuvent conserver leur valeur par défaut) :

   | Champ | Valeur |
   |---|---|
   | Name | `code-server` |
   | Image selection | Code Server |

   ![Créer le workbench Code Server](../../content/modules/ROOT/assets/images/36-code-server-workbench.png)

1. Cliquez sur **Create workbench** et attendez que le workbench atteigne l'état `Ready`. Le téléchargement de l'image du workbench peut prendre une à deux minutes. Cliquez sur le
   lien du workbench pour ouvrir Code Server dans un nouvel onglet.

   ![Code Server prêt](../../content/modules/ROOT/assets/images/40-code-server-ready.png)

1. Cliquez sur le lien `Mark Done` du panneau d'accueil du workbench pour le fermer, puis utilisez le lien `Clone Git Repository` sous `Start` pour cloner le dépôt de l'atelier (`URL`) :

   ```text
   https://github.com/jfbourque/ph-deploy-configure-rhoai
   ```

   ![Clonage Git dans Code Server](../../content/modules/ROOT/assets/images/39-code-server-git-clone.png)

1. Conservez la destination par défaut du dépôt, `/opt/app-root/src`, puis cliquez sur **Select as Repository Destination**.

   ![Destination du clonage Git dans Code Server](../../content/modules/ROOT/assets/images/41-code-server-git-clone-destination.png)

1. Le clonage Git s'exécute, puis vous êtes invité à ouvrir le dépôt. Cliquez sur **Open**.

   ![Ouverture du dépôt cloné dans Code Server](../../content/modules/ROOT/assets/images/42-code-server-git-clone-open.png)

1. Vous disposez désormais d'un IDE complet avec l'arborescence des manifestes, la coloration syntaxique YAML et un
   terminal intégré — pratique pour parcourir les overlays Kustomize et les charts Helm utilisés tout au long de l'atelier.

   ![Code Server avec le dépôt cloné](../../content/modules/ROOT/assets/images/37-code-server-git-clone.png)

## Récapitulatif du module

**Ce que vous avez accompli :**

- Installé l'opérateur Red Hat OpenShift AI et vérifié que sa CSV a atteint l'état `Succeeded`
- Créé un `DataScienceCluster` qui a activé le dashboard et KServe
- Vous être connecté au dashboard RHOAI et avoir vérifié les namespaces prédéfinis

**Points clés à retenir :**

- Opérateur + DSC constituent une installation en deux étapes : l'opérateur est le moteur, le DSC la configuration
- Le `DataScienceCluster` détermine quels composants RHOAI sont actifs — vous y reviendrez dans les modules suivants
- Trois namespaces (`redhat-ods-operator`, `redhat-ods-applications`, `rhods-notebooks`) définissent l'empreinte de RHOAI sur le cluster

**Étapes suivantes :**

Si votre cluster est isolé (air-gapped), suivez le [Module 2](module-02-install-disconnected.md) pour mettre en miroir les images et effectuer l'installation depuis un registre privé. Sinon, passez directement au [Module 3](module-03-model-serving-platform.md) pour configurer la plateforme de service de modèles.

## Références

- Documentation produit Red Hat :
  - [Installation et désinstallation d'OpenShift AI Self-Managed](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/installing_and_uninstalling_openshift_ai_self-managed/index)
- Code de référence de l'opérateur RHOAI :
  - [opendatahub-io/opendatahub-operator](https://github.com/opendatahub-io/opendatahub-operator)

Cela remplit la condition préalable « RHOAI prêt ».

Vous pouvez atteindre le même état final par le chemin déconnecté décrit dans le [Module 2](module-02-install-disconnected.md).

Ensuite, suivez le [Module 3](module-03-model-serving-platform.md) pour configurer le service de modèles.

---

[← Module 0 : Prérequis GPU (facultatif)](module-00-gpu-prerequisites.md) | [Sommaire](README.md) | [Module 2 : Installation (déconnectée) →](module-02-install-disconnected.md)
