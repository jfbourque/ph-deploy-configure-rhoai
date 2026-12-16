<!-- GENERATED from content/modules/ROOT/pages/getting-connected.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# Getting Connected

In this activity you will log into OpenShift Container Platform, open a terminal, and clone the workshop manifests so the
`oc apply` commands in later modules resolve correctly.

## Prerequisites

- A provisioned lab environment with the **OpenShift Console** and **Terminal** tabs available
- Cluster-admin credentials supplied with your lab environment

## Log in to OpenShift (web console)

1. Open the OpenShift console - use the **OpenShift Console** tab (or the link in the right panel).

   https://console-openshift-console.apps.cluster.example.com

1. Log in with your lab credentials:

   **Username:** admin

   **Password:** %password%

## Log in from the terminal

1. Switch to the **Terminal** tab (or use the web terminal in the right panel).

1. Log in to the cluster API with the `oc` CLI:

   ```bash
   oc login https://api.cluster.example.com:6443 -u admin -p %password% --insecure-skip-tls-verify=true
   ```

### Verify

- `oc whoami` returns admin:

  ```bash
  oc whoami
  ```
- `oc version` prints a Server Version of `4.20-4.22+`:

  ```bash
  oc version
  ```

## Clone the workshop manifests

The Kustomize manifests referenced throughout this guide live in the workshop repository.

```bash
git clone https://github.com/jfbourque/ph-deploy-configure-rhoai ~/rhoai-deploy-configure
cd ~/rhoai-deploy-configure
ls manifests
```

### Verify

- The `manifests/` directory lists the per-phase folders (`01-install`, `02-disconnected`, ...).

> [!NOTE]
> All `oc apply -k manifests/...` paths in this guide are relative to the repository root
> (`~/rhoai-deploy-configure`). Make sure you are working from that directory.

## Next steps

You are logged in on both the console and the CLI, and the manifests are cloned. Continue to
[Module 1](module-01-install-connected.md) to install RHOAI on the cluster.

---

[← Welcome](index.md) | [Index](README.md) | [Module 0: GPU Prerequisites (Optional) →](module-00-gpu-prerequisites.md)
