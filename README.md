# ph-deploy-configure-rhoai

RHOAI Deploy & Configure Workshop — A CPU-completable, hands-on lab that walks participants through installing, configuring, serving (vLLM), governing (MaaS), scaling (llm-d + KEDA), and observing Red Hat OpenShift AI on OCP 4.20+. Supports RHOAI 3.4 and 3.5 from a single codebase using conditional content gating.

📖 **Read the workshop:** [docs/](docs/README.md) — a Markdown version of every module, browsable on GitHub.
🇫🇷 **Version française :** [docs/fr/](docs/fr/README.md)
It is generated from the Showroom AsciiDoc source in `content/modules/ROOT/pages` with
`python3 scripts/adoc2md.py` (run `python3 scripts/adoc2md.py --check` to verify it is up to date).

⚙️ **Automated install:** [`scripts/install.sh`](scripts/install.sh) runs every workshop step from the
manifests in this repository (log in with `oc` as cluster-admin first):

```bash
scripts/install.sh                 # list the steps
scripts/install.sh default         # full workshop: Granite on CPU + GPU configuration for the detected GPU
scripts/install.sh gpu-detect      # show the detected GPU and the configuration default would apply
scripts/install.sh preflight rhoai serving vllm-cpu   # or run selected steps
CLEAN_DRY_RUN=yes scripts/install.sh clean            # preview removal of everything the workshop installed
scripts/install.sh clean           # remove it (asks for confirmation)
```

`default` installs the GPU stack first, then reads the GPU type and memory (GPU Feature Discovery node
labels) and applies the matching configuration:

| Detected GPU (memory per device) | Example | GPU model configuration | Hardware profile |
|---|---|---|---|
| None | CPU-only cluster | CPU workshop only | — |
| < 20 GB | T4, small MIG slice | Granite 3.3 2B on GPU (Gemma does not fit) | `nvidia-gpu` |
| 20–39 GB | L4, A10 | Gemma 4 26B-A4B NVFP4, 8K context | `nvidia-gpu` |
| ≥ 40 GB, Hopper | H100, H200 | Gemma 4 26B-A4B FP8, 32K context | `nvidia-h100` |
| ≥ 40 GB, other | A100, L40S | Gemma 4 26B-A4B FP8, 32K context | `nvidia-gpu` |

With one GPU, Gemma is served through MaaS only (and through LiteLLM); with two or more, it is also
deployed as an `InferenceService`.

Ministral 3 14B (FP8, fits one 24 GB GPU) is available as an alternative GPU model:
`GPU_MODEL_DIR=manifests/04-vllm/ministral-3-14b-gpu scripts/install.sh vllm-gpu` and
`GPU_MAAS_MODEL_DIR=manifests/05-maas/model-ministral scripts/install.sh maas-gpu`.
On H100 (Hopper) GPUs, use the `ministral-3-14b-h100` and `model-ministral-h100` overlays instead
(64K context, `nvidia-h100` hardware profile); `scripts/deploy-model.sh` picks them automatically.

**Deploy one model:** [`scripts/deploy-model.sh`](scripts/deploy-model.sh) deploys, tests or removes a
single model on an installed cluster, as single serving (KServe `InferenceService`, token auth) or
through MaaS (API keys, rate limits):

```bash
scripts/deploy-model.sh <granite|qwen|gemma|ministral> <single|maas> [--gpu] [--litellm]
scripts/deploy-model.sh ministral maas --litellm   # publish through MaaS, then refresh LiteLLM
scripts/deploy-model.sh granite single --gpu       # Granite on the GPU instead of the CPU
scripts/deploy-model.sh delete qwen single         # remove a model
scripts/deploy-model.sh status                     # deployed models and GPU usage
```

Granite and Qwen run on CPU (Granite also on GPU with `--gpu`, single serving only); Gemma and
Ministral need a GPU with at least 20 GB. On a single-GPU cluster, deploying a GPU model frees the GPU
from the other workshop GPU models.

**Owner:** eformat
**Migrated from:** https://github.com/rhai-code/zt-rhoai-deploy-configure-showroom

---

## What was set up

1. Repository created (migrated from existing Showroom repo)
2. `catalog-info.yaml` added to repository
3. Registered in Developer Hub catalog
4. Orchestrator workflow started — your AI-guided content pipeline is running!

## What happens next

Claude will walk you through the entire content lifecycle — from intake and spec creation, through Jira tracking and reviews, all the way to a published lab on RHDP. Just follow the prompts!

## Getting started

### DevSpaces (recommended)

1. Open in DevSpaces: `https://devspaces.apps.ocpv-infra02.wdc07.infra.demo.redhat.com#https://github.com/jfbourque/ph-deploy-configure-rhoai`
2. Use Claude via the **extension** or the **CLI**:
   - **Extension:** Click the **Claude** icon in the sidebar, click **New Session**. If the Claude icon is not visible, open **Extensions** (`Ctrl/Cmd+Shift+X`), find **Claude Code for VS Code** under the DevSpaces section, click it, then click **Enable (Workspace)**.
   - **CLI:** Open a terminal and run `claude`
3. Run `/rhdp-publishing-house` — and you're off!

### Local machine

1. Install the skills:
   ```
   git clone -b prod https://github.com/rhpds/rhdp-publishing-house-skills.git ~/.claude/skills/publishing-house
   ```
2. Clone the repo:
   ```
   git clone https://github.com/jfbourque/ph-deploy-configure-rhoai
   ```
3. `cd ph-deploy-configure-rhoai`
4. Start Claude CLI: `claude`
5. Run `/rhdp-publishing-house` — and you're off!
