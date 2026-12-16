<!-- Traduction française de docs/index.md (source : content/modules/ROOT/pages/index.adoc). Mettre à jour lorsque la version anglaise change. -->

# RHOAI 3.5 — Déploiement et configuration

Bienvenue dans l'atelier **Red Hat OpenShift AI 3.5 Deploy & Configure**. Ce lab pratique vous accompagne
de bout en bout : de l'installation de Red Hat OpenShift AI sur OpenShift Container Platform jusqu'au service, à la gouvernance, à la mise à l'échelle et à l'observation de grands
modèles de langage — le tout sur un cluster **CPU uniquement**, afin que vous puissiez réaliser chaque exercice sans GPU.

## Ce que vous allez apprendre

Au fil de sept modules, vous allez :

- **(Facultatif) Préparer des nœuds GPU NVIDIA** : Node Feature Discovery, le NVIDIA GPU Operator, la configuration du pilote et la validation des GPU (Module 0)
- **Installer RHOAI** sur un cluster connecté, puis le mettre en miroir pour une installation déconnectée / air-gapped
- **Configurer la plateforme de service de modèles** (service mono-modèle KServe + un runtime vLLM)
- **Servir un modèle avec vLLM** et l'interroger via l'API compatible OpenAI
- **Gouverner l'accès avec Models-as-a-Service** — abonnements, clés d'API et limitation du débit de jetons
- **Mettre à l'échelle avec l'inférence distribuée** grâce à llm-d et au Workload Variant Autoscaler
- **Observer** les métriques du moteur vLLM et la télémétrie de consommation de jetons MaaS
- **(Facultatif) Ajouter une passerelle LiteLLM** devant les modèles de l'atelier, pour la portabilité des modèles et le routage de repli (Module 7)

## Comprendre et parcourir l'interface de l'atelier

L'interface de l'atelier vous permet de lire les instructions tout en travaillant dans votre environnement.

**Panneau de gauche** : instructions et contenu de l'atelier

**Panneau de droite** : environnement intégré (console OpenShift, tableau de bord RHOAI, terminal)

**Modes d'affichage** (navigation en haut) :

- **Instructions** : instructions en pleine page
- **Split** : côte à côte (par défaut)
- **Tabs** : environnement en pleine page

## À qui s'adresse cet atelier

Aux administrateurs OpenShift Container Platform / de plateforme et aux ingénieurs MLOps qui ont besoin d'une méthode reproductible et vérifiable pour mettre en place
et exploiter Red Hat OpenShift AI 3.5.

**Niveau d'expérience** : intermédiaire à avancé

**Durée estimée** : 3 à 4 heures (les modules sont suffisamment indépendants pour être réalisés en une seule séance ou sur plusieurs sessions)

## Prérequis

- Droits cluster-admin sur un cluster OpenShift Container Platform 4.20-4.22+
- Possibilité d'installer des opérateurs : Red Hat Connectivity Link (Kuadrant/Authorino), cert-manager, Leader Worker Set
- Aucun stockage objet requis — les poids des modèles sont récupérés depuis des images OCI modelcar publiques, et la
  base de données PostgreSQL de MaaS est déployée dans le cluster pendant le Module 5

**Configuration minimale pour réaliser ce lab**

| Option | Nœuds | Dimensionnement par nœud | Remarques |
|---|---|---|---|
| **1. SNO** (Single Node OpenShift) | 1 | 16 CPU x 64 Go de RAM | Insuffisant pour ce lab - les opérateurs et les charges de travail RHOAI ne peuvent pas tous tenir sur un seul nœud, même de cette taille. Vous pouvez réaliser le lab sur un SNO, mais vous devrez utiliser un nœud plus grand. |
| **2. SNO + 1 worker** (ce lab) | 2 | 32 CPU x 128 Go de RAM | La configuration utilisée par ce lab - un nœud de plan de contrôle SNO plus un seul nœud worker, afin que les opérateurs et les charges de travail disposent de la place nécessaire pour être planifiés. |
| **3. Cluster HA à 3 nœuds** | 3 | 32 CPU x 128 Go de RAM | Option HA entièrement prise en charge avec le même dimensionnement par nœud, plus une capacité globale supplémentaire. |

> [!IMPORTANT]
> Ce guide complète — sans la remplacer — la
> [documentation officielle de Red Hat OpenShift AI 3.5](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5).
> Il fournit des manifestes Kustomize prescriptifs et des points de contrôle d'état pour accélérer un déploiement pratique.

## Remarque sur le matériel et la Technology Preview

- **CPU uniquement** : chaque module s'exécute sans GPU, avec le modèle `Granite-3.3-2B-Instruct`.
  Le réglage spécifique aux GPU est décrit de manière conceptuelle et peut être activé ultérieurement. Si votre cluster dispose de GPU
  NVIDIA, le [Module 0](module-00-gpu-prerequisites.md) les prépare avant l'installation de RHOAI.
- **Technology Preview** : le Module 5 (vLLM sur MaaS) utilise une fonctionnalité en Technology Preview, clairement
  signalée ; les API et le comportement peuvent changer et elle n'est pas prise en charge en production.
- **Mise à l'échelle automatique CPU ou GPU** : le Module 6 met à l'échelle llm-d avec le Custom Metrics Autoscaler (KEDA) sur CPU,
  et présente le Workload Variant Autoscaler, réservé aux GPU, à titre de référence pour un futur cluster GPU.

## C'est parti !

Passez à la page [Connexion à l'environnement](getting-connected.md) pour vous connecter et vérifier votre environnement.

---

[Sommaire](README.md) | [Connexion à l'environnement →](getting-connected.md)
