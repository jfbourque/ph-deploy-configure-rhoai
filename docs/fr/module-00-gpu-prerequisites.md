<!-- Traduction française de docs/module-00-gpu-prerequisites.md (source : content/modules/ROOT/pages/module-00-gpu-prerequisites.adoc). Mettre à jour lorsque la version anglaise change. -->

# Module 0 : Prérequis GPU (NVIDIA)

Red Hat OpenShift AI sert les modèles sur CPU ou sur des accélérateurs. Tous les exercices de cet atelier s'exécutent sur CPU :
**ce module est donc facultatif**. Ne le suivez que si votre cluster dispose de GPU NVIDIA et que vous souhaitez
y servir des modèles.

La pile logicielle GPU doit être en place **avant** l'installation de RHOAI (Module 1). Elle comporte trois
couches, à installer dans cet ordre :

| Couche | Rôle | Résultat vérifiable |
|---|---|---|
| **Node Feature Discovery (NFD)** | Inspecte le matériel de chaque nœud et le publie sous forme de labels de nœud. | `feature.node.kubernetes.io/pci-0302_10de.present=true` sur les nœuds GPU (`10de` = NVIDIA) |
| **NVIDIA GPU Operator** | Surveille les nœuds labellisés par NFD et y gère la pile logicielle GPU. | CSV de l'opérateur à l'état `Succeeded` |
| **ClusterPolicy** | Indique à l'opérateur ce qu'il doit déployer : le pilote NVIDIA, le container toolkit, le device plugin, GPU Feature Discovery et la supervision DCGM. | Les nœuds annoncent une ressource allouable `nvidia.com/gpu` |

En installant la pile en premier, les nœuds GPU annoncent déjà `nvidia.com/gpu` au démarrage de RHOAI.
Les profils matériels d'accélérateur et le runtime de service **vLLM NVIDIA GPU** sont alors
utilisables immédiatement.

## Prérequis

- Des droits cluster-admin sur un cluster OpenShift Container Platform 4.20-4.22+ comportant au moins un nœud équipé d'un GPU
  NVIDIA pour centre de données (par exemple T4, L4, A10, A100 ou H100). Sur AWS, cela correspond à un type d'instance `g4dn`, `g5`, `g6`,
  `p4` ou `p5`.
- L'accès aux catalogues `redhat-operators` et `certified-operators`. Le NVIDIA GPU Operator est
  un opérateur certifié, pris en charge par le partenaire.
- Rien d'autre n'est nécessaire. Le pilote est compilé pour le noyau du nœud à l'aide de l'OpenShift Driver
  Toolkit : aucun abonnement RHEL ni accès à des dépôts n'est requis.

## Objectifs d'apprentissage

À la fin de ce module, vous serez en mesure de :

- Installer l'opérateur Node Feature Discovery et vérifier qu'il labellise les nœuds GPU
- Installer le NVIDIA GPU Operator sur un canal de version figé
- Configurer le pilote NVIDIA et la pile GPU à l'aide d'une `ClusterPolicy`
- Valider les nœuds GPU, du label matériel jusqu'à une charge de travail CUDA
- Appliquer les options propres au NVIDIA H100 (Hopper) : Fabric Manager sur les systèmes HGX, partitionnement
  MIG et configuration de service en FP8

## Exercice 1 : Installer l'opérateur Node Feature Discovery

1. Appliquez le namespace, l'operator group et la subscription NFD :

   ```bash
   oc apply -k manifests/00-gpu/nfd
   ```

   > [!IMPORTANT]
   > Un namespace doit contenir exactement **un** `OperatorGroup`. Si `openshift-nfd` en possède déjà un (`oc get operatorgroup -n openshift-nfd`), appliquez uniquement `subscription.yaml`. Sinon, OLM fait échouer l'installation avec l'erreur `csv created in namespace with multiple operatorgroups`.

1. Attendez que la CSV de l'opérateur atteigne l'état `Succeeded` :

   ```bash
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown subscription/nfd -n openshift-nfd --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription nfd -n openshift-nfd -o jsonpath='{.status.currentCSV}') \
     -n openshift-nfd --timeout=5m
   ```

