#!/usr/bin/env bash
# Install the full Strimzi stack on the AKS cluster provisioned by `azd up`.
#
# Steps (each is also runnable in isolation as a positional argument):
#   strimzi    - Install the Strimzi 1.0.0 Cluster Operator into ns kafka
#   kafka      - strimzi + apply Kafka cluster CR, wait Ready
#   connect    - Apply KafkaConnect Build CR (ACR push), wait Ready
#   helm       - helm install: odd-platform, apicurio-registry, kafka-ui
#   connector  - Apply Avro+Apicurio Debezium PG source connector
#                (set CONNECTOR_FLAVOR=json for the legacy JsonConverter variant)
#   collector  - Provision ODD Collector token via ODD Platform REST API and
#                install the odd-collector helm chart with PG datasource.
#   kuiodd     - Issue an ODD push token for kafka-ui and restart it so it
#                exports Kafka topics + Kafka Connect connectors to ODD.
#   all        - Run all of the above in order (default)
#
# Required variables (auto-loaded from `azd env get-values` if available):
#   AZ_ACR_NAME            ACR name (e.g. acrabcd1234)
#   AZ_PG_FQDN             PG flexible-server FQDN
#   AZ_PG_ODD_USER         ODD Platform DB user (default: oddadmin)
#   AZ_PG_ODD_PASSWORD     ODD Platform DB password (only required for `helm`/`all`)
#   AZ_PG_SOURCE_USER      PG source DB user (default: sourceadmin)
#   AZ_PG_SOURCE_PASSWORD  PG source DB password (only required for `collector`/`all`)

set -euo pipefail

STEP="${1:-all}"
NS_KAFKA="${NS_KAFKA:-kafka}"
NS_MGR="${NS_MGR:-kafka-manager}"
# strimzi.io/install/ only hosts `latest`; older versions must come from the
# GitHub release tarball. Override STRIMZI_INSTALL_URL to pin a specific version.
STRIMZI_VERSION="${STRIMZI_VERSION:-latest}"
STRIMZI_INSTALL_URL="${STRIMZI_INSTALL_URL:-https://strimzi.io/install/${STRIMZI_VERSION}?namespace=${NS_KAFKA}}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-600s}"

log() { printf '\n\033[1;34m>>\033[0m %s\n' "$*"; }

require() {
  command -v "$1" >/dev/null 2>&1 || { echo "Missing CLI: $1" >&2; exit 1; }
}
require kubectl
require helm

# --- Load variables from azd env if a value isn't already exported ---------
load_from_azd() {
  command -v azd >/dev/null 2>&1 || return 0
  # `azd env get-values` prints KEY="value" lines; only export keys we don't
  # already have so explicit env vars take precedence.
  while IFS='=' read -r key val; do
    [ -z "${key}" ] && continue
    case "${key}" in \#*) continue;; esac
    # strip outer double quotes
    val="${val%\"}"; val="${val#\"}"
    if [ -z "$(eval echo "\${${key}:-}")" ]; then
      export "${key}=${val}"
    fi
  done < <(azd env get-values 2>/dev/null || true)
}
load_from_azd

# --- Step implementations --------------------------------------------------

install_strimzi() {
  log "Creating namespace ${NS_KAFKA}"
  kubectl create namespace "${NS_KAFKA}" --dry-run=client -o yaml | kubectl apply -f -

  log "Installing Strimzi ${STRIMZI_VERSION} into ${NS_KAFKA}"
  # `kubectl apply` (vs create) makes the step idempotent.
  kubectl apply -f "${STRIMZI_INSTALL_URL}" -n "${NS_KAFKA}"

  log "Waiting for Cluster Operator to become Ready"
  kubectl -n "${NS_KAFKA}" rollout status deploy/strimzi-cluster-operator --timeout=180s
}

deploy_kafka() {
  log "Applying Kafka cluster CR"
  kubectl apply -f ./crds/kafka/kafka.yaml -n "${NS_KAFKA}"

  log "Waiting for Kafka cluster to be Ready (up to ${WAIT_TIMEOUT})"
  kubectl wait kafka/my-cluster -n "${NS_KAFKA}" --for=condition=Ready --timeout="${WAIT_TIMEOUT}"
}

