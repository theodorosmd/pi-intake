# pi-intake — déploiement de l'agent vocal d'accueil

Ce dépôt contient tout ce qui fait tourner l'agent sur le cluster : le chart Helm, les manifestes Kubernetes, la configuration du proxy LiteLLM et le workflow de déploiement. Le code de l'agent est dans le dépôt `intake-py`, celui du worker de résumé dans `summary-worker`.

## Ce qui tourne

Un chart Helm (`chart/`) déploie cinq éléments dans le namespace `intake` d'un cluster k3s :

- la passerelle d'appel (`intake-py`), exposée sur `intake.theappstudio.co` avec un certificat Let's Encrypt ;
- le worker de résumé (`summary-worker`) ;
- le proxy LiteLLM, par lequel passent les appels au modèle ;
- une base Postgres 16 avec l'extension pgvector (appels, dossiers, base de connaissances) ;
- une sauvegarde nocturne de la base à 3 h 30 (heure de Paris), conservée 7 jours.

Les valeurs qui changent d'un environnement à l'autre sont dans `chart/values.yaml`. Les modèles du dossier `chart/templates/` n'en contiennent aucune.

## Du commit à la production

1. **Commit sur `main` dans `intake-py`.** La CI (`.github/workflows/ci.yml`) lance `ruff`, puis toute la suite de tests sur une vraie base Postgres avec pgvector, comme en production. Une pull request subit les mêmes vérifications, mais ne publie rien.
2. **Image.** Si les vérifications passent, la CI construit l'image Docker et la publie sur GHCR (`ghcr.io/theodorosmd/intake-py`) avec une étiquette liée au commit, par exemple `sha-9bfd5a4`. Un contenu donné a une seule étiquette, pour toujours.
3. **Déploiement, déclenché à la main.** Dans ce dépôt, le workflow `deploy` (onglet Actions) demande l'étiquette de la passerelle à déployer (et, en option, celle du worker). Il tourne dans l'environnement protégé `production`, vérifie que l'image existe bien sur GHCR, ouvre un tunnel SSH vers l'API Kubernetes avec un compte de déploiement aux droits limités (`k8s/deploy-rbac.yaml`), puis exécute :

   ```
   helm upgrade --install intake ./chart -n intake --set-string gateway.image.tag=<étiquette> \
     --wait --timeout 5m --rollback-on-failure --take-ownership
   ```

   Si les pods ne deviennent pas prêts, Helm revient tout seul à la révision précédente. Le workflow affiche ensuite l'historique des révisions Helm.

   **Premier déploiement après l'audit de décembre :** la configuration de LiteLLM est maintenant dans le chart (`chart/files/litellm-config.yaml`) ; `--take-ownership` laisse Helm reprendre le ConfigMap `litellm-config` créé autrefois par `k8s/secrets.sh`. Relancer d'abord `k8s/secrets.sh` (il crée le secret `internal-token`, partagé par la passerelle et le worker), puis `kubectl apply -f k8s/00-namespace.yaml -f k8s/deploy-rbac.yaml` (étiquettes Pod Security et droits sur les NetworkPolicies).

## Revenir en arrière

Chaque déploiement crée une révision Helm. Pour revenir à la précédente :

```
helm history intake -n intake
helm rollback intake <révision> -n intake
```

On peut aussi relancer le workflow `deploy` avec l'étiquette d'une image plus ancienne.

## Secrets

Les mots de passe et clés ne sont pas dans ce dépôt. Le `.env` de `intake-py` doit contenir `STAFF_API_TOKEN` (API du tableau de bord du cabinet, `/staff`) : sans lui, ces routes répondent 503. L'application web `intake-desk` (dépôt `ai-labs`) utilise la même valeur. Le script `k8s/secrets.sh` crée les secrets du cluster à partir de fichiers `.env` locaux, qui sont ignorés par git ; pour la passerelle, il ne copie qu'une liste fermée de variables (jamais les réglages de débogage comme `WEBHOOK_SIGNATURE_OFF` ou `LOGS_EN_CLAIR`).

| Secret | Créé par | Contenu |
|---|---|---|
| `gateway-env` | `k8s/secrets.sh` | Variables de la passerelle (liste fermée) |
| `worker-env` | `k8s/secrets.sh` | `.env` du worker |
| `litellm-env` | `k8s/secrets.sh` | Clés du proxy LiteLLM |
| `internal-token` | `k8s/secrets.sh`, une fois | Jeton des routes internes, partagé par la passerelle et le worker |
| `gateway-llm-key` | `k8s/secrets.sh` (clé maître, temporaire), puis `k8s/secrets.sh --cle-llm` | Clé virtuelle `INTAKE_PROD`, utilisée par la passerelle **et** le worker |
| `ghcr-pull` | `GHCR_USER=… GHCR_TOKEN=… k8s/secrets.sh` | Jeton GHCR en lecture seule (`read:packages`) |
| `litellm-db`, `intake-db` | `k8s/secrets.sh`, une fois | Mots de passe des bases |

Le worker peut passer par LiteLLM (`LLM_API_BASE`) avec la clé de la passerelle (`worker.viaProxy: true`) : il faut pour cela une image du worker publiée après `sha-244294f`. Tant qu'elle n'existe pas, il garde sa clé OpenAI (`worker-env`).

En local, `INTERNAL_TOKEN=$(openssl rand -hex 32) docker compose up` démarre tout, avec une vraie base pour les dossiers (`intake-db`).

## Limites connues

- Le déploiement est volontairement manuel ; il n'y a pas de déploiement automatique après la CI. Le workflow refuse toute étiquette qui n'a pas la forme `sha-<commit>`.
- LiteLLM est épinglé par digest (`main-v1.83.14-stable`) : une mise à jour se fait en changeant la version et le digest ensemble, dans `chart/values.yaml`, `k8s/20-litellm.yaml`, `compose.yaml` et `terraform/variables.tf`.
- Les manifestes de `k8s/` (hors `secrets.sh`, `deploy-rbac.yaml` et les émetteurs de certificats) précèdent le chart : c'est le chart qui fait foi.
- Azure : la base Postgres accepte les connexions de tous les services Azure (règle 0.0.0.0, TLS et mot de passe de 32 caractères), et les deux bases partagent le compte administrateur. La version de production passe par un réseau virtuel et un rôle par base (voir `terraform/README.md`).
- Azure : une seule identité lit tous les secrets de Key Vault, et l'état Terraform est local. À séparer et à déplacer dans un compte de stockage avant un usage réel.
- Sécurité du cluster : NetworkPolicies (seul Traefik joint la passerelle ; LiteLLM, le worker et Postgres ne sont joignables que par les pods qui en ont besoin), passerelle et worker en non-root sans privilèges, Pod Security « baseline » imposé sur le namespace. LiteLLM et Postgres tournent encore en root (images officielles) : pas de « restricted » imposé.
- Traefik : l'Ingress n'écoute que sur `websecure` (HTTPS). Rediriger aussi le port 80 vers 443 se règle sur Traefik (k3s : `HelmChartConfig` de traefik, `ports.web.redirections.entryPoint.to=websecure`), hors de ce chart.
- Le worker (`summary-worker`) n'a pas encore d'image publiée depuis ses derniers correctifs : son dépôt doit recevoir le droit d'écriture sur le paquet GHCR (Package settings → Manage Actions access). Le chart reste sur `0.1.1` en attendant ; le workflow `deploy` accepte une étiquette `worker_tag`.
