<!-- Traduction française de docs/README.md. Mettre à jour lorsque la version anglaise change. -->

# Atelier RHOAI — Déploiement et configuration

[English](../README.md) | **Français**

Version Markdown de l'atelier, consultable directement sur GitHub (contenu RHOAI 3.5). La source
Showroom/Antora se trouve dans [`content/modules/ROOT/pages`](../../content/modules/ROOT/pages) ; la
version anglaise de ce dossier est générée à partir de cette source avec `python3 scripts/adoc2md.py`,
et la présente traduction française est maintenue à la main.

Les commandes, fichiers YAML et noms de ressources sont identiques à ceux de la version anglaise : vous
pouvez les copier tels quels. Les libellés de l'interface (menus, boutons) restent en anglais, comme
dans la console OpenShift et le tableau de bord RHOAI.

Les manifestes utilisés dans les exercices se trouvent dans [`manifests/`](../../manifests).

## Sommaire

1. [Bienvenue](index.md)
2. [Connexion à l'environnement](getting-connected.md)
3. [Module 0 : Prérequis GPU (facultatif)](module-00-gpu-prerequisites.md)
4. [Module 1 : Installation (connectée)](module-01-install-connected.md)
5. [Module 2 : Installation (déconnectée)](module-02-install-disconnected.md)
6. [Module 3 : Plateforme de service de modèles](module-03-model-serving-platform.md)
7. [Module 4 : Service de modèles avec vLLM](module-04-vllm-serving.md)
8. [Module 5 : Gouvernance MaaS](module-05-maas-governance.md)
9. [Module 5a : Modèles externes](module-05a-external-models.md)
10. [Module 6 : Mise à l'échelle avec llm-d](module-06-llmd-scaling.md)
11. [Module 7 : Passerelle LiteLLM (facultatif)](module-07-litellm-gateway.md)
12. [Conclusion](07-conclusion.md)
13. [Nettoyage](08-cleanup.md)

## Maintenir la traduction

Lorsqu'une page anglaise change, mettez à jour la page française correspondante. La commande suivante
signale les pages manquantes et les pages dont les blocs de code ne correspondent plus à la version
anglaise :

```bash
python3 scripts/adoc2md.py --check-fr
```
