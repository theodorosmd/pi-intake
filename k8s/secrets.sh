#!/usr/bin/env bash
# Crée les Secrets du cluster à partir de tes fichiers .env locaux. Aucune valeur n'est écrite dans git.
# Relançable sans risque. Le mot de passe de la base n'est créé qu'une fois (le volume le garde).
#
#   k8s/secrets.sh                      tout ; la clé LLM est d'abord la clé maître (temporaire)
#   k8s/secrets.sh --cle-llm            remplace-la par la clé virtuelle INTAKE_PROD (litellm/cles-virtuelles.env,
#                                       créée par litellm/creer_cles.py une fois LiteLLM démarré)
#   GHCR_USER=… GHCR_TOKEN=… k8s/secrets.sh   crée aussi ghcr-pull (jeton en lecture seule, read:packages)
#
# La configuration de LiteLLM n'est plus créée ici : elle fait partie du chart (chart/files/).
set -euo pipefail
cd "$(dirname "$0")/.."
NS=intake

cle_llm() {
  kubectl -n $NS create secret generic gateway-llm-key --from-env-file=<(grep -E "^$1=" "$2" | sed "s/^$1=/LLM_API_KEY=/") \
    --dry-run=client -o yaml | kubectl apply -f -
}

if [ "${1:-}" = "--cle-llm" ]; then
  cle_llm INTAKE_PROD litellm/cles-virtuelles.env
  kubectl -n $NS rollout restart deployment/intake-gateway deployment/summary-worker
  echo "Clé virtuelle INTAKE_PROD en place (passerelle et worker redémarrés)."
  exit 0
fi

kubectl apply -f k8s/00-namespace.yaml

kubectl -n $NS create secret generic litellm-env --from-env-file=litellm/.env \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n $NS create secret generic worker-env --from-env-file=../summary-worker/.env \
  --dry-run=client -o yaml | kubectl apply -f -

# La passerelle : seulement les variables qu'elle lit, liste fermée. Copier tout le .env embarquait
# aussi des réglages de débogage (LOGS_EN_CLAIR, WEBHOOK_SIGNATURE_OFF, ENREGISTRER_AUDIO, API_DOCS)
# et des clés sans rapport. PUBLIC_HOST, LLM_API_BASE, WORKER_URL, TTS_MODEL et DATABASE_URL sont fixés par le Deployment ; la clé LiteLLM
# vient du secret gateway-llm-key, créé après le démarrage de LiteLLM.
# INTERNAL_TOKEN vient du secret internal-token (partagé avec le worker), pas du .env.
GATEWAY_VARS='TELNYX_API_KEY|TELNYX_PUBLIC_KEY|OPENAI_API_KEY|LLM_MODEL|TTS_VOICE|EMBEDDING_MODEL|MCP_TOKEN|STAFF_API_TOKEN|RETENTION_DAYS|STT_LANGUAGE|LLM_TEMPERATURE|RAG_SEUIL|RAG_RECHAUFFAGE'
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

# Jeton des routes internes, partagé par la passerelle et le worker (/summarize) : créé une fois.
kubectl -n $NS get secret internal-token >/dev/null 2>&1 || \
  kubectl -n $NS create secret generic internal-token --from-literal=INTERNAL_TOKEN="$(openssl rand -hex 32)"

# Clé LLM de la passerelle et du worker. Les clés virtuelles n'existent qu'une fois LiteLLM démarré :
# la clé maître sert au premier démarrage, puis `k8s/secrets.sh --cle-llm` la remplace.
if ! kubectl -n $NS get secret gateway-llm-key >/dev/null 2>&1; then
  cle_llm LITELLM_MASTER_KEY litellm/.env
  echo "gateway-llm-key = clé maître, TEMPORAIRE : lance k8s/secrets.sh --cle-llm une fois les clés virtuelles créées."
fi

# Images privées sur GHCR.
if [ -n "${GHCR_TOKEN:-}" ]; then
  kubectl -n $NS create secret docker-registry ghcr-pull --docker-server=ghcr.io \
    --docker-username="${GHCR_USER:?GHCR_USER requis avec GHCR_TOKEN}" --docker-password="$GHCR_TOKEN" \
    --dry-run=client -o yaml | kubectl apply -f -
elif ! kubectl -n $NS get secret ghcr-pull >/dev/null 2>&1; then
  echo "Il manque ghcr-pull. Relance avec : GHCR_USER=… GHCR_TOKEN=… k8s/secrets.sh" >&2
  exit 1
fi

echo "Secrets créés dans le namespace $NS."
