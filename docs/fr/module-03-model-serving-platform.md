<!-- Traduction française de docs/module-03-model-serving-platform.md (source : content/modules/ROOT/pages/module-03-model-serving-platform.adoc). Mettre à jour lorsque la version anglaise change. -->

# Module 3 : Configurer la plateforme de service de modèles

Une fois RHOAI installé, la plateforme de service de modèles doit être préparée avant de pouvoir
déployer des modèles. Dans ce module, vous activez le service mono-modèle KServe et rendez le runtime vLLM CPU
préinstallé disponible dans votre projet. Les poids des modèles sont récupérés depuis des images OCI modelcar publiques : aucun
stockage objet n'est donc nécessaire. La configuration d'une connexion au stockage objet est ignorée dans cet atelier
et n'est fournie qu'à titre de référence.

## Objectifs d'apprentissage

À la fin de ce module, vous serez en mesure de :

- Activer le service de modèles (service mono-modèle KServe) pour les projets
- Rendre le `ServingRuntime` vLLM CPU (x86) préinstallé disponible dans votre projet
- (Ignoré dans cet atelier) Créer un Secret de connexion S3/URI avec l'annotation de type de connexion appropriée
- Définir une stratégie de déploiement par défaut à l'échelle du cluster

## Prérequis

- RHOAI est `Ready` ([Module 1](module-01-install-connected.md) ou
  [Module 2](module-02-install-disconnected.md) terminé)
- Aucun stockage objet requis : les poids des modèles sont récupérés depuis des images OCI modelcar publiques

## Exercice 1 : Créer le projet de l'atelier

1. Créez le projet et ajoutez-lui le label destiné au tableau de bord :

   ```bash
   oc new-project rhoai-deploy 2>/dev/null || oc project rhoai-deploy
   oc label namespace rhoai-deploy opendatahub.io/dashboard=true --overwrite
   ```

### Vérification

- Le projet apparaît comme `Active` :

  ```bash
  oc get project rhoai-deploy
  ```

Le projet étant en place, activons maintenant le service de modèles au niveau du cluster.

## Exercice 2 : Activer le service de modèles

Le service mono-modèle (KServe) s'active pour l'ensemble du cluster dans le tableau de bord RHOAI. La
plateforme multi-modèles (ModelMesh) a été supprimée : les anciennes cases à cocher
**Model serving platforms** sont donc remplacées par un unique interrupteur **Enable model serving**.

1. Dans le tableau de bord RHOAI, accédez à **Settings -> Cluster settings -> General settings**.

1. Sous **Model deployments**, assurez-vous que **Enable model serving** est activé.

   ![Paramètres du service de modèles](../../content/modules/ROOT/assets/images/43-model-serving-settings.png)

1. Vous pouvez également vérifier que KServe est géré dans le DSC :

   ```bash
   oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.kserve.managementState}{"\n"}'
   ```

### Vérification

- L'option de service mono-modèle est disponible lorsque vous créez un serveur de modèles dans un projet, et la
  commande ci-dessus affiche `Managed`.

> [!NOTE]
> Le service multi-modèles (ModelMesh) a été supprimé de RHOAI. La plateforme utilise désormais **exclusivement KServe** : chaque modèle s'exécute dans son propre pod avec des ressources dédiées. Vous bénéficiez ainsi d'une meilleure isolation et d'une attribution de tranches de GPU par modèle, au prix d'une surcharge d'un pod par modèle.

Maintenant que le service est activé pour l'ensemble du cluster, rendons le runtime vLLM CPU disponible dans votre projet.

## Exercice 3 : Rendre un runtime de service vLLM disponible

RHOAI 3.5 fournit d'emblée un ensemble de runtimes de service vLLM. Sur un cluster
sans GPU, celui qui nous intéresse est **vLLM CPU (x86) ServingRuntime for KServe** : il est préinstallé et activé, et il
utilise l'image vLLM CPU prise en charge par Red Hat et épinglée par digest. Vous n'avez donc pas à construire ni à distribuer votre propre
runtime.

Vous pouvez le vérifier sous **Settings -> Serving runtimes** dans le tableau de bord RHOAI (interrupteur
**Enabled**). Il est fourni sous forme de **modèle** (template) de runtime : le déploiement d'un modèle via le tableau de bord
l'instancie automatiquement dans votre projet. Comme cet atelier pilote tout depuis la
CLI, instanciez-le une fois dans le projet, dès le départ.

