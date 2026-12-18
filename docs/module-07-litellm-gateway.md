<!-- GENERATED from content/modules/ROOT/pages/module-07-litellm-gateway.adoc by scripts/adoc2md.py — edit the .adoc, then regenerate. -->

# Module 7: LiteLLM Gateway (Optional)

In Module 5 you governed model access with Models-as-a-Service, the inference gateway built into RHOAI.
Some teams also run **LiteLLM**, an open source, OpenAI-compatible proxy. LiteLLM gives applications
one endpoint and one API for many back ends: self-hosted vLLM models, external providers such as
OpenAI or Gemini, and other gateways. Applications choose a model by name and never call a provider
API directly. That is **model portability**: you can switch or combine back ends without changing
application code.

In this optional module you deploy LiteLLM on OpenShift Container Platform in front of the models you already served in
this workshop, and you use its fallback routing to keep an application working when a model goes
down.

## How LiteLLM fits with Models-as-a-Service

The two gateways solve different problems and can be combined:

|  | Models-as-a-Service (Module 5) | LiteLLM (this module) |
|---|---|---|
| Role | Governance: subscriptions, self-service API keys, token rate limits, usage telemetry | Portability: one OpenAI-compatible API across many back ends, with fallbacks and load balancing |
| Back ends | `LLMInferenceService` and `ExternalModel` resources on the cluster | Any OpenAI-compatible endpoint, plus 100+ provider APIs |
| Support | Part of Red Hat OpenShift AI (Technology Preview) | Community project, not supported by Red Hat |

In this module, LiteLLM serves the workshop models in two ways:

- **Directly**: LiteLLM calls the token-protected `InferenceService` endpoints from Module 4 (and the
  GPU model from Module 0, if you deployed it) inside the cluster.
- **Through Models-as-a-Service**: LiteLLM calls the Module 5 models through the MaaS gateway with a MaaS API key.
  Subscriptions, rate limits, and telemetry still apply behind LiteLLM.

| LiteLLM model name | Back end | Route |
|---|---|---|
| `granite-33-2b` | Module 4 `InferenceService` (CPU, default model) | Direct, ServiceAccount token |
| `qwen25-05b` | Module 4 `InferenceService` (CPU, alternative model) | Direct, ServiceAccount token |
| `gemma-4-26b-a4b` | GPU `InferenceService` (Module 0 / GPU overlay) | Direct, ServiceAccount token |
| `granite-33-2b-maas` | Module 5 `LLMInferenceService` | MaaS gateway, MaaS API key |
| `qwen25-05b-maas` | Module 5 `LLMInferenceService` (alternative model) | MaaS gateway, MaaS API key |
| `gemma-4-26b-a4b-maas` | Module 5 GPU `LLMInferenceService` (Exercise 10) | MaaS gateway, MaaS API key |
| `ministral-3-14b`, `ministral-3-14b-maas` | Alternative GPU model (Module 5, Exercise 10 note) | Direct, or MaaS gateway |

The Qwen and Gemma entries are **opt-in**: apply the variant that matches the models you deployed.

| Directory | Model entries |
|---|---|
| `manifests/07-litellm` | Granite only (default) |
| `manifests/07-litellm-qwen` | Granite + Qwen, plus the Granite-to-Qwen fallback used in Exercise 5 |
| `manifests/07-litellm-gemma` | Granite + Gemma (direct and through MaaS) |
| `manifests/07-litellm-qwen-gemma` | Granite + Qwen + Gemma |
| `manifests/07-litellm-ministral` | Granite + Ministral 3 14B (alternative GPU model, direct and through MaaS) |

The base holds the Granite entries and the settings as configuration fragments
(`manifests/07-litellm/config/`). The variants add the Qwen and Gemma fragments, and the matching
`RoleBindings`, through kustomize components (`manifests/07-litellm/components/`). For Ministral,
add `../07-litellm/components/ministral` to a variant's `components` list. An init container
joins the fragments into LiteLLM's configuration file. Within a variant, the `-maas` entry of a model
only works if you also published that model through MaaS in Module 5. Calling an entry whose back
end is missing returns an error.

## Prerequisites

