#!/usr/bin/env bash
# Crée les Secrets du cluster à partir de tes fichiers .env locaux. Aucune valeur n'est écrite dans git.
# Relançable sans risque. Le mot de passe de la base n'est créé qu'une fois (le volume le garde).
set -euo pipefail
cd "$(dirname "$0")/.."
NS=intake

kubectl apply -f k8s/00-namespace.yaml

kubectl -n $NS create secret generic litellm-env --from-env-file=litellm/.env \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n $NS create secret generic worker-env --from-env-file=../summary-worker/.env \
  --dry-run=client -o yaml | kubectl apply -f -

# La passerelle : seulement les variables qu'elle lit, liste fermée. Copier tout le .env embarquait
# aussi des réglages de débogage (LOGS_EN_CLAIR, WEBHOOK_SIGNATURE_OFF, ENREGISTRER_AUDIO, API_DOCS)
# et des clés sans rapport. PUBLIC_HOST, LLM_API_BASE, WORKER_URL, TTS_MODEL et DATABASE_URL sont fixés par le Deployment ; la clé LiteLLM
# vient du secret gateway-llm-key, créé après le démarrage de LiteLLM.
GATEWAY_VARS='TELNYX_API_KEY|TELNYX_PUBLIC_KEY|OPENAI_API_KEY|LLM_MODEL|TTS_VOICE|EMBEDDING_MODEL|MCP_TOKEN|STAFF_API_TOKEN|INTERNAL_TOKEN|RETENTION_DAYS|STT_LANGUAGE|LLM_TEMPERATURE|RAG_SEUIL|RAG_RECHAUFFAGE'
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
grep -E "^(${GATEWAY_VARS})=" ../intake-py/.env > "$tmp" || true
if grep -qE '^(LOGS_EN_CLAIR|WEBHOOK_SIGNATURE_OFF|ENREGISTRER_AUDIO|API_DOCS)=' ../intake-py/.env; then
  echo "Note : réglages de débogage présents dans ../intake-py/.env, non copiés dans le cluster."
fi
kubectl -n $NS create secret generic gateway-env --from-env-file="$tmp" \
  --dry-run=client -o yaml | kubectl apply -f -
rm -f "$tmp"

kubectl -n $NS get secret litellm-db >/dev/null 2>&1 || \
  kubectl -n $NS create secret generic litellm-db --from-literal=POSTGRES_PASSWORD="$(openssl rand -hex 16)"

# Mot de passe de la base de la passerelle : créé une fois, jamais affiché.
kubectl -n $NS get secret intake-db >/dev/null 2>&1 || \
  kubectl -n $NS create secret generic intake-db --from-literal=PASSWORD="$(openssl rand -hex 16)"

kubectl -n $NS create configmap litellm-config --from-file=config.yaml=litellm/config.yaml \
  --dry-run=client -o yaml | kubectl apply -f -

echo "Secrets et configuration créés dans le namespace $NS."