### Vérification

- La CSV de l'opérateur NFD indique `Succeeded` :

  ```bash
  oc get csv -n openshift-nfd
  ```

## Exercice 2 : Créer l'instance NodeFeatureDiscovery

L'opérateur ne fait rien tant que vous n'avez pas créé d'instance `NodeFeatureDiscovery`. Cette instance déploie
les démons `nfd-master` et `nfd-worker` qui labellisent les nœuds.

1. Examinez le manifeste de l'instance :

   ```bash
   cat manifests/00-gpu/nfd-instance/nodefeaturediscovery.yaml
   ```

   ```yaml
   apiVersion: nfd.openshift.io/v1
   kind: NodeFeatureDiscovery
   metadata:
     name: nfd-instance
     namespace: openshift-nfd
   spec:
     operand:
       imagePullPolicy: IfNotPresent
       servicePort: 12000
     workerConfig:
       configData: |
         core:
           sleepInterval: 60s           # <1>
         sources:
           pci:
             deviceClassWhitelist:      # <2>
               - "03"
               - "0b40"
               - "12"
             deviceLabelFields:         # <3>
               - "class"
               - "vendor"
   ```
   - `<1>` Fréquence à laquelle chaque worker analyse à nouveau son nœud.
   - `<2>` Classes de périphériques PCI à signaler : contrôleurs d'affichage (`03`, qui inclut les contrôleurs 3D `0302` tels que les GPU pour centre de données), coprocesseurs et accélérateurs de traitement.
   - `<3>` Génère des labels de la forme `feature.node.kubernetes.io/pci-<class>_<vendor>.present`.

1. Créez l'instance (ignorez cette étape si `oc get nodefeaturediscovery -n openshift-nfd` en
   liste déjà une) :

   ```bash
   oc apply -k manifests/00-gpu/nfd-instance
   ```

### Vérification

- Au bout d'une à deux minutes, les nœuds GPU portent un label PCI NVIDIA :

  ```bash
  oc get nodes -o json | jq -r '.items[] | "\(.metadata.name): \([.metadata.labels | keys[] | select(test("pci-[0-9a-f_]*10de"))] | join(","))"'
  ```

  La sortie attendue ressemble à `ip-10-0-9-152.ec2.internal: feature.node.kubernetes.io/pci-0302_10de.present`.
  Si aucun nœud n'affiche de label `10de`, le cluster ne dispose d'aucun GPU NVIDIA et vous pouvez arrêter ce module ici.

## Exercice 3 : Installer le NVIDIA GPU Operator

1. Examinez la subscription. Notez que le canal est **figé** :

   ```bash
   cat manifests/00-gpu/gpu-operator/subscription.yaml
   ```

   ```yaml
   apiVersion: operators.coreos.com/v1alpha1
   kind: Subscription
   metadata:
     name: gpu-operator-certified
     namespace: nvidia-gpu-operator
   spec:
     channel: v25.3                     # <1>
     installPlanApproval: Automatic
     name: gpu-operator-certified
     source: certified-operators        # <2>
     sourceNamespace: openshift-marketplace
   ```
   - `<1>` Chaque canal `vXX.Y` correspond à une ligne de versions du GPU Operator, et chaque ligne embarque une branche précise du pilote NVIDIA (`v25.3` utilise le pilote 580.x, compatible avec les images CUDA 12 et CUDA 13). Changer de canal par la suite met à niveau l'opérateur **et le pilote**. Consultez la section [Dépannage](#dépannage) avant de le faire.
   - `<2>` Le GPU Operator est publié par NVIDIA dans le catalogue certified-operators.

1. Appliquez le namespace, l'operator group et la subscription (la même règle d'un seul `OperatorGroup`
   s'applique) :

   ```bash
   oc apply -k manifests/00-gpu/gpu-operator
   ```

1. Attendez la CSV de l'opérateur :

   ```bash
   oc wait --for=jsonpath='{.status.state}'=AtLatestKnown \
     subscription/gpu-operator-certified -n nvidia-gpu-operator --timeout=5m
   oc wait --for=jsonpath='{.status.phase}'=Succeeded \
     csv/$(oc get subscription gpu-operator-certified -n nvidia-gpu-operator -o jsonpath='{.status.currentCSV}') \
     -n nvidia-gpu-operator --timeout=10m
   ```

