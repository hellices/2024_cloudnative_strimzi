# Install the full Strimzi stack on the AKS cluster provisioned by `azd up`.
# PowerShell mirror of install.sh — works on Windows pwsh + cross-platform pwsh.
#
# Steps:
#   strimzi    - Strimzi 1.0.0 Cluster Operator into ns kafka
#   kafka      - strimzi + Kafka cluster CR
#   connect    - KafkaConnect Build (ACR push)
#   helm       - helm install: odd-platform, apicurio-registry, kafka-ui
#                (also pre-creates an empty kafka-ui-odd-token Secret so the
#                kafka-ui pod can start before the `kuiodd` step runs)
#   connector  - Avro+Apicurio Debezium PG source connector
#                (-Flavor json for the legacy JsonConverter variant)
#   collector  - Provision an ODD Collector token via ODD Platform REST API
#                and install the odd-collector helm chart with PG datasource.
#   kuiodd     - Issue an ODD push token for kafka-ui and restart it so it
#                exports Kafka topics + Kafka Connect connectors to ODD.
#   all        - everything in order (default)
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [ValidateSet('strimzi','kafka','connect','helm','connector','collector','kuiodd','all')]
  [string]$Step = 'all',

  [string]$NsKafka       = 'kafka',
  [string]$NsMgr         = 'kafka-manager',
  [string]$StrimziVersion= 'latest',
  [string]$StrimziInstallUrl = '',
  [string]$WaitTimeout   = '600s',

  [ValidateSet('avro','json')]
  [string]$Flavor = 'avro'
)

$ErrorActionPreference = 'Stop'

function Log($msg) { Write-Host "`n>> $msg" -ForegroundColor Cyan }
function Require-Cli($name) {
  if (-not (Get-Command $name -ErrorAction SilentlyContinue)) {
    throw "Missing CLI: $name"
  }
}
Require-Cli 'kubectl'
Require-Cli 'helm'

# --- Load variables from azd env if not already set ------------------------
if (Get-Command azd -ErrorAction SilentlyContinue) {
  $values = & azd env get-values 2>$null
  if ($LASTEXITCODE -eq 0 -and $values) {
    foreach ($line in $values) {
      if ($line -match '^([A-Z_][A-Z0-9_]*)=(.*)$') {
        $k = $Matches[1]; $v = $Matches[2].Trim('"')
        if (-not [Environment]::GetEnvironmentVariable($k)) {
          [Environment]::SetEnvironmentVariable($k, $v)
        }
      }
    }
  }
}

function Need-Env($name) {
  $val = [Environment]::GetEnvironmentVariable($name)
  if ([string]::IsNullOrEmpty($val)) { throw "Missing env var: $name (run 'azd up' first or set explicitly)" }
  return $val
}

function Apply-Yaml-Substituted($file, $pairs, $ns = $NsKafka) {
  $content = Get-Content -Raw -Path $file
  foreach ($k in $pairs.Keys) { $content = $content -replace [Regex]::Escape($k), $pairs[$k] }
  $content | kubectl apply -n $ns -f -
}

# --- Steps -----------------------------------------------------------------

function Install-Strimzi {
  Log "Creating namespace $NsKafka"
  (kubectl create namespace $NsKafka --dry-run=client -o yaml) | kubectl apply -f - | Out-Null

  Log "Installing Strimzi $StrimziVersion into $NsKafka"
  $url = if ($StrimziInstallUrl) { $StrimziInstallUrl } else { "https://strimzi.io/install/$StrimziVersion`?namespace=$NsKafka" }
  kubectl apply -f $url -n $NsKafka

  Log "Waiting for Cluster Operator to become Ready"
  kubectl -n $NsKafka rollout status deploy/strimzi-cluster-operator --timeout=180s
}

function Deploy-Kafka {
  Log "Applying Kafka cluster CR"
  kubectl apply -f ./crds/kafka/kafka.yaml -n $NsKafka

  Log "Waiting for Kafka cluster to be Ready (up to $WaitTimeout)"
  kubectl wait kafka/my-cluster -n $NsKafka --for=condition=Ready --timeout=$WaitTimeout
}