![Runtimes de service](../../content/modules/ROOT/assets/images/04-serving-runtimes.png)

> [!NOTE]
> Le tableau de bord appose deux annotations indiquant le template d'origine lorsqu'il instancie un runtime. Le chemin CLI (`oc process`) ne le fait pas, si bien que le tableau de bord afficherait le modèle sous **Unknown Serving Runtime**. L'étape `oc annotate` ci-dessous ajoute ces annotations ; il s'agit d'un aspect purement cosmétique, le modèle est servi correctement dans les deux cas.

1. Instanciez le template du runtime vLLM CPU dans le projet :

   ```bash
   oc process -n redhat-ods-applications vllm-cpu-x86-runtime-template \
     | oc apply -n rhoai-deploy -f -
   ```

1. Apposez les annotations de template d'origine attendues par le tableau de bord :

   ```bash
   oc annotate servingruntime vllm-cpu-x86-runtime -n rhoai-deploy \
     opendatahub.io/template-name=vllm-cpu-x86-runtime-template \
     "opendatahub.io/template-display-name=vLLM CPU (x86) ServingRuntime for KServe" \
     --overwrite
   ```

### Vérification

- Le `ServingRuntime` `vllm-cpu-x86-runtime` existe maintenant dans le projet :

  ```bash
  oc get servingruntime vllm-cpu-x86-runtime -n rhoai-deploy
  ```

## Exercice 4 (ignoré dans cet atelier) : Créer un Secret de connexion au stockage

Dans cet atelier, nous ignorons l'exercice 4, à savoir la création d'un Secret de connexion au stockage.
Il s'agit d'une tâche courante avec RHOAI ; elle est donc fournie à titre de référence uniquement.

> [!NOTE]
> Cet atelier charge tous les poids des modèles depuis des **images OCI modelcar** (`oci://...`) : *aucun stockage
> objet ni aucun Secret de connexion ne sont nécessaires* pour le réaliser. Cet exercice sert uniquement à
> montrer comment vous pourriez plutôt placer les poids dans un stockage objet compatible S3. Ignorez-le si votre cluster
> ne dispose d'aucun point de terminaison S3.

KServe reconnaît une connexion grâce à l'annotation `opendatahub.io/connection-type-protocol`. Si vous
serviez les poids depuis un stockage objet, vous créeriez un Secret de connexion S3 (ou URI) afin que le
modèle puisse être injecté automatiquement au moment du déploiement, puis vous feriez pointer le `storageUri` de l'`InferenceService` vers un
chemin `s3://` au lieu du modelcar `oci://`.

1. Créez le Secret de connexion S3 à partir du template :

   ```bash
   # Edit the placeholders in the template first (endpoint, bucket, keys), then apply:
   oc apply -f manifests/03-serving-platform/connection-s3.yaml -n rhoai-deploy
   ```

### Vérification

- Le Secret porte l'annotation et apparaît comme une connexion dans le projet :

  ```bash
  oc get secret aws-connection-models -n rhoai-deploy \
    -o jsonpath='{.metadata.annotations.opendatahub\.io/connection-type-protocol}{"\n"}'
  ```

## Exercice 5 : Vérifier la stratégie de déploiement par défaut

