#!/usr/bin/env bash
# Point Coder Agents (/agents) at the local vLLM on deathstar by default.
#
# Deployment-wide: an AI provider + a default chat model live in the coderd
# database, so every user and every workspace, current and future, gets this
# model unless an admin changes it.
#
# Idempotent: re-running upserts rather than duplicating. Fails closed on any
# unexpected response instead of reporting a partial success.
#
# Usage:
#   CODER_SESSION_TOKEN=$(cat token.txt) ./scripts/configure-local-llm.sh
#
# Get a token from https://coder.tail944d3b.ts.net/cli-auth (password auth is
# disabled on this deployment, so there is no non-browser way to mint one).

set -euo pipefail

CODER_URL="${CODER_URL:-http://127.0.0.1:7080}"
CODER_CONTAINER="${CODER_CONTAINER:-coder-desktop-coder-1}"

# host.docker.internal, not 172.18.0.1: the bridge gateway IP moves when the
# network is recreated. The extra_hosts entry on the coder service resolves it.
PROVIDER_NAME="local-vllm"
PROVIDER_DISPLAY="Local vLLM (deathstar 4090)"
PROVIDER_TYPE="openai-compat"
PROVIDER_BASE_URL="http://host.docker.internal:8000/v1"
# vLLM here runs without --api-key and accepts any bearer, but the provider
# schema requires a key, so send a labelled placeholder rather than a secret.
PROVIDER_API_KEY="local-vllm-no-auth"

MODEL_ID="qwen3-30b"
MODEL_DISPLAY="Qwen3 30B A3B Instruct (local)"
MODEL_CONTEXT_LIMIT=24576   # vLLM reports max_model_len=24576
MODEL_COMPRESSION_THRESHOLD=80

: "${CODER_SESSION_TOKEN:?set CODER_SESSION_TOKEN (see https://coder.tail944d3b.ts.net/cli-auth)}"

api() { # api METHOD PATH [BODY] -> prints "HTTP_CODE\nBODY"
  local method="$1" path="$2" body="${3:-}"
  if [[ -n "$body" ]]; then
    curl -sS -w '\n%{http_code}' -X "$method" \
      -H "Coder-Session-Token: $CODER_SESSION_TOKEN" \
      -H 'Content-Type: application/json' \
      -d "$body" "${CODER_URL}${path}"
  else
    curl -sS -w '\n%{http_code}' -X "$method" \
      -H "Coder-Session-Token: $CODER_SESSION_TOKEN" \
      "${CODER_URL}${path}"
  fi
}

split_code() { tail -n1 <<<"$1"; }
split_body() { sed '$d' <<<"$1"; }

die() { echo "FAIL: $*" >&2; exit 1; }

echo "== 1/5 preflight: vLLM reachable from inside coderd =="
models_json="$(sudo docker exec "$CODER_CONTAINER" \
  curl -sS -m 10 "${PROVIDER_BASE_URL}/models")" \
  || die "coderd cannot reach ${PROVIDER_BASE_URL}"
python3 -c "
import json,sys
ids=[m['id'] for m in json.load(sys.stdin)['data']]
sys.exit(0 if '${MODEL_ID}' in ids else f'vLLM does not serve ${MODEL_ID}; it serves {ids}')
" <<<"$models_json" || die "model check failed"
echo "   ok: ${MODEL_ID} served at ${PROVIDER_BASE_URL}"

echo "== 2/5 auth =="
resp="$(api GET /api/v2/users/me)"
[[ "$(split_code "$resp")" == 200 ]] || die "token rejected: $(split_body "$resp")"
echo "   ok: $(split_body "$resp" | python3 -c 'import json,sys; u=json.load(sys.stdin); print(u["username"], u["roles"])')"

echo "== 3/5 upsert AI provider =="
resp="$(api GET /api/v2/ai/providers)"
[[ "$(split_code "$resp")" == 200 ]] || die "GET providers -> $(split_code "$resp"): $(split_body "$resp")"
provider_id="$(split_body "$resp" | python3 -c "
import json,sys
d=json.load(sys.stdin)
items=d if isinstance(d,list) else d.get('ai_providers') or d.get('providers') or []
print(next((p['id'] for p in items if p.get('name')=='${PROVIDER_NAME}'), ''))
")"

provider_body="$(python3 -c "
import json
print(json.dumps({
  'name': '${PROVIDER_NAME}',
  'display_name': '${PROVIDER_DISPLAY}',
  'type': '${PROVIDER_TYPE}',
  'base_url': '${PROVIDER_BASE_URL}',
  'api_keys': ['${PROVIDER_API_KEY}'],
  'enabled': True,
}))")"

if [[ -n "$provider_id" ]]; then
  resp="$(api PATCH "/api/v2/ai/providers/${provider_id}" "$provider_body")"
  action=updated
else
  resp="$(api POST /api/v2/ai/providers "$provider_body")"
  action=created
fi
code="$(split_code "$resp")"
[[ "$code" =~ ^(200|201)$ ]] || die "provider ${action} -> ${code}: $(split_body "$resp")"
provider_id="$(split_body "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
echo "   ok: provider ${action} (${provider_id})"

echo "== 4/5 upsert default chat model =="
resp="$(api GET /api/experimental/chats/models)"
[[ "$(split_code "$resp")" == 200 ]] || die "GET chat models -> $(split_code "$resp"): $(split_body "$resp")"
model_uuid="$(split_body "$resp" | python3 -c "
import json,sys
d=json.load(sys.stdin)
items=d if isinstance(d,list) else d.get('models') or d.get('chat_model_configs') or []
print(next((m['id'] for m in items if m.get('model')=='${MODEL_ID}'), ''))
")"

model_body="$(python3 -c "
import json
print(json.dumps({
  'model': '${MODEL_ID}',
  'display_name': '${MODEL_DISPLAY}',
  'ai_provider_id': '${provider_id}',
  'context_limit': ${MODEL_CONTEXT_LIMIT},
  'compression_threshold': ${MODEL_COMPRESSION_THRESHOLD},
  'enabled': True,
  'is_default': True,
}))")"

if [[ -n "$model_uuid" ]]; then
  resp="$(api PATCH "/api/experimental/chats/models/${model_uuid}" "$model_body")"
  action=updated
else
  resp="$(api POST /api/experimental/chats/models "$model_body")"
  action=created
fi
code="$(split_code "$resp")"
[[ "$code" =~ ^(200|201)$ ]] || die "model ${action} -> ${code}: $(split_body "$resp")"
echo "   ok: model ${action}"

echo "== 5/5 verify =="
sudo docker exec coder-desktop-database-1 psql -U coder -d coder -c \
  "select p.name as provider, p.type, p.base_url, p.enabled,
          m.model, m.display_name, m.context_limit, m.is_default
     from ai_providers p
     left join chat_model_configs m on m.ai_provider_id = p.id and not m.deleted
    where not p.deleted;"

echo
echo "DONE. Every user on this deployment now defaults to ${MODEL_ID} on /agents."
echo "Each user still needs the 'Coder Agents User' role:"
echo "  Admin settings > Organizations > <org> > Members > Roles"
