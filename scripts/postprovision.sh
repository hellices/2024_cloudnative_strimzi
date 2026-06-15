#!/usr/bin/env bash
# Runs after Bicep provision completes.  Does the imperative wiring that
# Bicep can't express:
#   1. Fetch kubeconfig for the new AKS cluster.
#   2. Create PG roles (oddadmin, sourceadmin) + sample `products` table
#      in the source DB.  CREATE ROLE / CREATE DATABASE are not in Bicep
#      scope, so we run them via psql with the admin password.
#   3. Create the kafka + kafka-manager namespaces and the four secrets
#      the helm charts / Strimzi CRDs expect.
#
# Helm chart installs are NOT done here — that's manual per the README.
set -euo pipefail

# All variables below are populated by azd from Bicep outputs + preprovision env.
: "${AZURE_RESOURCE_GROUP:?missing — run via azd}"
: "${AZ_ACR_NAME:?missing}"
: "${AZ_ACR_LOGIN_SERVER:?missing}"
: "${AZ_AKS_NAME:?missing}"
: "${AZ_PG_SERVER_NAME:?missing}"
: "${AZ_PG_FQDN:?missing}"
: "${AZ_PG_ADMIN_USER:?missing}"
: "${AZ_PG_ADMIN_PASSWORD:?missing}"
: "${AZ_PG_SOURCE_PASSWORD:?missing}"
: "${AZ_PG_ODD_PASSWORD:?missing}"

AZ_PG_ODD_USER="${AZ_PG_ODD_USER:-oddadmin}"
AZ_PG_SOURCE_USER="${AZ_PG_SOURCE_USER:-sourceadmin}"

require() { command -v "$1" >/dev/null 2>&1 || { echo "Missing CLI: $1" >&2; exit 1; }; }
require az
require kubectl
# psql is NOT required: we run it inside an ephemeral postgres:16 pod via
# `kubectl run --rm -i` so the only client-side dependencies are az + kubectl.

log() { printf '\n>> %s\n' "$*"; }

# Run a SQL script against Azure PG from inside a one-shot postgres:16 pod.
# Reads SQL from stdin, exits non-zero on the first SQL error.
run_pg_sql() {
  local db="$1" user="$2" pw="$3" pghost="$4"
  local pod="pg-bootstrap-$RANDOM-$RANDOM"
  kubectl run "$pod" \
    --rm -i --restart=Never --image=postgres:16 \
    --env="PGPASSWORD=${pw}" \
    --command -- \
    psql "host=${pghost} port=5432 dbname=${db} user=${user} sslmode=require" \
    -v ON_ERROR_STOP=1
}

# --------------------------------------------------------------------------
log "Fetching kubeconfig for ${AZ_AKS_NAME}"
az aks get-credentials -g "${AZURE_RESOURCE_GROUP}" -n "${AZ_AKS_NAME}" --overwrite-existing

# --------------------------------------------------------------------------
# Bicep sets wal_level=LOGICAL but PG Flexible Server doesn't auto-restart for
# static (non-dynamic) parameters. Without a restart the connector fails with
# "logical decoding requires wal_level >= logical".
log "Ensuring PG wal_level=LOGICAL is active (restart if pending)"
PG_PENDING=$(az postgres flexible-server parameter show \
  -g "${AZURE_RESOURCE_GROUP}" -s "${AZ_PG_SERVER_NAME}" \
  --name wal_level --query isConfigPendingRestart -o tsv 2>/dev/null || echo false)
if [ "${PG_PENDING}" = "true" ]; then
  log "wal_level change pending — restarting ${AZ_PG_SERVER_NAME} (~60s)"
  az postgres flexible-server restart -g "${AZURE_RESOURCE_GROUP}" -n "${AZ_PG_SERVER_NAME}" -o none
fi

# Ensure intarray is on the azure.extensions allow-list (ODD Platform Flyway
# V0_0_67 runs CREATE EXTENSION intarray). Dynamic param — no restart needed.
PG_EXT=$(az postgres flexible-server parameter show \
  -g "${AZURE_RESOURCE_GROUP}" -s "${AZ_PG_SERVER_NAME}" \
  --name azure.extensions --query value -o tsv 2>/dev/null || echo "")
if ! echo ",${PG_EXT}," | grep -qi ',INTARRAY,'; then
  log "Adding INTARRAY to azure.extensions allow-list"
  PG_EXT_NEW="${PG_EXT:+${PG_EXT},}INTARRAY"
  az postgres flexible-server parameter set \
    -g "${AZURE_RESOURCE_GROUP}" -s "${AZ_PG_SERVER_NAME}" \
    --name azure.extensions --value "${PG_EXT_NEW}" -o none