function Deploy-Connect {
  $acr = Need-Env 'AZ_ACR_NAME'
  $tag = if ($env:KAFKA_CONNECT_IMAGE_TAG) { $env:KAFKA_CONNECT_IMAGE_TAG } else { '2.0' }
  $imageRef = "$acr.azurecr.io/kafka-connect:$tag"

  Log "Building Connect image with az acr build -> $imageRef"
  $rg = Need-Env 'AZURE_RESOURCE_GROUP'
  az acr build `
    -g $rg `
    --registry $acr `
    --image "kafka-connect:$tag" `
    --file ./crds/kafka/Dockerfile.connect `
    ./crds/kafka

  Log "Applying KafkaConnect CR (image=$imageRef)"
  Apply-Yaml-Substituted -file './crds/kafka/kafka-connect-build.yaml' -pairs @{ 'REPLACE_ACR' = $acr } -ns $NsKafka

  Log "Waiting for Connect pod to be Ready"
  kubectl wait kafkaconnect/my-connect-cluster -n $NsKafka --for=condition=Ready --timeout=$WaitTimeout
}

function Install-Helm {
  $pgFqdn = Need-Env 'AZ_PG_FQDN'
  $oddPw  = Need-Env 'AZ_PG_ODD_PASSWORD'
  $oddUser = if ($env:AZ_PG_ODD_USER) { $env:AZ_PG_ODD_USER } else { 'oddadmin' }

  Log "Creating namespace $NsMgr"
  (kubectl create namespace $NsMgr --dry-run=client -o yaml) | kubectl apply -f - | Out-Null

  Log "helm repo update (idempotent)"
  helm repo add opendatadiscovery https://opendatadiscovery.github.io/charts 2>$null | Out-Null
  helm repo add kafbat-ui         https://kafbat.github.io/helm-charts        2>$null | Out-Null
  helm repo update | Out-Null

  Log "Installing ODD Platform (PG=$pgFqdn)"
  helm upgrade -i odd-platform ./helm/odd-platform `
    -f ./helm/odd-platform/values.yaml `
    --set "config.yaml.spring.datasource.url=jdbc:postgresql://${pgFqdn}:5432/odd-platform?sslmode=require" `
    --set "config.yaml.spring.datasource.username=$oddUser" `
    --set "config.yaml.spring.datasource.password=$oddPw" `
    -n $NsMgr

  Log "Installing Apicurio Registry"
  helm upgrade -i apicurio ./helm/apicurio-registry `
    -f ./helm/apicurio-registry/values.yaml `
    -n $NsMgr

  Log "Installing Kafka UI (kafbat)"
  # The chart maps a Secret key to the ODD_TOKEN env var (see values.yaml
  # envs.secretMappings). The Secret must exist when the pod starts, or the
  # container fails with CreateContainerConfigError. The `kuiodd` step later
  # overwrites this placeholder with a real ODD-issued token and restarts the
  # pod, at which point kafka-ui begins pushing topics + connectors to ODD.
  kubectl -n $NsMgr get secret kafka-ui-odd-token 2>$null | Out-Null
  if ($LASTEXITCODE -ne 0) {
    kubectl -n $NsMgr create secret generic kafka-ui-odd-token --from-literal=token=""
  }
  helm upgrade -i kafka-ui ./helm/kafka-ui `
    -f ./helm/kafka-ui/values.yaml `
    -n $NsMgr
}

