# Kubernetes에서 Kafka 활용하기 (2026 modernized · Azure)

> 본 저장소는 **Cloud Native Korea Community Day 2024** 시연용으로 만들어졌고,
> 2026년 6월 기준 최신 컴포넌트로 업데이트되었습니다.
> 이 브랜치(`2026-azure`)는 **AKS + Azure Database for PostgreSQL Flexible Server**
> 기준으로 모든 매니페스트를 구성합니다. 로컬/온프레미스 K8s + in-cluster PG로 가고 싶다면
> `main` 브랜치를 사용하세요.
> 핵심 변경점은 [What's new in this revision](#whats-new-in-this-revision) 절을 먼저 읽어주세요.

## Table of Contents

- [Overview](#overview)
- [What's new in this revision](#whats-new-in-this-revision)
- [Component versions](#component-versions)
- [Prerequisites (Azure)](#prerequisites-azure)
- [스택 설치 (Strimzi + Kafka + Connect + helm 차트 + Debezium)](#스택-설치-strimzi--kafka--connect--helm-차트--debezium)
  - [Manual (kubectl + helm + curl)](#manual-kubectl--helm--curl)
- [컴포넌트 상세](#컴포넌트-상세)
  - [Azure Database for PostgreSQL](#azure-database-for-postgresql)
  - [ODD Platform](#odd-platform)
  - [Apicurio Registry](#apicurio-registry)
  - [Kafka UI (kafbat-ui)](#kafka-ui-kafbat-ui)
  - [kafka-ui ↔ ODD Platform 푸시 통합](#kafka-ui--odd-platform-푸시-통합)
- [모니터링 도구 설치](#모니터링-도구-설치)
- [CDC 예제](#cdc-예제)
  - [소스 PostgreSQL](#소스-postgresql)
  - [KafkaConnector 적용](#kafkaconnector-적용)
  - [ODD Collector (자동)](#odd-collector-자동)
- [삭제](#삭제)
- [Troubleshooting](#troubleshooting)

## Overview

이 데모는 다음을 보여줍니다.

- Strimzi operator + KRaft 기반 Kafka 클러스터 (ZooKeeper 없음)
- Debezium PostgreSQL 커넥터 + Apicurio Avro 컨버터가 포함된 Kafka Connect 이미지 — `az acr build`로 ACR에 빌드/푸시
- Apicurio Registry 3.x 스키마 레지스트리 (kafkasql 저장)
- kafbat Kafka UI를 통한 토픽/커넥터 가시화
- ODD Platform을 이용한 데이터 디스커버리/리니지
- Prometheus + Grafana 연동을 위한 JMX Exporter / Kafka Exporter 매트릭

![Overview — 사용자 / Azure / AKS / 두 네임스페이스](static/diagrams/00-overview.png)

> 세부 다이어그램 5장은 아래 각 절에 inlining 되어 있고 원본은 [`static/diagrams/`](static/diagrams/) 에 동일한 이름으로 들어 있습니다.
> 원본 2024 다이어그램은 [`static/strimzi.jpg`](static/strimzi.jpg).

## What's new in this revision

<details>
<summary><b>변경 사항 비교 표 — 펼치기</b></summary>

| 영역 | 이전 (2024) | 현재 (2026, Azure 브랜치) |
| --- | --- | --- |
| Kubernetes | 로컬/온프레미스 K8s | **AKS (Azure Kubernetes Service)** |
| 컨테이너 레지스트리 | Docker Hub (`hellices/kafka-connect:2.0`) | **Azure Container Registry** + AKS kubelet `AcrPull` 역할 부여. Connect 이미지는 `az acr build`로 빌드/푸시 (Strimzi의 in-cluster Build는 AKS 노드 보안 컨텍스트에서 overlay 마운트 권한이 없어 실패함) |
| PostgreSQL | in-cluster Bitnami chart | **Azure Database for PostgreSQL Flexible Server** (wal_level=LOGICAL) |
| 인프라 부트스트랩 | 수동 helm/kubectl | **azd 기반 Bicep** ([`infra/main.bicep`](infra/main.bicep) + [`scripts/pre|postprovision.{sh,ps1}`](scripts/)) — `azd up` 한 번으로 RG/AKS/ACR/PG/네임스페이스/Secret까지. macOS/Linux/Windows 모두 지원. |
| 스택 설치 | 수동 helm/kubectl | [`scripts/install.{sh,ps1}`](scripts/install.sh) — Strimzi + Kafka + Connect + helm 차트 + Debezium 커넥터를 순서대로. azd env에서 ACR/PG FQDN 자동 주입. |
| Kafka 클러스터 | ZooKeeper 기반, `apiVersion: kafka.strimzi.io/v1beta2` | **KRaft + KafkaNodePool**, `apiVersion: kafka.strimzi.io/v1` (Strimzi 1.0.0에서 ZooKeeper 모드 제거됨) |
| Apicurio Registry 설치 | OLM operator + `ApicurioRegistry` CR | Helm chart로 단독 배포. **3.x는 API/UI 이미지가 분리**되므로 차트가 둘을 모두 시작하고 단일 LB(nginx proxy)로 앞단을 통합함 (same-origin, CORS 불필요) |
| Apicurio REST 경로 | `/apis/registry/v2` | `/apis/registry/v3` (Confluent-compat는 여전히 `/apis/ccompat/v7`) |
| Debezium Postgres | 2.7.3.Final | 3.5.2.Final (`database.sslmode: require` for Azure PG) |
| Apicurio Connect Converter | 2.0.2.Final | 3.3.0 |
| Kafka UI | kafbat/kafka-ui:v1.0.0 (chart 1.4.2) | kafbat/kafka-ui:v1.5.0 (chart 1.6.4) |
| ODD Platform | `hellices/odd-platform:0.0.1-snapshot` (개인 fork) | upstream `opendatadiscovery/odd-platform:0.27.13` |
| ODD Collector | latest 태그 / 별도 archived 저장소 | **0.1.72** — 2023-11-06부로 단독 저장소들이 [`opendatadiscovery/odd-collectors`](https://github.com/opendatadiscovery/odd-collectors) 모노레포로 통합됨. generic/aws/azure/gcp 변종 모두 동일 차트로 배포 가능. |

</details>

## Component versions

<details>
<summary><b>전체 컴포넌트 버전 표 — 펼치기</b></summary>

| 컴포넌트 | 버전 | 비고 |
| --- | --- | --- |
| AKS Kubernetes | 1.30+ | `az aks create` 기본값 사용. node SKU `Standard_D4ds_v5` x 3 (총 12 vCPU / 48GB) |
| Azure Database for PostgreSQL | Flexible Server, PG 16, **Burstable** `Standard_B2s` | wal_level=LOGICAL 필수 (Debezium pgoutput) |
| Azure Container Registry | Basic SKU | admin user 활성화 (`az acr build` 인증용) |
| Strimzi Cluster Operator | **1.0.0** | KRaft 전용, `kafka.strimzi.io/v1` |
| Apache Kafka (브로커) | **4.2.0** | metadataVersion `4.2-IV0` |
| Debezium Postgres Connector | **3.5.2.Final** | Java 17+, PG 14–18, Azure PG는 sslmode=require |
| Apicurio Registry | **3.3.0** | `quay.io/apicurio/apicurio-registry:3.3.0` (API) + `quay.io/apicurio/apicurio-registry-ui:3.3.0` (UI) — 3.x부터 이미지 분리 |
| Apicurio Connect Converter | **3.3.0** | distro-connect-converter |
| kafbat Kafka UI | **v1.5.0** (chart 1.6.4) | |
| ODD Platform | **0.27.13** | `ghcr.io/opendatadiscovery/odd-platform:0.27.13` |
| ODD Collector (generic) | **0.1.72** | `ghcr.io/opendatadiscovery/odd-collector:0.1.72`. Azure 변종 0.1.7은 [`helm/odd-collector/values-azure.yaml`](helm/odd-collector/values-azure.yaml) 참고 |

</details>

## Prerequisites (Azure)

로컬에 설치되어야 하는 CLI (macOS / Linux / Windows 모두 동일):

- [`az`](https://learn.microsoft.com/cli/azure/install-azure-cli) (2.60+)
- [`azd`](https://learn.microsoft.com/azure/developer/azure-developer-cli/install-azd) (1.10+)
- [`kubectl`](https://kubernetes.io/docs/tasks/tools/), [`helm`](https://helm.sh/docs/intro/install/) v3+

> `psql` 은 로컬에 설치할 필요 없습니다 — postprovision hook 이 AKS 안에서 `kubectl run --rm -i --image=postgres:16` 으로 일회용 파드를 띄워 PG 롤/샘플 테이블을 생성합니다.

Azure CLI 로그인:

```bash
az login
az account set --subscription "<YOUR_SUBSCRIPTION_ID>"
azd auth login
```

### 원샷 인프라 부트스트랩 (`azd up`)

![Infrastructure — azd up 결과물 (RG · AKS · ACR · PG)](static/diagrams/01-infrastructure.png)

[`azure.yaml`](azure.yaml) + [`infra/`](infra/) Bicep 템플릿 + [`scripts/`](scripts/) hook 으로 다음이 모두 자동 처리됩니다:

- Resource Group, ACR (Basic, admin enabled), AKS (VirtualMachines 노드풀)
- ACR ↔ AKS `AcrPull` 역할 자동 부여
- Azure Database for PostgreSQL Flexible Server
  - `wal_level=LOGICAL`, `max_replication_slots=10`, `max_wal_senders=10`
  - `azure.extensions=INTARRAY` (ODD Platform Flyway 마이그레이션 요구)
  - 데이터베이스 `odd-platform`, `source` 자동 생성
  - 테스트용 전체 IP 허용 방화벽 규칙 (운영에서는 VNet integration으로 교체)
- PG 롤 (`oddadmin`, `sourceadmin` w/ REPLICATION) + `products` 샘플 테이블 1,000행 (postprovision hook)
- Kubernetes namespace (`kafka`, `kafka-manager`) 및 Secret 4종 (postprovision hook):
  - `kafka/acr-push-secret`, `kafka/pg-source-creds`
  - `kafka-manager/demo-secret`, `kafka-manager/odd-collector-secrets`

```bash
azd init -e strimzi-test            # azd 환경 초기화 (이름 입력)
azd env set AZURE_LOCATION koreacentral
azd up                              # preprovision → bicep → postprovision
```

> PG 비밀번호 3개 (`AZ_PG_ADMIN_PASSWORD`, `AZ_PG_SOURCE_PASSWORD`, `AZ_PG_ODD_PASSWORD`)
> 는 preprovision hook이 자동으로 안전하게 생성해서 `azd env`에 저장합니다.
> 직접 지정하고 싶다면 `azd env set AZ_PG_ADMIN_PASSWORD '...'`로 미리 넣어두세요.

**Windows / macOS / Linux**
- POSIX (`.sh`) hook은 macOS / Linux,
- PowerShell (`.ps1`) hook은 Windows + cross-platform pwsh가 자동 선택됩니다.
- [`azure.yaml`](azure.yaml)의 `hooks` 블록 참고.

## 스택 설치 (Strimzi + Kafka + Connect + helm 차트 + Debezium)

`azd up` 이 끝나면 아래 **Manual** 경로로 step 별 hands-on 실행을 하거나, 펼침형 자동화 스크립트로 한 번에 설치할 수 있습니다. 모든 명령은 `azd env get-value <KEY>` 로 Azure 값을 자동 주입합니다.

<details>
<summary><b>배포 순서와 step 매핑 (전체 step 표 — 펼치기)</b></summary>

스크립트의 `all` 모드와 manual 경로 모두 아래 순서를 따릅니다. 각 step 은 단독 호출도 idempotent 합니다.

| 순서 | step | 동작 |
| --- | --- | --- |
| 1 | `strimzi` | Strimzi Cluster Operator (`STRIMZI_VERSION`, 기본 `latest`) 를 ns `kafka` 에 설치 |
| 2 | `kafka` | `strimzi` + [`crds/kafka/kafka.yaml`](crds/kafka/kafka.yaml) 적용 → Kafka Ready 대기 |
| 3 | `connect` | [`crds/kafka/Dockerfile.connect`](crds/kafka/Dockerfile.connect) 를 `az acr build` 로 빌드 → ACR 푸시 → [`crds/kafka/kafka-connect-build.yaml`](crds/kafka/kafka-connect-build.yaml) 적용 (ACR 자동 치환) → Connect Ready 대기 |
| 4 | `helm` | [`helm/odd-platform`](helm/odd-platform), [`helm/apicurio-registry`](helm/apicurio-registry), [`helm/kafka-ui`](helm/kafka-ui) 차트 설치. kafka-ui 가 의존할 빈 `kafka-ui-odd-token` Secret 도 미리 생성 |
| 5 | `connector` | 기본은 Avro + Apicurio [`crds/kafka/pg-source-connector.yaml`](crds/kafka/pg-source-connector.yaml). `CONNECTOR_FLAVOR=json` 으로 [`pg-source-json-connector.yaml`](crds/kafka/pg-source-json-connector.yaml) 전환 |
| 6 | `collector` | ODD Platform REST 로 `strimzi-collector` 토큰 발급 → [`helm/odd-collector`](helm/odd-collector) 설치 (PG `source-pg` datasource) |
| 7 | `kuiodd` | ODD 에서 `kafka-ui-pusher` 토큰 발급 → `kafka-ui-odd-token` Secret 갱신 → kafka-ui 재시작 (OddExporter 가 Kafka / Connect 메타데이터 push) |
| — | `all` | 위 7개 step 을 순서대로 실행 |

</details>

### Manual (kubectl + helm + curl)

기본 hands-on 경로입니다. 모든 Azure 값은 `azd env get-value <KEY>` 로 가져옵니다.

#### 1) Strimzi Cluster Operator

```bash
kubectl create namespace kafka --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "https://strimzi.io/install/latest?namespace=kafka" -n kafka
kubectl -n kafka rollout status deploy/strimzi-cluster-operator --timeout=180s
```

#### 2) Kafka cluster (KRaft + KafkaNodePool)

```bash
kubectl apply -f ./crds/kafka/kafka.yaml -n kafka
kubectl wait kafka/my-cluster -n kafka --for=condition=Ready --timeout=600s
```

#### 3) Kafka Connect 이미지 (ACR build) + KafkaConnect CR

```bash
ACR=$(azd env get-value AZ_ACR_NAME)
RG=$(azd env get-value AZURE_RESOURCE_GROUP)

az acr build -g "$RG" --registry "$ACR" \
  --image kafka-connect:2.0 \
  --file ./crds/kafka/Dockerfile.connect ./crds/kafka

sed "s|REPLACE_ACR|${ACR}|g" ./crds/kafka/kafka-connect-build.yaml \
  | kubectl apply -n kafka -f -

kubectl wait kafkaconnect/my-connect-cluster -n kafka \
  --for=condition=Ready --timeout=600s
```

#### 4) 관리 도구 helm 차트 (+ kafka-ui placeholder Secret)

```bash
PG_FQDN=$(azd env get-value AZ_PG_FQDN)
ODD_PW=$(azd env get-value AZ_PG_ODD_PASSWORD)

kubectl create namespace kafka-manager --dry-run=client -o yaml | kubectl apply -f -

helm repo add opendatadiscovery https://opendatadiscovery.github.io/charts
helm repo add kafbat-ui         https://kafbat.github.io/helm-charts
helm repo update

helm upgrade -i odd-platform ./helm/odd-platform \
  -f ./helm/odd-platform/values.yaml \
  --set "config.yaml.spring.datasource.url=jdbc:postgresql://${PG_FQDN}:5432/odd-platform?sslmode=require" \
  --set "config.yaml.spring.datasource.username=oddadmin" \
  --set "config.yaml.spring.datasource.password=${ODD_PW}" \
  -n kafka-manager

helm upgrade -i apicurio ./helm/apicurio-registry \
  -f ./helm/apicurio-registry/values.yaml -n kafka-manager

# kafka-ui 의 values.yaml 은 ODD_TOKEN 을 Secret 에서 주입하므로,
# kuiodd step (6번 이후) 전에도 파드가 기동되도록 빈 Secret 을 먼저 만들어 둡니다.
kubectl -n kafka-manager get secret kafka-ui-odd-token >/dev/null 2>&1 \
  || kubectl -n kafka-manager create secret generic kafka-ui-odd-token \
       --from-literal=token=""

helm upgrade -i kafka-ui ./helm/kafka-ui \
  -f ./helm/kafka-ui/values.yaml -n kafka-manager
```

#### 5) Debezium PG → Kafka connector (Avro + Apicurio)

```bash
PG_FQDN=$(azd env get-value AZ_PG_FQDN)

# 다른 flavor 가 살아있으면 같은 replication slot 을 두고 경쟁하므로 제거
kubectl -n kafka delete kafkaconnector pg-source-json-connector --ignore-not-found

sed "s|REPLACE_ME.postgres.database.azure.com|${PG_FQDN}|g" \
  ./crds/kafka/pg-source-connector.yaml \
  | kubectl apply -n kafka -f -

kubectl get kafkaconnector -n kafka
```

> JSON 변종을 쓰고 싶으면 위에서 `pg-source-connector` ↔ `pg-source-json-connector`
> 만 바꿔치기.

#### 6) odd-collector (PG → ODD Platform)

```bash
PG_FQDN=$(azd env get-value AZ_PG_FQDN)
PG_PW=$(azd env get-value AZ_PG_SOURCE_PASSWORD)
ODD_IP=$(kubectl -n kafka-manager get svc odd-platform \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
ODD_URL="http://${ODD_IP}"

# 6-1) ODD UI 에서 토큰을 발급해도 되고, REST API 로 발급해도 됩니다.
#       (UI: Management → Collectors → Add)
TOKEN=$(curl -sS -X POST "${ODD_URL}/api/collectors" \
  -H 'Content-Type: application/json' \
  -d '{"name":"strimzi-collector","description":"Strimzi stack PG datasource"}' \
  | python3 -c 'import sys,json; print(json.load(sys.stdin)["token"]["value"])')

kubectl -n kafka-manager create secret generic odd-collector-token \
  --from-literal=token="${TOKEN}" --dry-run=client -o yaml | kubectl apply -f -

# 6-2) override values 작성 후 helm install
cat > /tmp/odd-collector-override.yaml <<EOF
collectorConfig: |
  default_pulling_interval: 30
  token: "${TOKEN}"
  platform_host_url: "http://odd-platform.kafka-manager"
  plugins:
    - type: postgresql
      name: source-pg
      host: "${PG_FQDN}"
      port: 5432
      database: "source"
      user: "sourceadmin"
      password: !ENV \${SOURCE_PG_PASSWORD}
EOF

helm upgrade -i odd-collector ./helm/odd-collector \
  -f /tmp/odd-collector-override.yaml \
  --set "passwordSecretsEnvs.SOURCE_PG_PASSWORD=${PG_PW}" \
  -n kafka-manager

kubectl -n kafka-manager rollout status deploy/odd-collector --timeout=180s
```

#### 7) kafka-ui → ODD push 통합 (`kuiodd`)

```bash
ODD_IP=$(kubectl -n kafka-manager get svc odd-platform \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
ODD_URL="http://${ODD_IP}"

# 7-1) ODD 에 kafka-ui pusher 용 collector 생성 + 토큰 회수
TOKEN=$(curl -sS -X POST "${ODD_URL}/api/collectors" \
  -H 'Content-Type: application/json' \
  -d '{"name":"kafka-ui-pusher","description":"kafka-ui ODD push exporter"}' \
  | python3 -c 'import sys,json; print(json.load(sys.stdin)["token"]["value"])')

# 7-2) step 4 에서 만들어 둔 placeholder Secret 을 실제 토큰으로 덮어쓰기
kubectl -n kafka-manager create secret generic kafka-ui-odd-token \
  --from-literal=token="${TOKEN}" --dry-run=client -o yaml | kubectl apply -f -

# 7-3) pod 재시작 → OddExporter 가 첫 사이클에 push 시작
kubectl -n kafka-manager rollout restart deploy/kafka-ui
kubectl -n kafka-manager rollout status  deploy/kafka-ui --timeout=180s
```

push 결과는 ODD UI 의 Catalog 에서 새 데이터소스 (Kafka 클러스터 · Kafka Connect
클러스터) 와 그 안의 entity (토픽 · connector) 로 확인할 수 있습니다. PG `products`
테이블과 `dbserver1.public.products` 토픽의 lineage 는 oddrn 매칭으로 자동 생성됩니다 —
[kafka-ui ↔ ODD Platform 푸시 통합](#kafka-ui--odd-platform-푸시-통합) 절 참고.

<details>
<summary><b>옵션 A — Bash 자동화 (macOS / Linux) — 펼치기</b></summary>

`./scripts/install.sh` 는 위 step 1~7 을 그대로 실행합니다.

```bash
./scripts/install.sh                  # 전체 (== ./scripts/install.sh all)

# 또는 단계별
./scripts/install.sh strimzi
./scripts/install.sh kafka
./scripts/install.sh connect
./scripts/install.sh helm
./scripts/install.sh connector        # CONNECTOR_FLAVOR=json 으로 JSON 변종
./scripts/install.sh collector
./scripts/install.sh kuiodd
```

env override: `NS_KAFKA` (`kafka`) · `NS_MGR` (`kafka-manager`) · `STRIMZI_VERSION` (`latest`) · `WAIT_TIMEOUT` (`600s`) · `CONNECTOR_FLAVOR` (`avro`|`json`) · `KAFKA_CONNECT_IMAGE_TAG` (`2.0`)

</details>

<details>
<summary><b>옵션 B — PowerShell 자동화 (Windows / pwsh) — 펼치기</b></summary>

```powershell
./scripts/install.ps1                          # 전체 (== ./scripts/install.ps1 all)

# 단계별 / 파라미터 override
./scripts/install.ps1 strimzi
./scripts/install.ps1 -Step connector -Flavor json
./scripts/install.ps1 -NsKafka kafka -NsMgr kafka-manager -WaitTimeout 900s
```

</details>

## 컴포넌트 상세

### Kafka 클러스터 구성 메모

![Kafka cluster — Strimzi 1.0.0 + KRaft KafkaNodePool](static/diagrams/02-kafka-cluster.png)

- `Kafka` 리소스에 두 annotation이 **반드시** 있어야 합니다: `strimzi.io/node-pools: enabled`,
  `strimzi.io/kraft: enabled`.
- 브로커/컨트롤러는 `KafkaNodePool`로 분리 선언. 본 예제는 controller+broker 역할을 한 풀(`dual-role`)에
  함께 둡니다.
- `spec.zookeeper:` 블록과 `inter.broker.protocol.version` 설정은 **사라졌습니다**.
- 모니터링 매트릭까지 켜려면 `kafka.yaml` 대신 [`crds/kafka/kafka_with_monitor.yaml`](crds/kafka/kafka_with_monitor.yaml)을 사용하세요.

### Kafka Connect 이미지 빌드 메모

Debezium PG + Apicurio Connect Converter를 포함한 Kafka Connect 이미지는
[`crds/kafka/Dockerfile.connect`](crds/kafka/Dockerfile.connect) 로 정의되어 있고,
`scripts/install.sh connect` 가 매 실행마다 `az acr build` 로 빌드/푸시한 뒤
`KafkaConnect.spec.image` 로 그 결과를 참조합니다. 빌드는 보통 약 1분.

Strimzi에 내장된 `spec.build` (in-cluster Buildah) 는 사용하지 않습니다 — AKS 기본
PSS 하에서 Buildah가 overlay 레이어 적용 시 `remount /: permission denied`로 실패하고,
Strimzi 1.0.0은 빌드 파드의 `securityContext`를 노출하지 않기 때문입니다.

```bash
kubectl get pods -n kafka -l strimzi.io/name=my-connect-cluster-connect -w
```

> 참고 링크
> - [Debezium Postgres Connector](https://debezium.io/documentation/reference/3.5/connectors/postgresql.html)
> - [Apicurio Avro Converter](https://www.apicur.io/registry/docs/apicurio-registry/3.3.x/getting-started/assembly-using-kafka-client-serdes.html)
> - [ACR Tasks (`az acr build`)](https://learn.microsoft.com/azure/container-registry/container-registry-quickstart-task-cli)

### 차트별 운영 메모

> `scripts/install.sh helm` 이 [Manual step 4](#manual-kubectl--helm--curl) 와
> 동일한 helm 명령을 한 번에 실행합니다. 한 차트만 재배포하고 싶다면 step 4 스니펫에서
> 해당 `helm upgrade -i ...` 한 줄만 떼어서 실행하세요.

### Azure Database for PostgreSQL

`azd up`이 Flexible Server를 프로비저닝하고 다음 두 DB를 만듭니다:

- `odd-platform` — ODD Platform 메타데이터용, owner `oddadmin`
- `source` — CDC 소스 예제용, owner `sourceadmin` (REPLICATION 권한)

Server parameter:

| 파라미터 | 값 | 필요 이유 |
| --- | --- | --- |
| `wal_level` | `LOGICAL` | Debezium pgoutput logical decoding |
| `max_replication_slots` | `10` | Debezium replication slot |
| `max_wal_senders` | `10` | replication 소비 제한 완화 |
| `azure.extensions` | `INTARRAY` | ODD Platform Flyway `V0_0_67`가 `CREATE EXTENSION intarray` 실행 |

외부 PG를 이미 쓰고 있고 azd hook을 건너뛰었다면 위 세팅과 롤/DB를 수동으로 준비하세요.

<details>
<summary><b>로컬 PostgreSQL 대체 경로 (Bitnami chart, AKS 외부 링크 테스트용) — 펼치기</b></summary>

`helm/postgresql/` 에 Bitnami PostgreSQL chart 15.5.28 이 vendor 되어 있으니, AKS 외부 링크 없이 테스트하고 싶다면
`helm upgrade -i my-postgres ./helm/postgresql -n kafka-manager` 로 설치한 뒤 `helm/odd-platform/values.yaml` 의 datasource
URL 을 in-cluster 호스트로 바꿔서 쓰면 됩니다.

</details>

### ODD Platform

- 이미지: `ghcr.io/opendatadiscovery/odd-platform:0.27.13` (이전 fork 사용 중단)
- PostgreSQL 접속 정보는 [`helm/odd-platform/values.yaml`](helm/odd-platform/values.yaml)의
  `config.yaml.spring.datasource` 블록에 들어 있습니다. `scripts/install.sh helm`이 `--set`으로
  azd env의 `AZ_PG_FQDN`/`AZ_PG_ODD_PASSWORD`를 주입하므로 values.yaml의 `REPLACE_ME`는
  직접 수정할 필요가 없습니다.
- 운영에서는 password도 `demo-secret`에서 주입하세요 — values.yaml의
  `secret_keys: [SPRING_DATASOURCE_PASSWORD]` 블록을 주석 해제하면 chart가
  `kafka-manager/demo-secret`의 동명 키를 env로 주입합니다 (azd postprovision이 이미 생성).

### Apicurio Registry

- Image (API): `quay.io/apicurio/apicurio-registry:3.3.0` (3.x는 원본 API 이미지가 단일로 통합)
- Image (UI): `quay.io/apicurio/apicurio-registry-ui:3.3.0` — 3.x부터 웹 콘솔은 **완전히 별도 이미지**로 분리되었습니다 (2.x의 단일 이미지에 UI가 포함되던 구조와 다름). API 컨테이너는 오직 `/apis/*`만 서빙하며 그 외 경로는 RESTEASY 404를 돌려줍니다.
- 스토리지 백엔드는 환경변수 `APICURIO_STORAGE_KIND`로 선택. 본 차트는 기본값 `kafkasql`.
- Quarkus 관리 포트(9000)는 활성 상태로 두고 liveness/readiness 프로브를
  `:9000/health/live`, `:9000/health/ready`로 보냅니다. Apicurio 3.x는 Quarkus
  기본값과 달리 `quarkus.management.root-path`를 `/`로 override하므로
  `/q/health/...`는 404이고 실제 헬스 경로는 `/health/live`·`/health/ready`,
  Prometheus 메트릭은 `:9000/metrics`입니다.

**토폴로지 — 단일 LB 프록시 앞단 (기본값)**

![Apicurio Registry — single LB proxy topology](static/diagrams/04-apicurio-topology.png)

외부 접근 URL:

| 용도 | URL |
| --- | --- |
| UI | `http://<PROXY_LB>/` |
| Native Apicurio v3 REST | `http://<PROXY_LB>/apis/registry/v3` |
| Confluent Schema Registry 호환 | `http://<PROXY_LB>/apis/ccompat/v7` |

```bash
kubectl -n kafka-manager get svc apicurio-apicurio-registry-proxy
# EXTERNAL-IP 가 나오면 해당 주소로 접속
```

클러스터 내 서비스 간 호출(예: kafka-ui, Connect)은 proxy를 거치지 않고
`http://apicurio-apicurio-registry.kafka-manager/apis/...`를 직접 쓰면 됩니다.

<details>
<summary><b>왜 proxy 앞단으로 묶었는지 + proxy 모드 끄고 LB 2개로 쓰고 싶을 때 — 펼치기</b></summary>

3.x의 UI/API 분리가 가져온 두 가지 운영 이슈 — 서로 다른 origin으로 인한 CORS,
그리고 LoadBalancer IP 로테이션 시 UI에 박힌 API 주소가 깨지는 문제 — 를 우회하기 위해
차트는 작은 nginx **proxy Deployment를 함께 배포**하고 UI·API 서비스는 ClusterIP로 내립니다.

```
             ┌───────────────────────────┐
  browser  ─▶ │  proxy (LoadBalancer) │  ← 단일 외부 IP / origin
             └─┬────────────┬────────┘
               │ /apis/*    │ /
               ▼            ▼
     apicurio-registry    apicurio-registry-ui   (모두 ClusterIP)
```

- UI의 `/config.js`는 `apiUrl: "/apis/registry/v3"` 상대 경로로 설정되므로 브라우저는
  자신의 origin(≡ proxy origin)으로 API를 호출 → **CORS 불필요**.
- proxy가 in-cluster DNS로 `apicurio-apicurio-registry` / `apicurio-apicurio-registry-ui`
  을 참조하므로 LB의 public IP가 바뀌어도 (Service 재생성 등) UI 동작에 영향 없음.

proxy 모드가 필요 없고 LB 각각 따로 쓰고 싶으면 [`helm/apicurio-registry/values.yaml`](helm/apicurio-registry/values.yaml)에서
`proxy.enabled: false`, `service.type: LoadBalancer`, `ui.service.type: LoadBalancer`,
`ui.apiUrl: "http://<API_LB_IP>/apis/registry/v3"`, `env.QUARKUS_HTTP_CORS_ORIGINS: "/.*/"`
를 모두 변경하면 됩니다 (CORS 이슈 때문에 4가지를 한 세트로 올려야 함).

</details>

### Kafka UI (kafbat-ui)

[`helm/kafka-ui/values.yaml`](helm/kafka-ui/values.yaml)는 다음을 포함합니다:

- 브로커 등록: `my-cluster-kafka-bootstrap.kafka:9092`
- 스키마 레지스트리: Apicurio의 Confluent-compat 경로 `…/apis/ccompat/v7`
- Kafka Connect: `http://my-connect-cluster-connect.kafka:8083`
- ODD Platform 통합: `integration.odd.url` / `integration.odd.token`

<details>
<summary><b>왜 Apicurio Glue SerDe init-container 가 기본 OFF 인지 — 펼치기</b></summary>

기존 차트에는 [`hellices/kafkaui-glue-apicurio-serde`](https://github.com/hellices/kafkaui-glue-apicurio-serde)
jar 를 wget 으로 받아 마운트하는 init-container 가 있었지만, 그 jar 는 **Apicurio 2.x 용**으로
빌드된 것이라 3.x 레지스트리와의 호환성은 검증되지 않았습니다. 본 리비전에서는
`apicurio.connect: false` 로 두고, Apicurio 3.x 의 Confluent-compat 엔드포인트 (`/apis/ccompat/v7`)
만으로 schema-registry 연동을 합니다 — 표준 Avro / JSON+Schema 사용 케이스는 이걸로 충분합니다.

dedicated Apicurio v3 SerDe 가 꼭 필요하다면 jar 를 3.x 에 맞춰 다시 빌드한 뒤
`apicurio.connect: true` 로 켜고 `yamlApplicationConfig.kafka.clusters[].serde` 블록을 활성화하세요.

</details>

### kafka-ui ↔ ODD Platform 푸시 통합

![ODD integration — kafka-ui push + odd-collector pull](static/diagrams/05-odd-integration.png)

kafbat fork 의 kafka-ui v1.5.0 에는 [내장 `OddExporter`](https://docs.opendatadiscovery.org/integrations/apache-kafka)
가 포함되어 있어, 별도의 odd-collector kafka 어댑터 없이도 다음을 ODD 로 직접 push 합니다.

- Kafka 클러스터 → ODD 데이터소스 1개 (`kafka://<bootstrap>`)
- 토픽 → 위 데이터소스의 entity (schema · partition · oddrn 자동)
- Kafka Connect 클러스터 → 별도 ODD 데이터소스 1개
- connector → 위 데이터소스의 entity (Source/Sink 방향 포함)

PG `source-pg` datasource (odd-collector 가 등록) 의 테이블 oddrn 과 Debezium 토픽
이름이 일치하면 ODD lineage 그래프가 자동으로 연결됩니다 — 예: `source-pg/products`
→ `dbserver1.public.products`.

설정은 [`helm/kafka-ui/values.yaml`](helm/kafka-ui/values.yaml) 의 다음 블록 한 곳:

```yaml
yamlApplicationConfig:
  # GLOBAL 설정 — 클러스터별이 아니라 yamlApplicationConfig 최상단입니다.
  integration:
    odd:
      url: http://odd-platform.kafka-manager
      # Spring Boot 3.5 placeholder. ODD_TOKEN 이 비어도 ('') 파드는 정상 기동.
      token: "${ODD_TOKEN:}"
      # Debezium Avro Envelope (schema references 사용) 토픽 제외 — 아래 주석 참고
      topicsRegex: "^(?!dbserver1\\.public\\.products$)[^_].*"
  kafka:
    clusters:
      - name: my-broker
        # ...
secretMappings:
  ODD_TOKEN:
    name: kafka-ui-odd-token
    keyName: token
```

<details>
<summary><b>kafka-ui ODD 통합 — 3 가지 gotcha (GLOBAL 위치 / topicsRegex 우회 / Spring Boot 3.5 placeholder) — 펼치기</b></summary>

**1) `integration.odd` 는 클러스터별이 아니라 GLOBAL 입니다.**
kafbat-ui v1.5.0 의 `OddIntegrationProperties` 는 `@ConfigurationProperties("integration.odd")` 로 바인딩됩니다 (bytecode 확인).
`OddExporter` Bean 은 `@ConditionalOnProperty("integration.odd.url")` 로 게이트되므로, 이 블록을
`kafka.clusters[0]` 아래에 두면 Bean 이 생성되지 않아 ODD 푸시가 조용히 멈춥니다. **반드시
`yamlApplicationConfig` 최상단에** 두어야 합니다.

**2) `topicsRegex` 워크어라운드 — Debezium Avro Envelope schema-references 버그.**
kafbat-ui 의 `AvroExtractor` + `SchemaReferencesResolver` 는 schema reference 가 포함된 Avro 스키마
(예: Debezium 의 `Envelope` → `<topic>.Value` / `event.block` / `io.debezium.connector.postgresql.Source`
참조) 를 처리할 때 `parent_field_oddrn` / `reference_oddrn` 이 dangling 인 `DataSetField` 트리를
만듭니다. ODD 는 이 payload 전체를 400 USR001 *"Dataset with oddrn ... has an incomplete structure"*
로 거부하므로 같은 POST 안의 다른 토픽들까지 ODD 에 들어가지 못합니다. 임시 해결책은 위와 같이
`topicsRegex` 로 문제 토픽만 제외하는 것 (`Pattern.matches()` 는 full-match → negative-lookahead 사용).
Kafka Connect 의 `outputs[]` 가 토픽 oddrn 을 따로 push 해주므로 **PG → connector 의 lineage edge 는
그대로 유지**됩니다 — 단지 ODD UI 에서 해당 토픽 노드가 "external" / stub 으로 보일 뿐입니다.
Upstream fix: [kafbat/kafka-ui](https://github.com/kafbat/kafka-ui) → 수정되면 `topicsRegex` 줄 삭제 가능.

**3) Spring Boot 3.5 quirk — token 은 반드시 placeholder 형태로.**
kafka-ui 베이스 이미지의 Spring Boot 3.5 환경 바인더는 YAML 로 정의된 list element (`clusters[0]`) 에
대해 indexed 환경변수 (`KAFKA_CLUSTERS_0_INTEGRATION_ODD_TOKEN`) 를 **머지하지 않습니다**:

```
Property: kafka.clusters[0].integration.odd.token
Reason: The elements [kafka.clusters[0].integration.odd.token] were left unbound.
```

시크릿 주입은 `"${ODD_TOKEN:}"` 같은 SpEL placeholder 를 두고, 동일한 이름의 평범한 env 변수
`ODD_TOKEN` (Secret 에서 주입) 으로 값을 넘겨야 합니다. `secretMappings` 블록이 chart 의 deployment
template 에서 정확히 이 형태로 `env: - name: ODD_TOKEN, valueFrom.secretKeyRef` 을 만들어 줍니다.

</details>

`kafka-ui-odd-token` Secret 은 helm step 4 에서 빈 placeholder 로 미리 생성되고,
kuiodd step 7 에서 ODD 가 발급한 실제 토큰으로 덮어쓰여집니다. push 가 시작되면
ODD UI `Management → Data Sources` 에 두 개의 새 데이터소스가 나타납니다.

검증된 결과 (2026-06 기준):

- `data_source` 3개: `source-pg` (PG, odd-collector pull), `my-broker` (Kafka,
  kafka-ui push), `my-connect` (Kafka Connect, kafka-ui push)
- `data_entity` 10개: PG 3 (스키마 1 + 테이블 2) + 내부 Kafka topic 6 +
  connector 1 (Debezium `pg-source-connector`)
- `lineage` edge: PG `source` 데이터베이스 → `pg-source-connector` ✅

## 모니터링 도구 설치

[Strimzi 공식 예제](https://github.com/strimzi/strimzi-kafka-operator/tree/main/examples/metrics)를 참고하세요.

본 저장소의 [`crds/kafka/kafka_with_monitor.yaml`](crds/kafka/kafka_with_monitor.yaml)에는
다음이 이미 들어 있습니다.

- `metricsConfig: jmxPrometheusExporter` + ConfigMap `kafka-metrics` (KRaft 매트릭 규칙 포함, ZooKeeper 규칙은 제거됨)
- `kafkaExporter` (consumer lag 등)
- 두 Pod template에 `prometheus.io/scrape=true` 어노테이션 → Prometheus pod scrape 설정에서 자동 수집

Grafana 대시보드(공식 예제):
- [Kafka](https://github.com/strimzi/strimzi-kafka-operator/blob/main/examples/metrics/grafana-dashboards/strimzi-kafka.json)
- [Kafka Connect](https://github.com/strimzi/strimzi-kafka-operator/blob/main/examples/metrics/grafana-dashboards/strimzi-kafka-connect.json)
- [Kafka Exporter (lags)](https://github.com/strimzi/strimzi-kafka-operator/blob/main/examples/metrics/grafana-dashboards/strimzi-kafka-exporter.json)

## CDC 예제

![CDC pipeline — PG WAL → Debezium → Avro → Kafka + Apicurio](static/diagrams/03-cdc-pipeline.png)

### 소스 PostgreSQL

`azd up`을 실행했다면 Azure Database for PostgreSQL Flexible Server의 `source` 데이터베이스에
다음이 이미 준비되어 있습니다 (`scripts/postprovision.{sh,ps1}` 자동 처리):

- `wal_level=LOGICAL` + `max_replication_slots=10` + `max_wal_senders=10`
- REPLICATION 권한을 가진 롤 `sourceadmin`
- `products` 샘플 테이블 (1,000행)

> Azure PG는 기본적으로 SSL/TLS를 강제하므로 Debezium / ODD Collector 에서도
> `sslmode=require`를 반드시 넣어주세요 — 해당 설정은 본 저장소의
> `crds/kafka/pg-source-*.yaml` 과 `helm/odd-collector/values.yaml` 에 이미 들어 있습니다.

### KafkaConnector 적용

`./scripts/install.sh connector` 가 기본으로 **Avro + Apicurio v3** 버전인
[`crds/kafka/pg-source-connector.yaml`](crds/kafka/pg-source-connector.yaml) 을
적용합니다 (Debezium PostgreSQL connector + Apicurio `AvroConverter`).
적용 직후 Apicurio Registry에 `dbserver1.public.products-key`,
`dbserver1.public.products-value` 외 source/event 스키마들이 자동 등록됩니다.

직접 적용:

```bash
PG_FQDN=$(azd env get-value AZ_PG_FQDN)
sed "s|REPLACE_ME.postgres.database.azure.com|${PG_FQDN}|g" \
  ./crds/kafka/pg-source-connector.yaml \
  | kubectl apply -n kafka -f -
```

Schema Registry 없이 raw JSON으로 흘려야 하면 (예: 가장 단순한 데모) JSON 변종을
선택:

```bash
CONNECTOR_FLAVOR=json ./scripts/install.sh connector
# 또는 직접
sed "s|REPLACE_ME.postgres.database.azure.com|${PG_FQDN}|g" \
  ./crds/kafka/pg-source-json-connector.yaml \
  | kubectl apply -n kafka -f -
```

> `install.sh connector` 는 두 connector 중 하나만 살아남도록 다른 쪽 KafkaConnector
> 리소스를 자동으로 삭제합니다 (같은 replication slot `debezium` 을 두고 경쟁하면
> CDC가 멈춥니다).

상태 확인:

```bash
kubectl get kafkaconnector -n kafka
kubectl describe kafkaconnector pg-source-connector -n kafka
curl -s http://<APICURIO_LB>/apis/registry/v3/search/artifacts | jq '.count, .artifacts[].artifactId'
```

토픽이 생성되면 Kafka UI에서 `dbserver1.public.products` 를, Apicurio UI에서는
등록된 Avro 스키마 목록을 확인할 수 있습니다.

### ODD Collector (자동)

> ODD Collector 단독 저장소들은 2023-11-06부로
> [`opendatadiscovery/odd-collectors`](https://github.com/opendatadiscovery/odd-collectors)
> 모노레포로 통합되었고, generic / aws / azure / gcp 변종이 모두 활발히 릴리스되고 있습니다.
> Azure 리소스(Synapse, Storage, Power BI 등) 카탈로깅이 필요하면
> [`helm/odd-collector/values-azure.yaml`](helm/odd-collector/values-azure.yaml)을 입력으로 쓰세요.

`./scripts/install.sh collector` 가 다음 흐름을 idempotent 하게 수행합니다 — 더 이상
UI에서 수동 토큰을 발급하지 않아도 됩니다:

1. `kafka-manager/odd-collector-token` Secret 이 있으면 재사용
2. 없으면 ODD Platform REST `POST /api/collectors` 로 `strimzi-collector` 라는
   collector 를 생성하고 응답에서 토큰을 추출해 위 Secret 에 저장 (재실행 시
   collector가 이미 있는데 Secret이 없는 경우 자동 삭제 후 재발급)
3. `helm/odd-collector` 를 `default_pulling_interval=30` 로 PG `source-pg` 만
   등록한 상태로 배포. PG 비번은 azd 의 `AZ_PG_SOURCE_PASSWORD` 를
   `passwordSecretsEnvs.SOURCE_PG_PASSWORD` 로 주입

```bash
./scripts/install.sh collector
kubectl -n kafka-manager logs -l app.kubernetes.io/name=odd-collector --tail=20
# ODD Platform UI → Catalog → source-pg → public.products 가 보이면 성공
curl -s http://<ODD_LB>/api/datasources | jq '.items[].oddrn'
```

<details>
<summary><b>왜 Kafka 어댑터 (`type: kafka`) 가 빠져 있는지 — 펼치기</b></summary>

`ghcr.io/opendatadiscovery/odd-collector:0.1.72` 이미지의 Kafka adapter 가 번들된 `oddrn-generator` 와 pydantic 2.x
조합에서 `KafkaPathsModel.topics`, `columns` 가 required 라는 이유로 `__init__` 단계에서 즉시 죽습니다 (upstream bug).
PG 카탈로그만 등록해도 ODD ↔ CDC 와이어링 검증 목적에는 충분합니다 — Kafka / Connect 메타데이터는 step 7
(`kuiodd`) 의 kafka-ui push 경로로 동일하게 들어옵니다.

굳이 Kafka 토픽 메타데이터 카탈로깅이 collector 경로로 필요하면 fork 이미지에서 oddrn-generator 핀을
다운그레이드해 빌드한 뒤 `helm/odd-collector` 의 `image.repository` 만 교체하세요.

</details>

## 삭제

```bash
# 1) Kubernetes 리소스만 제거 (인프라는 유지)
kubectl delete -f ./crds/kafka/pg-source-json-connector.yaml -n kafka --ignore-not-found
kubectl delete -f ./crds/kafka/pg-source-connector.yaml      -n kafka --ignore-not-found
kubectl delete -f ./crds/kafka/kafka-connect-build.yaml      -n kafka --ignore-not-found
kubectl delete -f ./crds/kafka/kafka_with_monitor.yaml       -n kafka --ignore-not-found
kubectl delete -f ./crds/kafka/kafka.yaml                    -n kafka --ignore-not-found
helm uninstall odd-collector odd-platform apicurio kafka-ui -n kafka-manager 2>/dev/null || true
kubectl -n kafka-manager delete secret odd-collector-token kafka-ui-odd-token --ignore-not-found
kubectl delete -f "https://strimzi.io/install/latest?namespace=kafka" -n kafka --ignore-not-found
kubectl delete namespace kafka kafka-manager --ignore-not-found

# 1b) (선택) ODD Platform 의 collector 등록도 정리
#     ODD 가 살아 있는 동안에만 가능. datasource 가 붙어 있으면 USR004 로 거부됩니다 —
#     이 경우엔 datasource 부터 ODD UI 에서 지운 뒤 재시도.
ODD_IP=$(kubectl -n kafka-manager get svc odd-platform \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
for name in strimzi-collector kafka-ui-pusher; do
  id=$(curl -sS "http://${ODD_IP}/api/collectors?page=1&size=100" \
    | python3 -c "import sys,json; print(next((c['id'] for c in json.load(sys.stdin)['items'] if c['name']=='${name}'), ''))")
  [ -n "$id" ] && curl -sS -X DELETE "http://${ODD_IP}/api/collectors/${id}"
done

# 2) Azure 리소스까지 전부 제거 (과금 중지)
#    Resource Group, AKS, ACR, PG Flexible Server, public IP 등 모두 삭제됩니다.
azd down --purge --force
```

## Troubleshooting

- **`error: unable to recognize "...": no matches for kind "Kafka" in version "kafka.strimzi.io/v1beta2"`**
  Strimzi 1.0.0은 v1만 지원합니다. CR 파일의 `apiVersion`을 `kafka.strimzi.io/v1`로 바꾸세요.
  본 저장소의 CR들은 이미 모두 v1입니다.
- **`Kafka` CR이 계속 `NotReady` (ZooKeeper 관련 오류)**
  `metadata.annotations`에 `strimzi.io/node-pools: enabled`와 `strimzi.io/kraft: enabled`가 모두 있는지,
  그리고 같은 클러스터를 가리키는 `KafkaNodePool`이 있는지 확인하세요.
- **Connect Build pod가 `ImagePullBackOff` 직전에 멈춤** — _레거시_. 본 리비전은 in-cluster
  Build를 사용하지 않습니다. Connect 이미지는 `scripts/install.sh connect` 가 `az acr build`로
  빌드/푸시하고 `KafkaConnect.spec.image` 로 참조합니다. AKS는 kubelet identity에 부여된
  `AcrPull` 역할로 이미지를 pull 하므로 imagePullSecret도 필요 없습니다.
- **Debezium connector `must be owner of table products`** — `sourceadmin` 롤이 `products`
  테이블을 소유해야 `CREATE PUBLICATION ... FOR TABLE`이 통과합니다. postprovision hook의
  `ALTER TABLE products OWNER TO sourceadmin;` 줄을 확인하세요.
- **Debezium connector `logical decoding requires wal_level >= logical`** — Bicep이
  `wal_level=LOGICAL`을 설정해도 PG Flexible Server는 정적 파라미터에 대해 자동 재시작을
  하지 않습니다. postprovision hook이 `isConfigPendingRestart`를 확인해 필요 시 자동
  재시작합니다. 수동 확인: `az postgres flexible-server parameter show -g <rg> -s <server>
  --name wal_level`.
- **Debezium connector가 PG에 SSL 에러로 연결 실패**
  Azure PG는 SSL을 강제합니다. `database.sslmode: require`가 connector config에
  있는지 확인하세요 (본 저장소 매니페스트에는 이미 포함됨).
- **Apicurio UI에서 `RESTEASY003210: Could not find resource for full path: .../ui/`**
  Apicurio 3.x부터 웹 콘솔은 별도 이미지(`apicurio-registry-ui`)로 분리되어
  API 컨테이너는 `/apis/*`만 서빙합니다. 본 차트는 nginx proxy를 통해 둘을
  같은 origin에서 합쳐서 노출하므로, `apicurio-apicurio-registry-proxy` Service의
  EXTERNAL-IP로 접속하세요(이전에 API LB IP를 직접 쓰던 URL은 이제 유효하지 않음).
- **Apicurio UI 엔 `Connection failed` / API에 직접 접속하면 `403 CORS Rejected - Invalid origin`**
  proxy를 끄고(`proxy.enabled: false`) API/UI를 각각 LoadBalancer로 노출한 경우에
  발생합니다 — UI origin과 API origin이 달라 브라우저가 CORS 요청을 보내고 Quarkus가
  거부합니다. 해결책 세 가지:
  1. (권장) `proxy.enabled: true` 으로 다시 돌려서 proxy LB 하나만 쓰기
  2. 각각 LB로 남겨둔다면 `env.QUARKUS_HTTP_CORS_ORIGINS` 에 UI origin을 명시
     (데모용 와일드카드는 `/.*/`)
  3. 그리고 `ui.apiUrl` 을 브라우저가 실제 도달 가능한 API URL로 세팅
- **Apicurio UI 엔 LoadBalancer IP 가 바뀌니 UI 가 다시 깨짐**
  proxy 모드(기본)에서는 UI 의 `/config.js` 가 상대 경로로 설정되고 proxy 는
  in-cluster DNS만 쓰므로 IP 가 바뀌어도 자연스럽게 따라갑니다. proxy 를 끄고
  각자 LB 를 쓰는 모드에서만 IP 가 하드코딩되므로, IP 가 바뀌면 `--set ui.apiUrl=...`
  로 helm upgrade 를 다시 실행해야 합니다.
- **Apicurio pod가 헬스 프로브 404로 죽음**
  Apicurio 3.x는 헬스/메트릭을 별도 관리 포트 9000으로 분리하고,
  Quarkus 기본 `quarkus.management.root-path=/q`를 `/`로 override합니다. 따라서
  실제 경로는 `:9000/health/live`·`:9000/health/ready`이며 `:9000/q/health/...`나
  `:8080/...`는 404입니다. 본 차트의 deployment.yaml은 `containerPort: 9000`을
  `management`로 노출하고 values.yaml의 `livenessProbe.httpGet.port: management`로
  연결돼 있으니 helm override 시 이 두 값을 함께 유지하세요.
- **ODD Platform pod가 `extension "intarray" is not allow-listed` 로그로 CrashLoopBackOff**
  ODD의 Flyway 마이그레이션 `V0_0_67`이 `CREATE EXTENSION IF NOT EXISTS intarray`를
  실행하는데, Azure PG Flexible Server는 `azure.extensions` allow-list에 등재된
  확장만 허용합니다. Bicep이 `azure.extensions=INTARRAY`를 user-override로 설정하므로
  `azd up` 이후엔 자동 처리되지만, 기존 서버에 적용하려면:
  `az postgres flexible-server parameter set -g <rg> -s <server> --name azure.extensions --value INTARRAY`
  (동적 파라미터라 재시작 불필요). 그 후 `kubectl -n kafka-manager rollout restart deploy/odd-platform`.
- **kafka-ui에서 메시지가 `BinaryConverter`로만 보임**
  - JSON 커넥터: 토픽의 key/value를 `String` / `JSON`으로 명시
  - Avro 커넥터: `schemaRegistry` URL이 `…/apis/ccompat/v7`로 설정돼 있는지 확인
