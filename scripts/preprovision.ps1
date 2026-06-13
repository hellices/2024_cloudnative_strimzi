# PowerShell mirror of preprovision.sh. Same behavior on Windows + cross-platform pwsh.
$ErrorActionPreference = 'Stop'

function New-RandomPassword {
  # 20 random chars + !1Aa suffix to satisfy Azure PG complexity rules.
  $bytes = New-Object byte[] 24
  [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  $rand  = [Convert]::ToBase64String($bytes) -replace '[/+=]', ''
  return "$($rand.Substring(0, 20))!1Aa"
}

function Set-IfMissing {
  param([string]$Key)
  $existing = & azd env get-value $Key 2>$null
  if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrEmpty($existing)) {
    Write-Host "  $Key already set in azd env - leaving unchanged"
    return
  }
  $pw = New-RandomPassword
  & azd env set $Key $pw | Out-Null
  Write-Host "  $Key generated and stored in azd env"
}

Write-Host ">> Ensuring PG passwords are present in azd env"
Set-IfMissing -Key 'AZ_PG_ADMIN_PASSWORD'
Set-IfMissing -Key 'AZ_PG_SOURCE_PASSWORD'
Set-IfMissing -Key 'AZ_PG_ODD_PASSWORD'
