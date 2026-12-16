<!-- Traduction française de docs/getting-connected.md (source : content/modules/ROOT/pages/getting-connected.adoc). Mettre à jour lorsque la version anglaise change. -->

# Connexion à l'environnement

Dans cette activité, vous allez vous connecter à OpenShift Container Platform, ouvrir un terminal et cloner les manifestes de l'atelier afin que
les commandes `oc apply` des modules suivants fonctionnent correctement.

## Prérequis

- Un environnement de lab provisionné, avec les onglets **OpenShift Console** et **Terminal** disponibles
- Les identifiants cluster-admin fournis avec votre environnement de lab

## Connexion à OpenShift (console web)

1. Ouvrez la console OpenShift - utilisez l'onglet **OpenShift Console** (ou le lien dans le panneau de droite).

   https://console-openshift-console.apps.cluster.example.com

1. Connectez-vous avec vos identifiants de lab :

   **Nom d'utilisateur :** admin

   **Mot de passe :** %password%

## Connexion depuis le terminal

1. Passez à l'onglet **Terminal** (ou utilisez le terminal web dans le panneau de droite).

1. Connectez-vous à l'API du cluster avec la CLI `oc` :

   ```bash
   oc login https://api.cluster.example.com:6443 -u admin -p %password% --insecure-skip-tls-verify=true
   ```

### Vérification

- `oc whoami` renvoie admin :

  ```bash
  oc whoami
  ```
- `oc version` affiche une Server Version `4.20-4.22+` :

  ```bash
  oc version
  ```

## Cloner les manifestes de l'atelier

Les manifestes Kustomize référencés tout au long de ce guide se trouvent dans le dépôt de l'atelier.

```bash
git clone https://github.com/jfbourque/ph-deploy-configure-rhoai ~/rhoai-deploy-configure
cd ~/rhoai-deploy-configure
ls manifests
```

### Vérification

- Le répertoire `manifests/` contient les dossiers de chaque phase (`01-install`, `02-disconnected`, ...).

> [!NOTE]
> Tous les chemins `oc apply -k manifests/...` de ce guide sont relatifs à la racine du dépôt
> (`~/rhoai-deploy-configure`). Assurez-vous de travailler depuis ce répertoire.

## Étapes suivantes

Vous êtes connecté à la fois à la console et à la CLI, et les manifestes sont clonés. Passez au
[Module 1](module-01-install-connected.md) pour installer RHOAI sur le cluster.

---

[← Bienvenue](index.md) | [Sommaire](README.md) | [Module 0 : Prérequis GPU (facultatif) →](module-00-gpu-prerequisites.md)
