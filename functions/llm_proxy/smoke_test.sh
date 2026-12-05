#!/usr/bin/env bash
# Calls the live gateway the way the app does. Works while APPCHECK_MODE=monitor (before App Check is enforced).
# Usage: GATEWAY_KEY=AIza... ./smoke_test.sh [openai|perplexity]
set -euo pipefail
BASE="${GATEWAY_URL:-https://posterlens-gateway-173xx7rs.nw.gateway.dev}"
for p in ${1:-openai perplexity}; do
  code=$(curl -s -o /tmp/llm_smoke.json -w '%{http_code}' -X POST "$BASE/v2/llm/$p/chat" \
    -H "Content-Type: application/json" -H "x-api-key: ${GATEWAY_KEY:?set GATEWAY_KEY}" \
    -d '{"messages":[{"role":"user","content":"Reply with the single word: ok"}],"max_tokens":16,"max_completion_tokens":256}')
  echo "$p -> HTTP $code"; [[ "$code" == 200 ]] || { cat /tmp/llm_smoke.json; echo; exit 1; }
done
