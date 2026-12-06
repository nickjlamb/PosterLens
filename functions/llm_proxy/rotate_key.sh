#!/usr/bin/env bash
# Rotate a provider key with no app update.
#   ./functions/llm_proxy/rotate_key.sh openai        (or perplexity)
# 1. Create the new key at the provider (keep the old one alive for now).
# 2. Run this script and paste the new key when asked.
# 3. When it says the smoke test passed, revoke the OLD key at the provider.
set -euo pipefail
PROVIDER="${1:?usage: rotate_key.sh openai|perplexity}"
PROJECT_ID="${PROJECT_ID:-posterlens-backend}"
REGION="europe-west2"
case "$PROVIDER" in openai|perplexity) ;; *) echo "openai or perplexity"; exit 1;; esac
SECRET="$PROVIDER-api-key"

read -rsp "Paste the new $PROVIDER key (input hidden): " KEY; echo
[[ -n "$KEY" ]] || { echo "empty key"; exit 1; }

# Check the key works before storing it (catches paste mistakes).
AUTH() { printf 'Authorization: Bearer %s' "$KEY"; }
RESP="$(mktemp)"
if [[ "$PROVIDER" == openai ]]; then
  code=$(curl -s -o "$RESP" -w '%{http_code}' -H @<(AUTH) https://api.openai.com/v1/models)
else
  code=$(curl -s -o "$RESP" -w '%{http_code}' -H @<(AUTH) -H 'Content-Type: application/json' \
    -d '{"model":"sonar-pro","messages":[{"role":"user","content":"Reply with the word ok."}],"max_tokens":16}' \
    https://api.perplexity.ai/chat/completions)
fi
if [[ "$code" != 200 ]]; then
  if [[ "$code" == 401 || "$code" == 403 ]]; then
    echo "The provider rejected that key (HTTP $code). Nothing was changed."
  else
    echo "Couldn't confirm the key (HTTP $code). Nothing was changed. Provider said:"
    head -c 400 "$RESP"; echo
  fi
  rm -f "$RESP"; exit 1
fi
rm -f "$RESP"
echo "Key accepted by $PROVIDER."
if ! gcloud secrets describe "$SECRET" --project "$PROJECT_ID" >/dev/null 2>&1; then
  gcloud services enable secretmanager.googleapis.com --project "$PROJECT_ID"
  gcloud secrets create "$SECRET" --replication-policy=automatic --project "$PROJECT_ID" >/dev/null
  echo "Created secret $SECRET."
fi
if ! gcloud secrets describe "$SECRET" --project "$PROJECT_ID" >/dev/null 2>&1; then
  gcloud services enable secretmanager.googleapis.com --project "$PROJECT_ID"
  gcloud secrets create "$SECRET" --replication-policy=automatic --project "$PROJECT_ID"
fi
printf '%s' "$KEY" | gcloud secrets versions add "$SECRET" --data-file=- --project "$PROJECT_ID" >/dev/null
unset KEY
echo "Stored as a new version of $SECRET."

if gcloud functions describe llm-proxy --gen2 --region "$REGION" --project "$PROJECT_ID" --quiet >/dev/null 2>&1; then
  # Secrets pinned to :latest are read when an instance starts, so roll a new revision.
  gcloud run services update llm-proxy --region "$REGION" --project "$PROJECT_ID" \
    --update-labels "key-rotated=$(date +%Y%m%d%H%M%S)" >/dev/null
  echo "New proxy revision is live."
  echo "Open PosterLens and run a summary (OpenAI) or author questions (Perplexity) to confirm,"
  echo "then revoke the OLD $PROVIDER key at the provider."
else
  echo "llm-proxy isn't deployed yet; run deploy.sh next."
fi