function Deploy-Connector {
  $pgFqdn = Need-Env 'AZ_PG_FQDN'

  switch ($Flavor) {
    'avro' { $srcYaml = './crds/kafka/pg-source-connector.yaml';      $name = 'pg-source-connector' }
    'json' { $srcYaml = './crds/kafka/pg-source-json-connector.yaml'; $name = 'pg-source-json-connector' }
  }

  # Remove the other variant so two connectors don't race on the same
  # replication slot when the user switches flavors.
  if ($Flavor -eq 'avro') {
    kubectl -n $NsKafka delete kafkaconnector pg-source-json-connector --ignore-not-found 2>$null | Out-Null
  } else {
    kubectl -n $NsKafka delete kafkaconnector pg-source-connector      --ignore-not-found 2>$null | Out-Null
  }

  Log "Applying $name (flavor=$Flavor, PG=$pgFqdn)"
  Apply-Yaml-Substituted -file $srcYaml `
    -pairs @{ 'REPLACE_ME.postgres.database.azure.com' = $pgFqdn } -ns $NsKafka

  Log "Connector applied. Inspect with:"
  Write-Host "  kubectl get kafkaconnector -n $NsKafka"
  Write-Host "  kubectl describe kafkaconnector $name -n $NsKafka"
}

# --- ODD helpers -----------------------------------------------------------

function Get-OddUrl {
  Log "Locating ODD Platform service"
  $oddHost = (kubectl -n $NsMgr get svc odd-platform -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>$null)
  if ([string]::IsNullOrEmpty($oddHost)) {
    Log "odd-platform LoadBalancer has no external IP yet; waiting up to 120s"
    for ($i = 0; $i -lt 24; $i++) {
      Start-Sleep -Seconds 5
      $oddHost = (kubectl -n $NsMgr get svc odd-platform -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>$null)
      if (-not [string]::IsNullOrEmpty($oddHost)) { break }
    }
  }
  if ([string]::IsNullOrEmpty($oddHost)) { throw 'odd-platform LoadBalancer IP not assigned' }
  return "http://$oddHost"
}

# Returns the token string. Reuses an existing Secret if present, otherwise
# creates the collector in ODD and stores the freshly issued token in a Secret.
function Ensure-OddToken($collectorName, $tokenSecret, $description, $oddUrl) {
  Log "Reusing token from secret $tokenSecret if present"
  $token = ''
  $secretB64 = (kubectl -n $NsMgr get secret $tokenSecret -o jsonpath='{.data.token}' 2>$null)
  if (-not [string]::IsNullOrEmpty($secretB64)) {
    $token = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($secretB64))
  }

  # Legacy odd-collector helm release stored the token in the ConfigMap;
  # recover from there to avoid recreating a collector that already has
  # data sources attached.
  if ([string]::IsNullOrEmpty($token) -and $collectorName -eq 'strimzi-collector') {
    $cmYaml = (kubectl -n $NsMgr get cm odd-collector -o jsonpath='{.data.config\.yaml}' 2>$null)
    if ($cmYaml -match 'token:\s*"([^"]+)"') {
      $token = $Matches[1]
      Log "Recovered token from existing odd-collector ConfigMap"
      kubectl -n $NsMgr create secret generic $tokenSecret `
        --from-literal=token="$token" --dry-run=client -o yaml | kubectl apply -f - | Out-Null
    }
  }

  $list = Invoke-RestMethod -Method GET -Uri "$oddUrl/api/collectors?page=1&size=100"
  $existing = $list.items | Where-Object { $_.name -eq $collectorName }

  if ($existing -and [string]::IsNullOrEmpty($token)) {
    Log "Collector '$collectorName' (id=$($existing.id)) exists but token cannot be recovered; trying DELETE"
    try {
      Invoke-RestMethod -Method DELETE -Uri "$oddUrl/api/collectors/$($existing.id)" | Out-Null
      $existing = $null
    } catch {
      Write-Host "DELETE collector failed: $_" -ForegroundColor Yellow
      Write-Host @"

ODD refuses to delete a collector with associated data sources. Two ways out:
  1) Remove the related datasource(s) from the ODD UI, then re-run this step.
  2) Save the original collector token into the secret manually:
       kubectl -n $NsMgr create secret generic $tokenSecret ``
         --from-literal=token=<original token> --dry-run=client -o yaml ``
         | kubectl apply -f -
     then re-run.
