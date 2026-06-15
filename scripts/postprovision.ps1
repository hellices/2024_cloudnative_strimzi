# PowerShell mirror of postprovision.sh. Requires az, kubectl on PATH.
# psql is NOT required: SQL is executed via an ephemeral in-cluster
# postgres:16 pod (`kubectl run --rm -i`) that connects to Azure PG.
$ErrorActionPreference = 'Stop'

function Require-Var($name) {
  if (-not (Get-Variable -Name $name -ErrorAction SilentlyContinue)) {
    $val = [Environment]::GetEnvironmentVariable($name)
    if ([string]::IsNullOrEmpty($val)) {
      throw "Missing required env var: $name (run via 'azd up')"
    }
    Set-Variable -Scope Script -Name $name -Value $val
  }
}

foreach ($v in @(
  'AZURE_RESOURCE_GROUP','AZ_ACR_NAME','AZ_ACR_LOGIN_SERVER','AZ_AKS_NAME',
  'AZ_PG_SERVER_NAME','AZ_PG_FQDN','AZ_PG_ADMIN_USER','AZ_PG_ADMIN_PASSWORD',
  'AZ_PG_SOURCE_PASSWORD','AZ_PG_ODD_PASSWORD'
)) { Require-Var $v }

$AZ_PG_ODD_USER    = if ($env:AZ_PG_ODD_USER)    { $env:AZ_PG_ODD_USER }    else { 'oddadmin' }
$AZ_PG_SOURCE_USER = if ($env:AZ_PG_SOURCE_USER) { $env:AZ_PG_SOURCE_USER } else { 'sourceadmin' }

foreach ($cli in @('az','kubectl')) {
  if (-not (Get-Command $cli -ErrorAction SilentlyContinue)) {
    throw "Missing CLI: $cli"
  }
}

function Log($msg) { Write-Host "`n>> $msg" -ForegroundColor Cyan }

# Pipe SQL into an ephemeral postgres:16 pod so we don't need psql locally.
# Uses [Console]::OutputEncoding=UTF8 so Korean strings reach psql intact.
function Invoke-PgSql {
  param(
    [Parameter(Mandatory)] [string] $Sql,
    [Parameter(Mandatory)] [string] $Database,
    [Parameter(Mandatory)] [string] $User,
    [Parameter(Mandatory)] [string] $Password,
    [Parameter(Mandatory)] [string] $PgHost
  )
  $podName = "pg-bootstrap-$(Get-Random -Maximum 999999)"
  $conn = "host=$PgHost port=5432 dbname=$Database user=$User sslmode=require"
  $prevEnc = [Console]::OutputEncoding
  [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
  try {
    $Sql | kubectl run $podName `
      --rm -i --restart=Never --image=postgres:16 `
      --env="PGPASSWORD=$Password" `
      --command -- `
      psql $conn -v ON_ERROR_STOP=1
    if ($LASTEXITCODE -ne 0) { throw "psql ($Database) failed (exit $LASTEXITCODE)" }
  } finally {
    [Console]::OutputEncoding = $prevEnc
  }
}

# --------------------------------------------------------------------------
Log "Fetching kubeconfig for $env:AZ_AKS_NAME"
az aks get-credentials -g $env:AZURE_RESOURCE_GROUP -n $env:AZ_AKS_NAME --overwrite-existing | Out-Null

# --------------------------------------------------------------------------
# Bicep sets wal_level=LOGICAL but PG Flexible Server doesn't auto-restart for
# static parameters. Without a restart Debezium fails with
# "logical decoding requires wal_level >= logical".
Log "Ensuring PG wal_level=LOGICAL is active (restart if pending)"
$pending = az postgres flexible-server parameter show `
  -g $env:AZURE_RESOURCE_GROUP -s $env:AZ_PG_SERVER_NAME `
  --name wal_level --query isConfigPendingRestart -o tsv 2>$null
if ($pending -eq 'true') {
  Log "wal_level change pending - restarting $env:AZ_PG_SERVER_NAME (~60s)"
  az postgres flexible-server restart -g $env:AZURE_RESOURCE_GROUP -n $env:AZ_PG_SERVER_NAME -o none
}

# Ensure intarray is on the azure.extensions allow-list (ODD Platform Flyway
# V0_0_67 runs CREATE EXTENSION intarray). Dynamic param - no restart needed.
$pgExt = az postgres flexible-server parameter show `
  -g $env:AZURE_RESOURCE_GROUP -s $env:AZ_PG_SERVER_NAME `
  --name azure.extensions --query value -o tsv 2>$null
if (-not (",$pgExt," -match '(?i),INTARRAY,')) {
  Log "Adding INTARRAY to azure.extensions allow-list"
  $pgExtNew = if ([string]::IsNullOrEmpty($pgExt)) { 'INTARRAY' } else { "$pgExt,INTARRAY" }
  az postgres flexible-server parameter set `
    -g $env:AZURE_RESOURCE_GROUP -s $env:AZ_PG_SERVER_NAME `
    --name azure.extensions --value $pgExtNew -o none
}

# --------------------------------------------------------------------------
Log "Creating PG roles + sample products table (via in-cluster postgres:16 pod)"
$pgHost = $env:AZ_PG_FQDN
$pgUser = $env:AZ_PG_ADMIN_USER
$pgPw   = $env:AZ_PG_ADMIN_PASSWORD

$oddSql = @"
DO `$`$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='$AZ_PG_ODD_USER') THEN
    CREATE ROLE "$AZ_PG_ODD_USER" WITH LOGIN PASSWORD '$($env:AZ_PG_ODD_PASSWORD)';
  END IF;