- At least one Module 4 model is `Ready` (`granite-33-2b` or `qwen25-05b`)
- Optional: Module 5 completed, for the governed `-maas` entries
- Outbound access to `docker.litellm.ai` to pull the LiteLLM image (mirror it on a disconnected
  cluster)

## Learning objectives

By the end of this module you will be able to:

- Explain when to use LiteLLM alongside Models-as-a-Service
- Give a gateway's ServiceAccount access to token-protected `InferenceService` endpoints
- Deploy LiteLLM on OpenShift Container Platform with a model list that spans direct and governed back ends
- Call several models through one OpenAI-compatible endpoint
- Configure fallback routing so applications survive a model outage
- Use the LiteLLM admin UI to issue scoped virtual keys and review usage

## Exercise 1: Give LiteLLM access to the models

The Module 4 models require a bearer token that is allowed to `get` the `InferenceService`
(`kube-rbac-proxy` checks it on every request). LiteLLM gets its own ServiceAccount, a long-lived
token, and a `RoleBinding` to each model's existing `Role`.

1. Inspect the identity and permission manifests:

   ```bash
   cat manifests/07-litellm/serviceaccount.yaml manifests/07-litellm/rbac-models.yaml
   ```

   ```yaml
   apiVersion: v1
   kind: Secret
   metadata:
     name: litellm-model-token
     namespace: litellm
     annotations:
       kubernetes.io/service-account.name: litellm   # <1>
   type: kubernetes.io/service-account-token
   ---
   apiVersion: rbac.authorization.k8s.io/v1
   kind: RoleBinding
   metadata:
     name: litellm-granite-33-2b
     namespace: rhoai-deploy                          # <2>
   roleRef:
     apiGroup: rbac.authorization.k8s.io
     kind: Role
     name: granite-33-2b-inference-get                # <3>
   subjects:
     - kind: ServiceAccount
       name: litellm
       namespace: litellm
   ```
   - `<1>` The token controller fills this Secret with a long-lived token for the `litellm` ServiceAccount.
   - `<2>` The binding lives in the workshop project, next to the models.
   - `<3>` The `Role` that Module 4 created: `get` on exactly this `InferenceService`. The Qwen and Gemma bindings come with their components (`manifests/07-litellm/components/`).

1. Create the namespace (the rest of the manifests are applied in Exercise 3):

   ```bash
   oc apply -f manifests/07-litellm/namespace.yaml
   ```

## Exercise 2: Create the LiteLLM secrets

LiteLLM needs a **master key**, which clients send to authenticate, and one MaaS API key per
governed model. The admin UI also needs a PostgreSQL database; its credentials go in a second
secret.