1. Sur la même page **Settings -> Cluster settings -> General settings**, sous *Default deployment
   strategy*, vérifiez que la valeur par défaut des déploiements KServe à l'échelle du cluster est **Rolling update**
   (il s'agit du paramètre par défaut).

   ![Stratégie de déploiement par défaut](../../content/modules/ROOT/assets/images/05-default-deployment-settings.png)

## Exercice 6 (facultatif, GPU) : Créer des profils matériels GPU

Ignorez cet exercice sur les clusters sans GPU. Un **profil matériel** décrit les ressources et le placement
sur les nœuds pour un type de charge de travail. Les data scientists en choisissent un dans le tableau de bord RHOAI
lorsqu'ils déploient un modèle ou créent un workbench. Les déploiements de modèles peuvent aussi y faire référence directement :
le webhook d'admission de RHOAI (`odh-model-controller`) renseigne alors les ressources, le sélecteur de nœud et
les tolérances du déploiement à partir du profil. Les modèles GPU de l'atelier (Gemma) utilisent ces profils.

1. Examinez les profils :

   ```bash
   cat manifests/00-gpu/hardware-profiles/nvidia-gpu.yaml
   ```

   ```yaml
   apiVersion: infrastructure.opendatahub.io/v1
   kind: HardwareProfile
   metadata:
     name: nvidia-gpu
     namespace: redhat-ods-applications                # <1>
   spec:
     identifiers:
       - identifier: cpu
         resourceType: CPU
         minCount: 1
         defaultCount: 4
         maxCount: 16
       - identifier: memory
         resourceType: Memory
         minCount: 4Gi
         defaultCount: 32Gi
         maxCount: 96Gi
       - identifier: nvidia.com/gpu                    # <2>
         resourceType: Accelerator
         minCount: 1
         defaultCount: 1
         maxCount: 8
     scheduling:
       type: Node
       node:
         nodeSelector:
           nvidia.com/gpu.present: "true"              # <3>
         tolerations:
           - key: nvidia.com/gpu                       # <4>
             operator: Exists
             effect: NoSchedule
   ```
   - `<1>` Les profils du namespace des applications sont disponibles pour tous les projets.
   - `<2>` La ressource GPU. Les valeurs par défaut (4 CPU, 32Gi, 1 GPU) sont dimensionnées pour un modèle MoE d'environ 26B comme Gemma.
   - `<3>` Planifie uniquement sur les nœuds où GPU Feature Discovery a détecté un GPU fonctionnel ([Module 0](module-00-gpu-prerequisites.md)).
   - `<4>` Tolère le taint que portent couramment les nœuds GPU dédiés.

   Le second profil, `nvidia-h100`, est identique mais restreint les charges de travail aux nœuds Hopper
   (`nvidia.com/gpu.family: hopper`) et utilise des valeurs par défaut plus élevées (8 CPU, 48Gi).

1. Créez les profils :

   ```bash
   oc apply -k manifests/00-gpu/hardware-profiles
   ```

1. Un déploiement de modèle fait référence à un profil à l'aide de deux annotations :

   ```yaml
   metadata:
     annotations:
       opendatahub.io/hardware-profile-name: nvidia-gpu
       opendatahub.io/hardware-profile-namespace: redhat-ods-applications
   ```

   Le webhook ne renseigne que ce que le déploiement omet. Les manifestes Gemma ne définissent ni ressources ni
   planification et reçoivent les valeurs du profil. Un déploiement qui définit ses propres ressources les conserve et
   ne reçoit que le sélecteur de nœud et les tolérances du profil. Le webhook rejette un déploiement dont le
   profil n'existe pas : créez donc les profils avant de déployer des modèles GPU.

### Vérification

- Les deux profils existent et apparaissent dans le tableau de bord sous **Settings -> Hardware profiles** :

  ```bash
  oc get hardwareprofiles -n redhat-ods-applications
  ```

## Récapitulatif du module

**Ce que vous avez accompli :**

- Activation du service mono-modèle KServe pour l'ensemble du cluster dans le tableau de bord RHOAI
- Instanciation du template `ServingRuntime` `vllm-cpu-x86-runtime` dans `rhoai-deploy`
- Confirmation que le projet est prêt à recevoir des déploiements de modèles sans nécessiter de stockage objet

**Points clés à retenir :**

- KServe est désormais la seule plateforme de service de modèles dans RHOAI 3.5 : chaque modèle s'exécute dans son propre pod avec des ressources dédiées
- Le runtime vLLM CPU est préinstallé sous forme de template au niveau du cluster ; vous l'instanciez dans chaque projet
- L'étape `oc annotate` comble un écart entre la CLI et le tableau de bord : elle appose des métadonnées attendues par le tableau de bord, et non une configuration requise par le runtime

**Étapes suivantes :**

Passez au [Module 4](module-04-vllm-serving.md) pour déployer votre premier modèle et envoyer votre première requête d'inférence à un point de terminaison vLLM actif.

## Références

- Documentation produit Red Hat :
  - [Configuration de votre plateforme de service de modèles](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/configuring_your_model-serving_platform/index)
  - [Travailler sur des projets](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/working_on_projects/index) (API des connexions)
  - [Déploiement de modèles](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/deploying_models/index)
- Code de référence :
  - [opendatahub-io/kserve](https://github.com/opendatahub-io/kserve)


---

[← Module 2 : Installation (déconnectée)](module-02-install-disconnected.md) | [Sommaire](README.md) | [Module 4 : Service de modèles avec vLLM →](module-04-vllm-serving.md)
