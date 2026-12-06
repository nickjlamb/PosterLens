# PosterLens LLM proxy

The iOS app holds **no OpenAI or Perplexity keys**. It sends chat-completion requests to the
PosterLens API Gateway, which forwards them to this Cloud Run function. The function applies
server policy, adds the provider key from Secret Manager, and returns the provider's response
unchanged. **Rotating a key is a server-only job and never needs an App Store release.**

```
iPhone ──x-api-key + App Check token──▶ API Gateway ──▶ llm-proxy (Cloud Run) ──▶ OpenAI / Perplexity
                                                              │
                                                       Secret Manager
                                              openai-api-key, perplexity-api-key
```

| Route | Upstream | Model (set by server) | Token cap |
|---|---|---|---|
| `POST /v2/llm/openai/chat` | `api.openai.com/v1/chat/completions` | `OPENAI_MODEL` (default `gpt-5.6-terra`) | 4096 `max_completion_tokens` |
| `POST /v2/llm/perplexity/chat` | `api.perplexity.ai/chat/completions` | `PERPLEXITY_MODEL` (default `sonar-pro`) | 2000 `max_tokens` |

Server policy: the model in the request is ignored, unknown fields and streaming are dropped,
at most 40 messages / 150k characters, a per-client rate limit (60 per 10 min per instance),
and no prompt or response content is logged. Changing the model is
`gcloud run services update llm-proxy --region europe-west2 --update-env-vars OPENAI_MODEL=...`
and also needs no app update.

## Rotate a key (the whole point)

```bash
PROJECT_ID=<project> ./functions/llm_proxy/rotate_key.sh openai      # or perplexity
```

1. Create a new key at the provider. Leave the old one active.
2. Run the script and paste the new key. It checks the key with the provider, stores it as a new
   Secret Manager version and rolls a new proxy revision.
3. Check a summary (OpenAI) or author questions (Perplexity) in the app, then **revoke the old key**.

## First-time setup

1. **Store the keys.** Create *new* OpenAI and Perplexity keys for the server (the ones that
   shipped inside PosterLens ≤ 2.1 are extractable and will be revoked later), then run
   `rotate_key.sh openai` and `rotate_key.sh perplexity`.
2. **Deploy.** Fill in the four values at the top of `deploy.sh` (the comments show how to look
   them up), then run it. It deploys `llm-proxy` privately, lets only the gateway's service
   account invoke it, and publishes a new gateway config with the `/v2/llm` routes.
   App Check starts in `monitor` mode (logged, not enforced).
3. **Smoke test:** `GATEWAY_KEY=<Evidence_API_Key> ./functions/llm_proxy/smoke_test.sh`
4. **Don't** add an *iOS apps* restriction to the gateway key: it only works when requests send
   an `X-Ios-Bundle-Identifier` header, which the app doesn't, so it would break every route
   (including `/v2/evidence` for older builds). App Check is the protection instead.

## App Check

The app sends a Firebase App Check token (App Attest) in `X-Firebase-AppCheck`, proving the
request comes from the genuine app on a real device. `APPCHECK_MODE` controls the proxy:

- `off`: ignore tokens
- `monitor` (default): verify and log, but allow requests without a valid token
- `enforce`: reject requests without a valid token (HTTP 401, "please update")

Setup: add the iOS app in the Firebase console for this Google Cloud project, register App
Attest under App Check, put `GoogleService-Info.plist` in the Xcode project, and add the
`firebase-ios-sdk` package (FirebaseAppCheck). Once the App Check metrics show nearly all
traffic verified, switch to `enforce`:

```bash
gcloud run services update llm-proxy --region europe-west2 --update-env-vars APPCHECK_MODE=enforce
```

Builds older than 2.2 call the providers directly with the keys in their bundle; they stop
working when those old keys are revoked.

## Update prompts (2.2 and later)

The app reads `GET /v2/app-config` at launch and whenever it returns to the foreground.
Both prompts are off by default and are switched on from the server:

```bash
# Dismissible "Update available" alert for anyone below 2.3 (shown once per version)
gcloud run services update llm-proxy --region europe-west2 --update-env-vars LATEST_APP_VERSION=2.3

# Blocking "Please update PosterLens" screen for anyone below 2.2
gcloud run services update llm-proxy --region europe-west2 --update-env-vars MIN_APP_VERSION=2.2

# Optional custom wording (applies to whichever prompt shows)
gcloud run services update llm-proxy --region europe-west2 --update-env-vars "UPDATE_MESSAGE=..."

# Turn both off
gcloud run services update llm-proxy --region europe-west2 --update-env-vars MIN_APP_VERSION=0,LATEST_APP_VERSION=
```

Only raise `MIN_APP_VERSION` once that version is live on the App Store, or users are locked
out with nothing to update to. Builds before 2.2 don't have this code and never see a prompt.
`/v2/app-config` skips App Check on purpose, so out-of-date builds can always reach it.

## Tests

```bash
cd functions/llm_proxy && pip install -r requirements.txt pytest && python -m pytest -q
```