"@
      throw
    }
  }

  if (-not $existing) {
    Log "Creating ODD collector '$collectorName'"
    $body = @{ name = $collectorName; description = $description } | ConvertTo-Json -Compress
    $resp = Invoke-RestMethod -Method POST -Uri "$oddUrl/api/collectors" `
      -ContentType 'application/json' -Body $body
    $token = $resp.token.value
    if ([string]::IsNullOrEmpty($token)) {
      throw "Failed to extract token from ODD response: $($resp | ConvertTo-Json)"
    }
    kubectl -n $NsMgr create secret generic $tokenSecret `
      --from-literal=token="$token" --dry-run=client -o yaml | kubectl apply -f - | Out-Null
  }
  return $token
}

# --- Steps (collectors) ----------------------------------------------------

function Deploy-OddCollector {
  $pgFqdn = Need-Env 'AZ_PG_FQDN'
  $pgPw   = Need-Env 'AZ_PG_SOURCE_PASSWORD'
  $srcUser = if ($env:AZ_PG_SOURCE_USER) { $env:AZ_PG_SOURCE_USER } else { 'sourceadmin' }

  $oddUrl = Get-OddUrl
  Log "ODD Platform at $oddUrl"

  $token = Ensure-OddToken 'strimzi-collector' 'odd-collector-token' `
    'Strimzi stack PG datasource' $oddUrl

  Log "Rendering odd-collector override (PG=$pgFqdn)"
  # Kafka adapter (v0.1.72 image) is intentionally omitted: it crashes on init
  # under pydantic 2.x because the bundled oddrn_generator requires topics/
  # columns paths at construction time. Kafka topics + Kafka Connect connectors
  # reach ODD through the kafka-ui push integration instead (see Deploy-KafkaUiOdd).
  $tmpValues = New-TemporaryFile
  $valuesContent = @"
collectorConfig: |
  default_pulling_interval: 30
  token: "$token"
  platform_host_url: "http://odd-platform.$NsMgr"
  plugins:
    - type: postgresql
      name: source-pg
      host: "$pgFqdn"
      port: 5432
      database: "source"
      user: "$srcUser"
      password: !ENV `${SOURCE_PG_PASSWORD}
"@
  Set-Content -Path $tmpValues -Value $valuesContent

  Log "Installing odd-collector"
  helm upgrade -i odd-collector ./helm/odd-collector `
    -f $tmpValues `
    --set "passwordSecretsEnvs.SOURCE_PG_PASSWORD=$pgPw" `
    -n $NsMgr
  Remove-Item $tmpValues -Force -ErrorAction SilentlyContinue

  Log "Waiting for odd-collector pod to be Ready"
  kubectl -n $NsMgr rollout status deploy/odd-collector --timeout=180s
}

function Deploy-KafkaUiOdd {
  $oddUrl = Get-OddUrl
  Log "ODD Platform at $oddUrl"

  $token = Ensure-OddToken 'kafka-ui-pusher' 'kafka-ui-odd-token' `
    'kafka-ui ODD push exporter' $oddUrl

  Log "Restarting kafka-ui to pick up ODD_TOKEN"
  kubectl -n $NsMgr rollout restart deploy/kafka-ui
  kubectl -n $NsMgr rollout status  deploy/kafka-ui --timeout=180s
}

switch ($Step) {
  'strimzi'   { Install-Strimzi }
  'kafka'     { Install-Strimzi; Deploy-Kafka }
  'connect'   { Deploy-Connect }
  'helm'      { Install-Helm }
  'connector' { Deploy-Connector }
  'collector' { Deploy-OddCollector }
  'kuiodd'    { Deploy-KafkaUiOdd }
  'all' {
    Install-Strimzi
    Deploy-Kafka
    Deploy-Connect
    Install-Helm
    Deploy-Connector
    Deploy-OddCollector
    Deploy-KafkaUiOdd
  }
}

Log "Done: $Step"