deploy_connect() {
  : "${AZ_ACR_NAME:?Set AZ_ACR_NAME (or run azd up first)}"
  local image_tag="${KAFKA_CONNECT_IMAGE_TAG:-2.0}"
  local image_ref="${AZ_ACR_NAME}.azurecr.io/kafka-connect:${image_tag}"

  log "Building Connect image with az acr build → ${image_ref}"
  # Build with ACR Tasks instead of Strimzi's in-cluster Build. The Buildah
  # container Strimzi runs cannot apply overlay layers under AKS's default
  # pod security context, so we build out-of-cluster.
  require az
  : "${AZURE_RESOURCE_GROUP:?Set AZURE_RESOURCE_GROUP (or run azd up first)}"
  # `-g` is required because user-level `az config defaults.group` would
  # otherwise resolve to the wrong subscription RG.
  az acr build \
    -g "${AZURE_RESOURCE_GROUP}" \
    --registry "${AZ_ACR_NAME}" \
    --image "kafka-connect:${image_tag}" \
    --file ./crds/kafka/Dockerfile.connect \
    ./crds/kafka

  log "Applying KafkaConnect CR (image=${image_ref})"
  sed "s|REPLACE_ACR|${AZ_ACR_NAME}|g" ./crds/kafka/kafka-connect-build.yaml \
    | kubectl apply -n "${NS_KAFKA}" -f -

  log "Waiting for Connect pod to be Ready"
  kubectl wait kafkaconnect/my-connect-cluster -n "${NS_KAFKA}" \
    --for=condition=Ready --timeout="${WAIT_TIMEOUT}"
}

install_helm() {
  : "${AZ_PG_FQDN:?Set AZ_PG_FQDN (or run azd up first)}"
  : "${AZ_PG_ODD_PASSWORD:?Set AZ_PG_ODD_PASSWORD (or run azd up first)}"
  local odd_user="${AZ_PG_ODD_USER:-oddadmin}"

  log "Creating namespace ${NS_MGR}"
  kubectl create namespace "${NS_MGR}" --dry-run=client -o yaml | kubectl apply -f -

  log "helm repo update (idempotent)"
  helm repo add opendatadiscovery https://opendatadiscovery.github.io/charts >/dev/null 2>&1 || true
  helm repo add kafbat-ui         https://kafbat.github.io/helm-charts        >/dev/null 2>&1 || true
  helm repo update >/dev/null

  log "Installing ODD Platform (PG=${AZ_PG_FQDN})"
  helm upgrade -i odd-platform ./helm/odd-platform \
    -f ./helm/odd-platform/values.yaml \
    --set "config.yaml.spring.datasource.url=jdbc:postgresql://${AZ_PG_FQDN}:5432/odd-platform?sslmode=require" \
    --set "config.yaml.spring.datasource.username=${odd_user}" \
    --set "config.yaml.spring.datasource.password=${AZ_PG_ODD_PASSWORD}" \
    -n "${NS_MGR}"

  log "Installing Apicurio Registry"
  helm upgrade -i apicurio ./helm/apicurio-registry \
    -f ./helm/apicurio-registry/values.yaml \
    -n "${NS_MGR}"

  log "Installing Kafka UI (kafbat)"
  # The chart maps a Secret key to the ODD_TOKEN env var (see values.yaml
  # envs.secretMappings). The Secret must exist when the pod starts, or the
  # container fails with CreateContainerConfigError. The `kuiodd` step later
  # overwrites this placeholder with a real ODD-issued token and restarts the
  # pod, at which point kafka-ui begins pushing topics + connectors to ODD.
  kubectl -n "${NS_MGR}" get secret kafka-ui-odd-token >/dev/null 2>&1 || \
    kubectl -n "${NS_MGR}" create secret generic kafka-ui-odd-token \
      --from-literal=token=""
  helm upgrade -i kafka-ui ./helm/kafka-ui \
    -f ./helm/kafka-ui/values.yaml \
    -n "${NS_MGR}"
}