### Vérification

- La CSV `gpu-operator-certified` indique `Succeeded` :

  ```bash
  oc get csv -n nvidia-gpu-operator
  ```

## Exercice 4 : Configurer le pilote et la pile GPU (ClusterPolicy)

La `ClusterPolicy` est l'unique ressource de portée cluster qui pilote l'opérateur. Sa création
déclenche la compilation du pilote sur chaque nœud GPU.

1. Passez en revue les paramètres clés :

   ```bash
   cat manifests/00-gpu/clusterpolicy/clusterpolicy.yaml
   ```

   ```yaml
   spec:
     operator:
       use_ocp_driver_toolkit: true     # <1>
     driver:
       enabled: true
       kernelModuleType: auto           # <2>
       upgradePolicy:
         autoUpgrade: true              # <3>
         maxParallelUpgrades: 1
         podDeletion:
           deleteEmptyDir: true         # <4>
       licensingConfig:
         nlsEnabled: false              # <5>
     toolkit:
       enabled: true                    # <6>
     devicePlugin:
       enabled: true                    # <7>
     gfd:
       enabled: true                    # <8>
     dcgmExporter:
       enabled: true                    # <9>
       serviceMonitor:
         enabled: true
   ```
   - `<1>` Compile le module noyau pour le noyau RHCOS exact du nœud à l'aide de l'image OpenShift Driver Toolkit, sans abonnement nécessaire.
   - `<2>` Modules noyau open source sur les GPU Turing et plus récents, modules propriétaires sur les plus anciens.
   - `<3>` Lorsqu'une nouvelle version de l'opérateur apporte un nouveau pilote, le contrôleur de mise à niveau isole (cordon) chaque nœud, supprime les pods GPU, remplace le pilote, le valide, puis réactive le nœud (uncordon).
   - `<4>` Les pods de service de modèles (KServe/vLLM) utilisent des volumes `emptyDir`. Avec la valeur par défaut `false`, une mise à niveau du pilote ne peut pas les supprimer et s'interrompt, laissant le nœud **isolé (cordoned)**.
   - `<5>` La gestion des licences n'est nécessaire que pour les invités vGPU. Les GPU bare metal et en passthrough n'ont besoin d'aucune licence.
   - `<6>` NVIDIA Container Toolkit : raccorde le pilote à CRI-O pour les conteneurs qui demandent un GPU.
   - `<7>` Annonce `nvidia.com/gpu` comme ressource de nœud allouable. Faites pointer `devicePlugin.config` vers une ConfigMap pour activer le partage temporel (time-slicing) des GPU.
   - `<8>` GPU Feature Discovery : ajoute les labels `nvidia.com/gpu.product`, `gpu.memory` et `gpu.count`.
   - `<9>` Exportateur DCGM : métriques d'utilisation, de mémoire et de température des GPU pour la supervision OpenShift.

1. Créez la `ClusterPolicy` :

   ```bash
   oc apply -k manifests/00-gpu/clusterpolicy
   ```

   > [!NOTE]
   > Si le cluster possède déjà une `ClusterPolicy` (`oc get clusterpolicy`), n'en créez pas une seconde. Comparez plutôt la ressource existante aux paramètres ci-dessus, en particulier `upgradePolicy.podDeletion.deleteEmptyDir`.

1. Attendez que la pile soit prête. La première compilation du pilote prend généralement de 5 à 15 minutes :

   ```bash
   oc wait clusterpolicy/gpu-cluster-policy --for=jsonpath='{.status.state}'=ready --timeout=30m
   ```

   Pendant l'attente, vous pouvez observer le démarrage des pods dans l'ordre : pilote, puis container toolkit, puis
   device plugin, feature discovery et DCGM, et enfin le validateur :

   ```bash
   oc get pods -n nvidia-gpu-operator
   ```

### Vérification

- La `ClusterPolicy` indique `ready`, et chaque pod de `nvidia-gpu-operator` est à l'état `Running` ou
  `Completed`.