fi

# --------------------------------------------------------------------------
log "Creating PG roles + sample products table (via in-cluster postgres:16 pod)"

run_pg_sql odd-platform "${AZ_PG_ADMIN_USER}" "${AZ_PG_ADMIN_PASSWORD}" "${AZ_PG_FQDN}" <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='${AZ_PG_ODD_USER}') THEN
    CREATE ROLE "${AZ_PG_ODD_USER}" WITH LOGIN PASSWORD '${AZ_PG_ODD_PASSWORD}';
  END IF;
END \$\$;
GRANT ALL PRIVILEGES ON DATABASE "odd-platform" TO "${AZ_PG_ODD_USER}";
GRANT ALL ON SCHEMA public TO "${AZ_PG_ODD_USER}";
SQL

run_pg_sql source "${AZ_PG_ADMIN_USER}" "${AZ_PG_ADMIN_PASSWORD}" "${AZ_PG_FQDN}" <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='${AZ_PG_SOURCE_USER}') THEN
    CREATE ROLE "${AZ_PG_SOURCE_USER}" WITH LOGIN REPLICATION PASSWORD '${AZ_PG_SOURCE_PASSWORD}';
  END IF;
END \$\$;
GRANT ALL PRIVILEGES ON DATABASE "source" TO "${AZ_PG_SOURCE_USER}";
GRANT ALL ON SCHEMA public TO "${AZ_PG_SOURCE_USER}";
ALTER SCHEMA public OWNER TO "${AZ_PG_SOURCE_USER}";

CREATE TABLE IF NOT EXISTS products (
  id   bigint PRIMARY KEY,
  name text,
  sku  text
);
-- Debezium's CREATE PUBLICATION ... FOR TABLE requires the publishing role to
-- own every published table. The CREATE TABLE above runs as the admin user, so
-- we re-own the table to sourceadmin.
ALTER TABLE products OWNER TO "${AZ_PG_SOURCE_USER}";
INSERT INTO products(id, name, sku)
SELECT gs, '테스트 제품 ' || gs, md5(random()::text)
FROM generate_series(1, 1000) gs
ON CONFLICT (id) DO NOTHING;
SQL

# --------------------------------------------------------------------------
log "Creating Kubernetes namespaces (kafka, kafka-manager)"
for ns in kafka kafka-manager; do
  kubectl create namespace "${ns}" --dry-run=client -o yaml | kubectl apply -f -
done

log "Creating ACR push secret in namespace kafka (Strimzi Build push target)"
ACR_USER=$(az acr credential show -g "${AZURE_RESOURCE_GROUP}" -n "${AZ_ACR_NAME}" --query username -o tsv)
ACR_PASS=$(az acr credential show -g "${AZURE_RESOURCE_GROUP}" -n "${AZ_ACR_NAME}" --query 'passwords[0].value' -o tsv)
kubectl -n kafka delete secret acr-push-secret --ignore-not-found
kubectl -n kafka create secret docker-registry acr-push-secret \
  --docker-server="${AZ_ACR_LOGIN_SERVER}" \
  --docker-username="${ACR_USER}" \
  --docker-password="${ACR_PASS}"

log "Creating CDC source PG credential secret (pg-source-creds) in namespace kafka"
kubectl -n kafka delete secret pg-source-creds --ignore-not-found
kubectl -n kafka create secret generic pg-source-creds \
  --from-literal=password="${AZ_PG_SOURCE_PASSWORD}"

log "Creating ODD Platform DB secret (demo-secret) in namespace kafka-manager"
kubectl -n kafka-manager delete secret demo-secret --ignore-not-found
kubectl -n kafka-manager create secret generic demo-secret \
  --from-literal=SPRING_DATASOURCE_PASSWORD="${AZ_PG_ODD_PASSWORD}"

log "Creating ODD Collector source-PG secret (odd-collector-secrets) in namespace kafka-manager"
kubectl -n kafka-manager delete secret odd-collector-secrets --ignore-not-found
kubectl -n kafka-manager create secret generic odd-collector-secrets \
  --from-literal=SOURCE_PG_PASSWORD="${AZ_PG_SOURCE_PASSWORD}"

# --------------------------------------------------------------------------
cat <<EOF

================================================================
Azure infra ready. Next: install the stack.

  ./scripts/install.sh                  # full stack (Strimzi + helm + connector)
  ./scripts/install.sh strimzi          # Strimzi operator only

ACR / PG FQDN are read automatically from \`azd env get-values\`.
================================================================
EOF