deploy_connector() {
  : "${AZ_PG_FQDN:?Set AZ_PG_FQDN (or run azd up first)}"

  local flavor="${CONNECTOR_FLAVOR:-avro}"
  local src_yaml name
  case "${flavor}" in
    avro)
      src_yaml=./crds/kafka/pg-source-connector.yaml
      name=pg-source-connector ;;
    json)
      src_yaml=./crds/kafka/pg-source-json-connector.yaml
      name=pg-source-json-connector ;;
    *) echo "CONNECTOR_FLAVOR must be avro|json (got ${flavor})" >&2; exit 1 ;;
  esac

  # Avro variant relies on Apicurio Registry being reachable, so make sure the
  # other variant is removed when we switch flavors; otherwise two connectors
  # would race on the same replication slot.
  if [ "${flavor}" = "avro" ]; then
    kubectl -n "${NS_KAFKA}" delete kafkaconnector pg-source-json-connector --ignore-not-found >/dev/null
  else
    kubectl -n "${NS_KAFKA}" delete kafkaconnector pg-source-connector --ignore-not-found >/dev/null
  fi

  log "Applying ${name} (flavor=${flavor}, PG=${AZ_PG_FQDN})"
  sed "s|REPLACE_ME.postgres.database.azure.com|${AZ_PG_FQDN}|g" "${src_yaml}" \
    | kubectl apply -n "${NS_KAFKA}" -f -

  log "Connector applied. Inspect with:"
  echo "  kubectl get kafkaconnector -n ${NS_KAFKA}"
  echo "  kubectl describe kafkaconnector ${name} -n ${NS_KAFKA}"
}

# --- ODD helpers -----------------------------------------------------------

_odd_url() {
  log "Locating ODD Platform service" >&2
  local odd_host
  odd_host=$(kubectl -n "${NS_MGR}" get svc odd-platform \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  if [ -z "${odd_host}" ]; then
    log "odd-platform LoadBalancer has no external IP yet; waiting up to 120s" >&2
    for _ in $(seq 1 24); do
      sleep 5
      odd_host=$(kubectl -n "${NS_MGR}" get svc odd-platform \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
      [ -n "${odd_host}" ] && break
    done
  fi
  : "${odd_host:?odd-platform LoadBalancer IP not assigned}"
  printf 'http://%s' "${odd_host}"
}

# _ensure_odd_token <collector_name> <secret_name> <description> <odd_url>
# Prints the token on stdout. Reuses an existing Secret if present, otherwise
# creates the collector in ODD and stores the freshly issued token in a Secret.
_ensure_odd_token() {
  local collector_name="$1"
  local token_secret="$2"
  local description="$3"
  local odd_url="$4"

  log "Reusing token from secret ${token_secret} if present" >&2
  local token
  token=$(kubectl -n "${NS_MGR}" get secret "${token_secret}" \
    -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || true)

  # Fallback: legacy odd-collector helm release stored the token in the
  # ConfigMap directly rather than in a Secret. Recover it so we don't have
  # to recreate a collector that already has datasources attached.
  if [ -z "${token}" ] && [ "${collector_name}" = "strimzi-collector" ]; then
    token=$(kubectl -n "${NS_MGR}" get cm odd-collector \
      -o jsonpath='{.data.config\.yaml}' 2>/dev/null \
      | grep -oE 'token: "[^"]+"' \
      | head -n1 | sed 's/token: "//; s/"$//' || true)
    if [ -n "${token}" ]; then
      log "Recovered token from existing odd-collector ConfigMap" >&2
      kubectl -n "${NS_MGR}" create secret generic "${token_secret}" \
        --from-literal=token="${token}" \
        --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    fi
  fi

  local existing_id
  existing_id=$(curl -sS "${odd_url}/api/collectors?page=1&size=100" \
    | python3 -c "import sys,json;d=json.load(sys.stdin);print(next((c['id'] for c in d.get('items',[]) if c.get('name')=='${collector_name}'),''))")

  if [ -n "${existing_id}" ] && [ -z "${token}" ]; then
    log "Collector '${collector_name}' (id=${existing_id}) exists but token cannot be recovered; trying DELETE" >&2
    local del_code
    del_code=$(curl -sS -o /tmp/odd-del.json -w '%{http_code}' \
      -X DELETE "${odd_url}/api/collectors/${existing_id}")
    if [ "${del_code}" != "200" ] && [ "${del_code}" != "204" ]; then
      echo "DELETE collector returned HTTP ${del_code}:" >&2
      cat /tmp/odd-del.json >&2; echo >&2
      cat >&2 <<MSG

ODD refuses to delete a collector with associated data sources. Two ways out:
  1) Remove the related datasource(s) from the ODD UI, then re-run this step.
  2) Save the original collector token into the secret manually:
       kubectl -n ${NS_MGR} create secret generic ${token_secret} \\
         --from-literal=token=<original token> --dry-run=client -o yaml \\
         | kubectl apply -f -
     then re-run.
MSG
      return 1
    fi
    existing_id=""
  fi

  if [ -z "${existing_id}" ]; then
    log "Creating ODD collector '${collector_name}'" >&2
    local create_resp
    create_resp=$(curl -sS -X POST "${odd_url}/api/collectors" \
      -H 'Content-Type: application/json' \
      -d "{\"name\":\"${collector_name}\",\"description\":\"${description}\"}")
    token=$(printf '%s' "${create_resp}" \
      | python3 -c "import sys,json;d=json.load(sys.stdin);print(d.get('token',{}).get('value','') or '')")
    if [ -z "${token}" ]; then
      echo "Failed to create ODD collector '${collector_name}'. API response:" >&2
      echo "${create_resp}" >&2
      return 1
    fi
    kubectl -n "${NS_MGR}" create secret generic "${token_secret}" \
      --from-literal=token="${token}" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  fi
  printf '%s' "${token}"
}