## Exercice 5 : Valider les nœuds GPU

Validez la pile de bas en haut, de sorte que toute défaillance désigne la couche qui
l'a provoquée.

1. **Matériel détecté (NFD)** : le nœud porte le label PCI NVIDIA (voir l'exercice 2).

1. **GPU décrit et allouable** : labels GPU Feature Discovery et ressource `nvidia.com/gpu`
   du device plugin :

   ```bash
   oc get nodes -l nvidia.com/gpu.present=true -o custom-columns='NODE:.metadata.name,PRODUCT:.metadata.labels.nvidia\.com/gpu\.product,MEMORY_MiB:.metadata.labels.nvidia\.com/gpu\.memory,COUNT:.metadata.labels.nvidia\.com/gpu\.count,DRIVER:.metadata.labels.nvidia\.com/cuda\.driver-version\.full,ALLOCATABLE:.status.allocatable.nvidia\.com/gpu'
   ```

   ```text
   NODE                         PRODUCT     MEMORY_MiB   COUNT   DRIVER      ALLOCATABLE
   ip-10-0-9-152.ec2.internal   NVIDIA-L4   23034        1       580.82.07   1
   ```

1. **Autotests de l'opérateur** : le pod `nvidia-operator-validator` exécute des vérifications du pilote, du toolkit, de CUDA et du
   device plugin sur chaque nœud GPU. Les quatre doivent être à l'état `Completed` :

   ```bash
   oc get pods -n nvidia-gpu-operator -l app=nvidia-operator-validator -o json \
     | jq -r '.items[] | "\(.spec.nodeName): " + ([.status.initContainerStatuses[] | "\(.name)=\(.state.terminated.reason // (.state|keys[0]))"] | join(" "))'
   ```

1. **Pilote chargé** : exécutez `nvidia-smi` dans le conteneur du pilote :

   ```bash
   DRV=$(oc get pods -n nvidia-gpu-operator -o name | grep nvidia-driver-daemonset | head -1)
   oc exec -n nvidia-gpu-operator "$DRV" -c nvidia-driver-ctr -- nvidia-smi
   ```

   La sortie affiche la version du pilote, la version CUDA la plus élevée qu'il prend en charge, ainsi que la mémoire
   et l'utilisation de chaque GPU.

1. **Une vraie charge de travail** : planifiez l'exemple CUDA `vectorAdd` de NVIDIA, qui demande un GPU :

   ```bash
   oc apply -f manifests/00-gpu/validation/cuda-vectoradd.yaml
   oc wait pod/cuda-vectoradd -n nvidia-gpu-operator --for=jsonpath='{.status.phase}'=Succeeded --timeout=5m
   oc logs pod/cuda-vectoradd -n nvidia-gpu-operator
   oc delete -f manifests/00-gpu/validation/cuda-vectoradd.yaml
   ```

   Le journal se termine par `Test PASSED`. Le pod a besoin d'un GPU **libre** : si tous les GPU sont déjà alloués, il
   reste à l'état `Pending`. Dans ce cas, le résultat `cuda-validation` du validateur obtenu à l'étape précédente
   vous sert de preuve.

1. **Supervision (facultatif)** : dans la console OpenShift, ouvrez **Observe -> Metrics** et interrogez
   `DCGM_FI_DEV_GPU_UTIL` ou `DCGM_FI_DEV_FB_USED` pour obtenir l'utilisation et la mémoire de chaque GPU.

### Vérification

- Chaque nœud GPU indique une valeur `ALLOCATABLE` d'au moins 1, les vérifications du validateur sont toutes à l'état `Completed`,
  `nvidia-smi` liste les GPU et `vectorAdd` affiche `Test PASSED`.

## Exercice 6 (facultatif) : GPU NVIDIA H100 et Hopper

Ignorez cet exercice si vos nœuds GPU ne sont pas des NVIDIA H100 (ou H200). La pile des exercices 1 à 4
prend en charge Hopper telle quelle : le canal `v25.3` embarque le pilote 580, bien au-dessus du minimum 525 requis pour le H100,
et `kernelModuleType: auto` sélectionne les modules noyau open source recommandés par NVIDIA pour Hopper. Ce qui
change, c'est la manière de valider, de partitionner et de servir des modèles sur ces GPU.

1. **Vérifiez que les nœuds sont de type Hopper.** GPU Feature Discovery indique la famille d'architecture et la
   capacité de calcul (compute capability 9.0) :

   ```bash
   oc get nodes -l nvidia.com/gpu.present=true -o custom-columns='NODE:.metadata.name,PRODUCT:.metadata.labels.nvidia\.com/gpu\.product,FAMILY:.metadata.labels.nvidia\.com/gpu\.family,COMPUTE:.metadata.labels.nvidia\.com/gpu\.compute\.major,COUNT:.metadata.labels.nvidia\.com/gpu\.count,MIG_CAPABLE:.metadata.labels.nvidia\.com/mig\.capable'
   ```

   Vous devez obtenir `FAMILY=hopper`, `COMPUTE=9`, `MIG_CAPABLE=true` et un produit tel que
   `NVIDIA-H100-80GB-HBM3` (SXM), `NVIDIA-H100-PCIe` ou `NVIDIA-H100-NVL`.

1. **Systèmes HGX à 8 GPU : vérifiez NVLink et Fabric Manager.** Sur les serveurs HGX H100 (par exemple AWS
   `p5.48xlarge`), les GPU sont reliés par NVSwitch, qui nécessite NVIDIA Fabric Manager. Le conteneur du pilote
   du GPU Operator détecte les NVSwitch et démarre Fabric Manager automatiquement ; aucune
   modification de la `ClusterPolicy` n'est nécessaire. Tant que Fabric Manager n'est pas en cours d'exécution, CUDA échoue avec
   `system not yet initialized` (erreur 802). Vérifiez l'état de l'interconnexion et de Fabric Manager :

   ```bash
   DRV=$(oc get pods -n nvidia-gpu-operator -o name | grep nvidia-driver-daemonset | head -1)
   oc exec -n nvidia-gpu-operator "$DRV" -c nvidia-driver-ctr -- nvidia-smi topo -m
   oc exec -n nvidia-gpu-operator "$DRV" -c nvidia-driver-ctr -- nvidia-smi -q | grep -A3 -i '^ *Fabric'
   ```

   Dans la matrice de topologie, `NV18` entre chaque paire de GPU indique une connectivité NVLink complète. Chaque GPU
   doit indiquer Fabric `State: Completed` et `Status: Success`. Les cartes H100 PCIe n'ont pas de NVSwitch :
   elles affichent des chemins `SYS` ou `PHB` et aucune section Fabric Manager.

1. **Facultatif : partitionnez les GPU avec MIG.** Multi-Instance GPU divise un H100 en sept
   tranches isolées au maximum, chacune disposant de sa propre mémoire et de ses propres ressources de calcul. Utilisez-le pour exécuter plusieurs petits modèles sur un même
   GPU avec une isolation stricte. Les dispositions proviennent de la configuration intégrée `default-mig-parted-config` de l'opérateur :

   | Disposition (H100 80 Go) | Tranches | Adaptée à |
   |---|---|---|
   | `all-1g.10gb` | 7 x 10 Go | De nombreux petits modèles (environ 3B paramètres ou moins, en 8 bits) |
   | `all-2g.20gb` | 3 x 20 Go | Modèles 7-8B en FP8 |
   | `all-3g.40gb` | 2 x 40 Go | Gemma 4 26B-A4B FP8 (28,7 Go de poids) ou modèles 14B |
   | `all-7g.80gb` | 1 x 80 Go | Une instance MIG pleine taille (isolation sans partage) |
   | `all-balanced` | 2 x 1g.10gb + 1 x 2g.20gb + 1 x 3g.40gb | Un mélange de tailles de modèles (nécessite la stratégie `mixed`) |
   | `all-disabled` | Aucune | Désactiver MIG |

   Le H100 NVL (94 Go) utilise ses propres tailles, telles que `all-1g.12gb`, `all-3g.47gb` et `all-7g.94gb`. Définissez
   la stratégie, puis appliquez au nœud le label d'une disposition :

   ```bash
   oc patch clusterpolicy gpu-cluster-policy --type merge \
     --patch-file manifests/00-gpu/mig/clusterpolicy-mig-patch.yaml
   oc label node <node> nvidia.com/mig.config=all-3g.40gb --overwrite
   oc get node <node> -L nvidia.com/mig.config,nvidia.com/mig.config.state -w   # wait for success
   ```

   Avec la stratégie `single`, chaque tranche est annoncée en tant que `nvidia.com/gpu` : `all-3g.40gb` transforme donc
   un H100 en une quantité allouable de 2, sans modification des charges de travail. Avec `mixed`, les tranches sont
   annoncées par profil (par exemple `nvidia.com/mig-3g.40gb`), et les charges de travail doivent demander ce
   nom de ressource.

   > [!WARNING]
   > Changer de disposition amène MIG Manager à évincer tous les pods GPU du nœud avant de repartitionner le GPU. Planifiez cette opération comme une opération de maintenance.

1. **Service sur H100 : utilisez FP8, pas FP4.** Hopper dispose de tensor cores FP8 natifs mais pas de FP4 natif,
   apparu avec Blackwell. La version NVFP4 de Gemma utilisée pour les GPU de 24 Go se rabattrait sur les
   noyaux Marlin, plus lents, sur un H100. L'overlay H100 utilise à la place la version FP8-dynamic du catalogue,
   `registry.redhat.io/rhai/modelcar-redhatai-gemma-4-26b-a4b-it-fp8-dynamic:3.0`. Grâce aux 80 Go de
   mémoire, il porte également le contexte à 32K tokens et autorise 64 séquences simultanées. Il nécessite des nœuds
   `nvidia.com/gpu.family=hopper`. Une fois que le Module 3 a créé le `vllm-cuda-runtime` dans votre
   projet :

   ```bash
   oc apply -k manifests/04-vllm/gemma-4-26b-h100 -n rhoai-deploy
   oc wait inferenceservice/gemma-4-26b-a4b -n rhoai-deploy --for=condition=Ready --timeout=40m
   ```

   Sur un nœud multi-GPU, vous pouvez répartir des modèles plus volumineux sur plusieurs GPU grâce au parallélisme de tenseurs. Ajoutez
   `--tensor-parallel-size=N` aux arguments vLLM et demandez `nvidia.com/gpu: N` ; l'overlay
   contient un exemple commenté.

1. **Entraînement ou inférence multi-nœuds (hors périmètre).** L'utilisation de GPUDirect RDMA entre nœuds via
   InfiniBand ou RoCE nécessite en plus le NVIDIA Network Operator et `driver.rdma.enabled: true`
   dans la `ClusterPolicy`. Cet atelier ne couvre pas ce sujet.

### Vérification

- Les nœuds indiquent `FAMILY=hopper`. Sur les systèmes HGX, les GPU affichent des liens `NV18` et Fabric
  `State: Completed`.
- Si vous avez activé MIG, `nvidia.com/mig.config.state=success` et la ressource allouable
  `nvidia.com/gpu` du nœud correspond au nombre de tranches.

## Dépannage

**Nœud bloqué à l'état `SchedulingDisabled` après une mise à jour de l'opérateur.** Une nouvelle version de l'opérateur a déployé un
nouveau pilote, et le contrôleur de mise à niveau n'a pas pu supprimer un pod GPU utilisant des volumes `emptyDir`
(généralement un serveur de modèles). Vérifiez l'état de mise à niveau du nœud, autorisez la suppression, puis réessayez :

```bash
oc get nodes -L nvidia.com/gpu-driver-upgrade-state     # upgrade-failed?
oc patch clusterpolicy gpu-cluster-policy --type merge \
  -p '{"spec":{"driver":{"upgradePolicy":{"podDeletion":{"deleteEmptyDir":true}}}}}'
oc label node <node> nvidia.com/gpu-driver-upgrade-state=upgrade-required --overwrite
```

L'opérateur supprime alors le pod, recompile le pilote et réactive le nœud. Sur un cluster à nœud unique,
rien de nouveau ne peut être planifié tant que cette opération n'est pas terminée.

**`CUDA error 803: system has unsupported display driver / cuda driver combination`.** La version CUDA de l'image
de service n'est pas compatible avec le pilote du nœud. Les images plus anciennes (par exemple les builds CUDA 12.8
qui chargent les bibliothèques `/usr/local/cuda/compat` embarquées) ne fonctionnent plus avec les pilotes récents. Utilisez
l'image vLLM du `vllm-cuda-runtime-template` de RHOAI 3.5 (CUDA 13). Vous pouvez aussi
figer la version du pilote avec `spec.driver.version` dans la `ClusterPolicy`.