1. Create the secret. MaaS API keys last at most 90 days; this example uses 30 days (`720h`):

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')
   export HOST="https://maas.${CLUSTER_DOMAIN}"
   maas_key() {
     curl -sSk -X POST "${HOST}/maas-api/v1/api-keys" \
       -H "Authorization: Bearer $(oc whoami -t)" -H "Content-Type: application/json" \
       -d "{\"name\":\"litellm-$1\",\"expiresIn\":\"720h\",\"subscription\":\"$1\"}" | jq -r '.key // empty'
   }
   oc create secret generic litellm-secrets -n litellm \
     --from-literal=LITELLM_MASTER_KEY="sk-litellm-$(openssl rand -hex 16)" \
     --from-literal=MAAS_API_KEY="$(maas_key granite-33-2b-demo)" \
     --from-literal=MAAS_QWEN_API_KEY="$(maas_key qwen25-05b-demo)" \
     --from-literal=MAAS_GEMMA_API_KEY="$(maas_key gemma-4-26b-a4b-demo)"
   ```

   > [!NOTE]
   > If you skipped Module 5, or did not publish a model there, the corresponding key is empty. The direct entries still work.

1. Create the database secret. The same random password goes into the PostgreSQL settings and into
   LiteLLM's `DATABASE_URL`:

   ```bash
   DB_PASSWORD=$(openssl rand -hex 16)
   oc create secret generic litellm-db -n litellm \
     --from-literal=POSTGRESQL_USER=litellm \
     --from-literal=POSTGRESQL_PASSWORD="${DB_PASSWORD}" \
     --from-literal=POSTGRESQL_DATABASE=litellm \
     --from-literal=DATABASE_URL="postgresql://litellm:${DB_PASSWORD}@litellm-db.litellm.svc.cluster.local:5432/litellm"
   ```

### Verify

- `litellm-secrets` has four keys and `litellm-db` has four keys:

  ```bash
  oc get secret litellm-secrets litellm-db -n litellm -o json | jq -r '.items[] | "\(.metadata.name): \(.data | keys | join(", "))"'
  ```

## Exercise 3: Configure and deploy LiteLLM

1. Review the configuration fragments: the base in `manifests/07-litellm/config/`, and the Qwen and
   Gemma components in `manifests/07-litellm/components/`. The excerpt below combines entries from
   the base and the Qwen component:

   ```bash
   cat manifests/07-litellm/config/*.yaml manifests/07-litellm/components/qwen/*0-*.yaml
   ```

   ```yaml
   model_list:
     - model_name: granite-33-2b                                  # <1>
       litellm_params:
         model: openai/granite-33-2b                              # <2>
         api_base: https://granite-33-2b-predictor.rhoai-deploy.svc.cluster.local:8443/v1  # <3>
         api_key: os.environ/LOCAL_MODEL_TOKEN                    # <4>
     - model_name: granite-33-2b-maas
       litellm_params:
         model: openai/granite-33-2b
         api_base: https://maas.${CLUSTER_DOMAIN}/rhoai-deploy/granite-33-2b-maas/v1  # <5>
         api_key: os.environ/MAAS_API_KEY
   router_settings:
     fallbacks:
       - granite-33-2b: ["qwen25-05b"]                            # <6>
     num_retries: 0
     timeout: 45
     allowed_fails: 0
     cooldown_time: 60
   general_settings:
     master_key: os.environ/LITELLM_MASTER_KEY                    # <7>
   ```
   - `<1>` The name clients use in the `model` field.
   - `<2>` `openai/` tells LiteLLM the back end speaks the OpenAI API (vLLM does). After the slash comes the served model name, which is the `InferenceService` name.
   - `<3>` The in-cluster `kube-rbac-proxy` endpoint (`.status.address.url` of the `InferenceService`). It uses an OpenShift service-CA certificate.
   - `<4>` The ServiceAccount token from Exercise 1, injected as an environment variable.
   - `<5>` Path-based MaaS routing. `${CLUSTER_DOMAIN}` is filled in with `envsubst` when you apply.
   - `<6>` Model portability (Qwen variant only): if `granite-33-2b` fails, LiteLLM answers from `qwen25-05b` (Exercise 5).
   - `<7>` Every client request must carry this key.

1. Deploy LiteLLM with the variant that matches your models (see the table at the top of this
   module). The Deployment's init container assembles the configuration and builds one CA bundle
   from the cluster trust bundle (public CAs, for the MaaS hostname) and the OpenShift service CA
   (for the `InferenceService` endpoints):

   ```bash
   export CLUSTER_DOMAIN=$(oc get ingress.config cluster -o jsonpath='{.spec.domain}')
   LITELLM_DIR=manifests/07-litellm        # or -qwen, -gemma, -qwen-gemma
   oc kustomize ${LITELLM_DIR} | envsubst '${CLUSTER_DOMAIN}' | oc apply -f -
   oc rollout status deploy/litellm -n litellm --timeout=5m
   ```

   The configuration fragments are generated as a `ConfigMap` whose name carries a content hash
   (`litellm-config-<hash>`), so applying a changed configuration restarts the proxy automatically.

### Verify

- The pod is `Running`, and the Route answers `401` without a key:

  ```bash
  oc get pods -n litellm
  export LITELLM_URL="https://$(oc get route litellm -n litellm -o jsonpath='{.spec.host}')"
  curl -sS -o /dev/null -w "%{http_code}\n" "${LITELLM_URL}/v1/models"
  ```

## Exercise 4: Call the models through one endpoint

1. List the models LiteLLM serves:

   ```bash
   export LITELLM_KEY=$(oc get secret litellm-secrets -n litellm -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)
   curl -sS "${LITELLM_URL}/v1/models" -H "Authorization: Bearer ${LITELLM_KEY}" | jq -r '.data[].id'
   ```

1. Send the same request to each model. Only the `model` value changes:

   ```bash
   for m in $(curl -sS "${LITELLM_URL}/v1/models" -H "Authorization: Bearer ${LITELLM_KEY}" | jq -r '.data[].id'); do
     echo "--- ${m}"
     curl -sS -m 120 "${LITELLM_URL}/v1/chat/completions" \
       -H "Authorization: Bearer ${LITELLM_KEY}" -H "Content-Type: application/json" \
       -d "{\"model\":\"${m}\",\"messages\":[{\"role\":\"user\",\"content\":\"In one sentence, what is OpenShift?\"}],\"max_tokens\":40}" \
       | jq -r '.choices[0].message.content // .error.message'
   done
   ```

   The loop calls every model LiteLLM is configured with; models whose back end you did not deploy
   return an error. The `-maas` calls go through the
   MaaS gateway, so they count against the subscription's token limit (100 tokens per minute in
   Module 5): repeated calls return `429` from MaaS, passed through by LiteLLM.

### Verify

- Every deployed model answers through `${LITELLM_URL}`, and the response's `model` field names the
  model that served it.

## Exercise 5: Model portability with fallbacks

The Qwen variants (`manifests/07-litellm-qwen` and `-qwen-gemma`) send `granite-33-2b` requests to
`qwen25-05b` when Granite fails. Stop Granite and watch an unchanged client keep working. This
exercise needs both Module 4 models deployed and a Qwen variant applied.

1. Stop the Granite `InferenceService` (the dashboard's **Stop** action uses the same annotation):

   ```bash
   oc annotate inferenceservice granite-33-2b -n rhoai-deploy serving.kserve.io/stop=true --overwrite
   oc wait --for=delete pod -l serving.kserve.io/inferenceservice=granite-33-2b -n rhoai-deploy --timeout=3m
   ```

1. Call `granite-33-2b` two times, and look at which model answered:

   ```bash
   for i in 1 2; do
     curl -sS -m 120 -o /tmp/r.json -w "HTTP %{http_code} in %{time_total}s, " "${LITELLM_URL}/v1/chat/completions" \
       -H "Authorization: Bearer ${LITELLM_KEY}" -H "Content-Type: application/json" \
       -d '{"model":"granite-33-2b","messages":[{"role":"user","content":"Say hello in five words."}],"max_tokens":20}'
     jq -r '"answered by: \(.model)"' /tmp/r.json
   done
   ```

   Both calls succeed and are answered by `qwen25-05b`. The first can take up to about 45 seconds:
   LiteLLM waits for its per-attempt `timeout` on the connection it still holds to the old Granite pod,
   then falls back. After that failure, Granite is in **cooldown** for 60 seconds, so the second call goes
   straight to Qwen in a second or two.

1. Start Granite again. Once the cooldown has passed, `granite-33-2b` requests are served by Granite
   again:

   ```bash
   oc annotate inferenceservice granite-33-2b -n rhoai-deploy serving.kserve.io/stop-
   oc wait inferenceservice/granite-33-2b -n rhoai-deploy --for=condition=Ready --timeout=10m
   ```

> [!IMPORTANT]
> On AWS and other clouds, the load balancer in front of the OpenShift router drops connections that send no data for 60 seconds, whatever the Route's timeout annotation says. That is why the configuration uses `num_retries: 0` and a 45-second `timeout`, so that timeout plus fallback stays under 60 seconds. For long answers, ask for a streamed response (`"stream": true`); the first tokens then keep the connection alive.

### Verify

- With Granite stopped, `granite-33-2b` requests return `200` and are answered by `qwen25-05b`.
  After Granite is back and the cooldown has passed, they are answered by `granite-33-2b` again.

## Exercise 6: Use the LiteLLM admin UI

With a database connected, LiteLLM has a web UI for managing models, **virtual keys**, and usage.
Virtual keys let you give each application or team its own key, limited to certain models and with an
expiry or budget, without sharing the master key.

1. Get the UI address and the login credentials. The username is `admin`, and the password is the
   master key:

   ```bash
   echo "UI:       ${LITELLM_URL}/ui"
   echo "Username: admin"
   echo "Password: $(oc get secret litellm-secrets -n litellm -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)"
   ```

1. Open the UI in your browser and log in. Browse the **Models** page (the model list from Exercise 3)
   and the **Logs** page, which records the requests you sent in Exercises 4 and 5.

1. Create a virtual key that may only use `qwen25-05b` and expires in one hour. You can do this on the
   **Virtual Keys** page, or with the API:

   ```bash
   export APP_KEY=$(curl -sS -X POST "${LITELLM_URL}/key/generate" \
     -H "Authorization: Bearer ${LITELLM_KEY}" -H "Content-Type: application/json" \
     -d '{"key_alias":"demo-app","models":["qwen25-05b"],"duration":"1h"}' | jq -r .key)
   for m in qwen25-05b granite-33-2b; do
     echo -n "${m}: "
     curl -sS -o /dev/null -w "%{http_code}\n" "${LITELLM_URL}/v1/chat/completions" \
       -H "Authorization: Bearer ${APP_KEY}" -H "Content-Type: application/json" \
       -d "{\"model\":\"${m}\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":5}"
   done
   ```

   The key works for `qwen25-05b` (`200`) and is refused for `granite-33-2b` (`403`). Use a model you
   deployed: with the default variant, scope the key to `granite-33-2b` instead.

1. Refresh **Virtual Keys** in the UI: the `demo-app` key appears with its model restriction, expiry,
   and the requests it made.

### Verify

- You can log in to the UI as `admin`, and the virtual key is accepted only for the model it is
  scoped to.

## Troubleshooting

**The UI login fails with `Not connected to DB!`.** LiteLLM cannot reach PostgreSQL. Check that the
`litellm-db` pod is `Running` and that `DATABASE_URL` in the `litellm-db` secret matches the
PostgreSQL password, then restart LiteLLM: `oc rollout restart deploy/litellm -n litellm`. The
readiness endpoint shows the database state: `curl -s ${LITELLM_URL}/health/readiness | jq .db`.

**A direct model returns `401` or `403`.** The `RoleBinding` for that model is missing, or the model's
`Role` does not exist yet (deploy the model first). Check:
`oc get rolebinding -n rhoai-deploy | grep litellm`.

**`SSL: CERTIFICATE_VERIFY_FAILED`.** The CA bundle is incomplete. Check that both ConfigMaps are filled
in (`oc get cm litellm-service-ca litellm-trusted-ca -n litellm -o yaml`), then restart the pod. If
your MaaS gateway uses a private CA, add that CA to the cluster trust bundle
(`proxy/cluster` `trustedCA`).

**A `-maas` model returns `401`.** The MaaS API key is empty or expired (keys last at most 90 days).
Create a new key, update `litellm-secrets`, and run `oc rollout restart deploy/litellm -n litellm`.

**The connection drops after about 60 seconds.** This is the cloud load balancer's idle timeout (see
Exercise 5). Use `"stream": true` for long answers.

## Module summary

**What you accomplished:**

- Deployed LiteLLM on OpenShift Container Platform with its own ServiceAccount, master key, CA bundle, and PostgreSQL database
- Served the workshop's self-hosted models directly and the Models-as-a-Service models through the MaaS gateway,
  all from one OpenAI-compatible endpoint
- Kept a client working through a model outage with fallback routing and cooldowns
- Issued a virtual key scoped to one model from the LiteLLM admin UI

**Key takeaways:**

- LiteLLM adds portability (one API, many back ends, fallbacks); Models-as-a-Service adds governance
  (subscriptions, keys, token limits). Placing LiteLLM in front of Models-as-a-Service keeps both.
- Token-protected `InferenceService` endpoints need a ServiceAccount token with `get` on the
  `InferenceService`, plus trust in the OpenShift service CA.
- Size gateway timeouts for the whole path, including the cloud load balancer's idle timeout.

**Next steps:**

Continue to the [Conclusion](07-conclusion.md).

## References

- Red Hat Developer: [Route external and local LLMs with Models-as-a-Service](https://developers.redhat.com/articles/2026/05/25/route-external-and-local-llms-models-as-a-service)
- LiteLLM documentation: [Proxy configuration](https://docs.litellm.ai/docs/proxy/configs) and [Fallbacks, retries, timeouts and cooldowns](https://docs.litellm.ai/docs/proxy/reliability)

---

[← Module 6: Scaling llm-d](module-06-llmd-scaling.md) | [Index](README.md) | [Conclusion →](07-conclusion.md)
