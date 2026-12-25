#!/usr/bin/env bash
# Starts the portal on http://localhost:8081 using the secret written by
# scripts/setup-portal-realm.sh. AWS credentials come from the normal AWS CLI
# chain (AWS_PROFILE, env vars, ~/.aws).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
[[ -f .env ]] || { echo "Missing .env — run ./scripts/setup-portal-realm.sh first." >&2; exit 1; }
set -a; source .env; set +a
exec mvn -q spring-boot:run