**Aucune ressource `nvidia.com/gpu` sur un nœud équipé d'un GPU.** Remontez la pile : existe-t-il un label NFD
`pci-*10de` ? Le pod du pilote est-il à l'état `Running` et `nvidia-smi` fonctionne-t-il ? Les journaux du pod device plugin
sont-ils exempts d'erreurs ? Vérifiez également qu'il n'y a pas d'incohérence de type d'instance, par exemple une MachineSet GPU mise à l'échelle à 0.

## Récapitulatif du module

**Ce que vous avez accompli :**

- Installé Node Feature Discovery et vérifié qu'il labellise les nœuds GPU NVIDIA
- Installé le NVIDIA GPU Operator sur un canal figé
- Configuré le pilote, le container toolkit, le device plugin et la supervision à l'aide d'une `ClusterPolicy`
- Validé chaque couche, du label PCI jusqu'à une charge de travail CUDA
- Découvert les options propres au H100 : Fabric Manager sur HGX, dispositions MIG et service en FP8

**Points clés à retenir :**

- L'ordre compte : NFD labellise le matériel, le GPU Operator agit sur ces labels et la
  `ClusterPolicy` détermine ce qui est déployé. Les trois doivent être prêts avant l'installation de RHOAI.
- Figez le canal du GPU Operator. Une mise à niveau de l'opérateur est aussi une mise à niveau du pilote, qui isole les nœuds
  et peut casser les images CUDA plus anciennes.
