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
scripts/install.sh default         # full workshop: Granite on CPU + Gemma on GPU (H100 builds on Hopper)
scripts/install.sh preflight rhoai serving vllm-cpu   # or run selected steps
CLEAN_DRY_RUN=yes scripts/install.sh clean            # preview removal of everything the workshop installed
scripts/install.sh clean           # remove it (asks for confirmation)
```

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
