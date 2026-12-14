#!/usr/bin/env bash
# One-off setup / redeploy of the PosterLens LLM proxy and the gateway routes.
# Values below are for posterlens-backend (owned by info@pharmatools.ai). Run:
#   ./functions/llm_proxy/deploy.sh               (proxy + gateway config)
#   ./functions/llm_proxy/deploy.sh --proxy-only  (code changes to the proxy only)
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-posterlens-backend}"        # gcloud api-gateway gateways list --location=europe-west2 --format='value(name)'  (project is in the path)
API_ID="${API_ID:-posterlens-api}"                # gcloud api-gateway apis list --project "$PROJECT_ID"
GATEWAY_ID="${GATEWAY_ID:-posterlens-gateway}"        # gcloud api-gateway gateways list --location=europe-west2 --project "$PROJECT_ID"
GATEWAY_SA="${GATEWAY_SA:-93840016024-compute@developer.gserviceaccount.com}"        # the service account the existing gateway config uses to call evidence-v2:
                                    # gcloud api-gateway api-configs describe <current-config> --api "$API_ID" --project "$PROJECT_ID" --format='value(gatewayServiceAccount)'
REGION="europe-west2"
APPCHECK_MODE="${APPCHECK_MODE:-enforce}"   # live since 14 Dec 2026; APPCHECK_MODE=monitor ./deploy.sh to relax

for v in PROJECT_ID API_ID GATEWAY_ID GATEWAY_SA; do
  [[ -n "${!v}" ]] || { echo "Set $v (see comments at the top of this script)"; exit 1; }
done
HERE="$(cd "$(dirname "$0")" && pwd)"

echo "== 1. Secrets (created once; values are added with rotate_key.sh)"
gcloud services enable secretmanager.googleapis.com cloudfunctions.googleapis.com run.googleapis.com \
  cloudbuild.googleapis.com firebaseappcheck.googleapis.com --project "$PROJECT_ID"
for s in openai-api-key perplexity-api-key; do
  gcloud secrets describe "$s" --project "$PROJECT_ID" >/dev/null 2>&1 || \
    gcloud secrets create "$s" --replication-policy=automatic --project "$PROJECT_ID"
  if ! gcloud secrets versions list "$s" --project "$PROJECT_ID" --filter=state=enabled --format='value(name)' | grep -q .; then
    echo "   $s has no value yet. Run: ./functions/llm_proxy/rotate_key.sh ${s%%-api-key}"; exit 1
  fi
done

echo "== 2. Deploy llm-proxy (private; only the gateway can call it)"
# The function runs as the default compute service account; let it read the two secrets.
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
for s in openai-api-key perplexity-api-key; do
  gcloud secrets add-iam-policy-binding "$s" --project "$PROJECT_ID" \
    --member "serviceAccount:${PROJECT_NUMBER}-compute@developer.gserviceaccount.com" \
    --role roles/secretmanager.secretAccessor >/dev/null
done
gcloud functions deploy llm-proxy --gen2 --project "$PROJECT_ID" --region "$REGION" \
  --runtime python312 --source "$HERE" --entry-point llm_proxy --trigger-http --no-allow-unauthenticated \
  --memory 512Mi --timeout 120s --max-instances 10 \
  --set-env-vars "APPCHECK_MODE=$APPCHECK_MODE,FIREBASE_PROJECT_ID=$PROJECT_ID,GOOGLE_CLOUD_PROJECT=$PROJECT_ID" \
  --set-secrets "OPENAI_API_KEY=openai-api-key:latest,PERPLEXITY_API_KEY=perplexity-api-key:latest"

URL="$(gcloud functions describe llm-proxy --gen2 --region "$REGION" --project "$PROJECT_ID" --format='value(serviceConfig.uri)')"
gcloud run services add-iam-policy-binding llm-proxy --region "$REGION" --project "$PROJECT_ID" \
  --member "serviceAccount:$GATEWAY_SA" --role roles/run.invoker >/dev/null
# The function's own service account needs to verify App Check tokens.
RUN_SA="$(gcloud functions describe llm-proxy --gen2 --region "$REGION" --project "$PROJECT_ID" --format='value(serviceConfig.serviceAccountEmail)')"
gcloud projects add-iam-policy-binding "$PROJECT_ID" --member "serviceAccount:$RUN_SA" \
  --role roles/firebaseappcheck.tokenVerifier --condition=None >/dev/null

if [[ "${1:-}" == "--proxy-only" ]]; then
  echo "Done (proxy only). Proxy: $URL  App Check: $APPCHECK_MODE"; exit 0
fi

echo "== 3. New gateway config with the /v2/llm routes"
RENDERED="$(mktemp -t openapi).yaml"
sed "s#LLM_PROXY_URL#${URL}#g" "$HERE/../openapi.yaml" > "$RENDERED"
CONFIG="posterlens-$(date +%Y%m%d-%H%M%S)"
gcloud api-gateway api-configs create "$CONFIG" --api "$API_ID" --project "$PROJECT_ID" \
  --openapi-spec "$RENDERED" --backend-auth-service-account "$GATEWAY_SA"
gcloud api-gateway gateways update "$GATEWAY_ID" --api "$API_ID" --api-config "$CONFIG" \
  --location "$REGION" --project "$PROJECT_ID"

echo "Done. Proxy: $URL  Gateway config: $CONFIG  App Check: $APPCHECK_MODE"
echo "Smoke test: GATEWAY_KEY=... ./functions/llm_proxy/smoke_test.sh"