- Définissez `upgradePolicy.podDeletion.deleteEmptyDir: true` sur les clusters qui exécutent des serveurs de modèles.
- Adaptez le format numérique du modèle au GPU : FP8 sur Hopper (H100/H200), NVFP4 sur Blackwell, et une
  version 4 bits avec noyaux Marlin sur les cartes Ada et Ampere de 24 Go (L4/A10).

**Étapes suivantes :**

Passez au [Module 1](module-01-install-connected.md) pour installer Red Hat OpenShift AI. Après le Module 3,
le modèle **vLLM NVIDIA GPU ServingRuntime for KServe** est disponible pour les déploiements sur GPU, et
l'exercice 6 du [Module 3](module-03-model-serving-platform.md) crée les profils matériels GPU
(`nvidia-gpu`, `nvidia-h100`) utilisés par les déploiements de modèles sur GPU.

## Références

- Documentation produit Red Hat :
  - [Activation du matériel spécialisé et des pilotes](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html/specialized_hardware_and_driver_enablement/index) (Node Feature Discovery)
  - [Installation et désinstallation d'OpenShift AI Self-Managed](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/installing_and_uninstalling_openshift_ai_self-managed/index) (activation des GPU NVIDIA)
- Documentation NVIDIA :
  - [NVIDIA GPU Operator sur Red Hat OpenShift](https://docs.nvidia.com/datacenter/cloud-native/openshift/latest/index.html)
  - [Mises à niveau du pilote GPU](https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-driver-upgrades.html)
  - [Prise en charge de MIG dans OpenShift](https://docs.nvidia.com/datacenter/cloud-native/openshift/latest/mig-ocp.html)
  - [Guide de l'utilisateur de NVIDIA Fabric Manager](https://docs.nvidia.com/datacenter/tesla/fabric-manager-user-guide/index.html)

---

[← Connexion à l'environnement](getting-connected.md) | [Sommaire](README.md) | [Module 1 : Installation (connectée) →](module-01-install-connected.md)