END `$`$;
GRANT ALL PRIVILEGES ON DATABASE "odd-platform" TO "$AZ_PG_ODD_USER";
GRANT ALL ON SCHEMA public TO "$AZ_PG_ODD_USER";
"@
Invoke-PgSql -Sql $oddSql -Database 'odd-platform' -User $pgUser -Password $pgPw -PgHost $pgHost

$srcSql = @"
DO `$`$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='$AZ_PG_SOURCE_USER') THEN
    CREATE ROLE "$AZ_PG_SOURCE_USER" WITH LOGIN REPLICATION PASSWORD '$($env:AZ_PG_SOURCE_PASSWORD)';
  END IF;
END `$`$;
GRANT ALL PRIVILEGES ON DATABASE "source" TO "$AZ_PG_SOURCE_USER";
GRANT ALL ON SCHEMA public TO "$AZ_PG_SOURCE_USER";
ALTER SCHEMA public OWNER TO "$AZ_PG_SOURCE_USER";

CREATE TABLE IF NOT EXISTS products (
  id   bigint PRIMARY KEY,
  name text,
  sku  text
);
-- Debezium's CREATE PUBLICATION ... FOR TABLE requires the publishing role to
-- own every published table.
ALTER TABLE products OWNER TO "$AZ_PG_SOURCE_USER";
INSERT INTO products(id, name, sku)
SELECT gs, '테스트 제품 ' || gs, md5(random()::text)
FROM generate_series(1, 1000) gs
ON CONFLICT (id) DO NOTHING;
"@
Invoke-PgSql -Sql $srcSql -Database 'source' -User $pgUser -Password $pgPw -PgHost $pgHost

# --------------------------------------------------------------------------
Log "Creating Kubernetes namespaces (kafka, kafka-manager)"
foreach ($ns in @('kafka','kafka-manager')) {
  $yaml = kubectl create namespace $ns --dry-run=client -o yaml
  $yaml | kubectl apply -f - | Out-Null
}

Log "Creating ACR push secret in namespace kafka"
$acrUser = az acr credential show -g $env:AZURE_RESOURCE_GROUP -n $env:AZ_ACR_NAME --query username -o tsv
$acrPass = az acr credential show -g $env:AZURE_RESOURCE_GROUP -n $env:AZ_ACR_NAME --query 'passwords[0].value' -o tsv
kubectl -n kafka delete secret acr-push-secret --ignore-not-found | Out-Null
kubectl -n kafka create secret docker-registry acr-push-secret `
  --docker-server=$env:AZ_ACR_LOGIN_SERVER `
  --docker-username=$acrUser `
  --docker-password=$acrPass | Out-Null

Log "Creating pg-source-creds in namespace kafka"
kubectl -n kafka delete secret pg-source-creds --ignore-not-found | Out-Null
kubectl -n kafka create secret generic pg-source-creds `
  --from-literal=password=$env:AZ_PG_SOURCE_PASSWORD | Out-Null

Log "Creating demo-secret in namespace kafka-manager"
kubectl -n kafka-manager delete secret demo-secret --ignore-not-found | Out-Null
kubectl -n kafka-manager create secret generic demo-secret `
  --from-literal=SPRING_DATASOURCE_PASSWORD=$env:AZ_PG_ODD_PASSWORD | Out-Null

Log "Creating odd-collector-secrets in namespace kafka-manager"
kubectl -n kafka-manager delete secret odd-collector-secrets --ignore-not-found | Out-Null
kubectl -n kafka-manager create secret generic odd-collector-secrets `
  --from-literal=SOURCE_PG_PASSWORD=$env:AZ_PG_SOURCE_PASSWORD | Out-Null

Write-Host @"

================================================================
Azure infra ready. Next: install the stack.

  ./scripts/install.ps1            # full stack (Strimzi + helm + connector)
  ./scripts/install.ps1 -OperatorOnly   # Strimzi operator only

================================================================
"@