# --- Step implementations (collectors) -------------------------------------

deploy_odd_collector() {
  : "${AZ_PG_FQDN:?Set AZ_PG_FQDN (or run azd up first)}"
  : "${AZ_PG_SOURCE_PASSWORD:?Set AZ_PG_SOURCE_PASSWORD (or run azd up first)}"
  local src_user="${AZ_PG_SOURCE_USER:-sourceadmin}"

  require curl
  local odd_url
  odd_url=$(_odd_url)
  log "ODD Platform at ${odd_url}"

  local token
  token=$(_ensure_odd_token "strimzi-collector" "odd-collector-token" \
    "Strimzi stack PG datasource" "${odd_url}" || true)
  : "${token:?Failed to obtain ODD collector token}"

  log "Rendering odd-collector override (PG=${AZ_PG_FQDN})"
  local tmp_values
  tmp_values=$(mktemp)
  # Kafka adapter (v0.1.72 image) is intentionally omitted: it crashes on init
  # under pydantic 2.x because the bundled oddrn_generator requires topics/
  # columns paths at construction time. Kafka topics + Kafka Connect connectors
  # reach ODD through the kafka-ui push-integration instead (see deploy_kafka_ui_odd).
  cat > "${tmp_values}" <<EOF
collectorConfig: |
  default_pulling_interval: 30
  token: "${token}"
  platform_host_url: "http://odd-platform.${NS_MGR}"
  plugins:
    - type: postgresql
      name: source-pg
      host: "${AZ_PG_FQDN}"
      port: 5432
      database: "source"
      user: "${src_user}"
      password: !ENV \${SOURCE_PG_PASSWORD}
EOF

  log "Installing odd-collector"
  helm upgrade -i odd-collector ./helm/odd-collector \
    -f "${tmp_values}" \
    --set "passwordSecretsEnvs.SOURCE_PG_PASSWORD=${AZ_PG_SOURCE_PASSWORD}" \
    -n "${NS_MGR}"
  rm -f "${tmp_values}"

  log "Waiting for odd-collector pod to be Ready"
  kubectl -n "${NS_MGR}" rollout status deploy/odd-collector --timeout=180s
}

deploy_kafka_ui_odd() {
  require curl
  local odd_url
  odd_url=$(_odd_url)
  log "ODD Platform at ${odd_url}"

  local token
  token=$(_ensure_odd_token "kafka-ui-pusher" "kafka-ui-odd-token" \
    "kafka-ui ODD push exporter" "${odd_url}" || true)
  : "${token:?Failed to obtain kafka-ui ODD token}"

  log "Restarting kafka-ui to pick up ODD_TOKEN"
  kubectl -n "${NS_MGR}" rollout restart deploy/kafka-ui
  kubectl -n "${NS_MGR}" rollout status  deploy/kafka-ui --timeout=180s
}

# --- Dispatch --------------------------------------------------------------
case "${STEP}" in
  strimzi)   install_strimzi ;;
  kafka)     install_strimzi; deploy_kafka ;;
  connect)   deploy_connect ;;
  helm)      install_helm ;;
  connector) deploy_connector ;;
  collector) deploy_odd_collector ;;
  kuiodd)    deploy_kafka_ui_odd ;;
  all)
    install_strimzi
    deploy_kafka
    deploy_connect
    install_helm
    deploy_connector
    deploy_odd_collector
    deploy_kafka_ui_odd
    ;;
  -h|--help|help)
    sed -n '2,24p' "$0" | sed 's/^# *//'
    exit 0
    ;;
  *)
    echo "Unknown step: ${STEP}" >&2
    echo "Usage: $0 [strimzi|kafka|connect|helm|connector|collector|kuiodd|all]" >&2
    exit 1
    ;;
esac

log "Done: ${STEP}"
