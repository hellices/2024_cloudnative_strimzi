#!/usr/bin/env bash
# Generates secure passwords for PG admin + per-database roles and stores them
# in the azd environment so:
#   - infra/main.parameters.json can substitute AZ_PG_ADMIN_PASSWORD
#   - postprovision.sh can read all three and pass them to psql / kubectl
#
# Azure PG password rules: 8–128 chars, must contain 3 of {upper, lower, digit,
# non-alphanumeric}, and must NOT contain the admin login string.  We use
# 20 random chars + `!1Aa` suffix to guarantee compliance.
set -euo pipefail

gen_pw() {
  printf '%s!1Aa' "$(openssl rand -base64 24 | tr -d '/+=' | head -c 20)"
}

set_if_missing() {
  local key="$1"
  if azd env get-value "${key}" >/dev/null 2>&1 && [ -n "$(azd env get-value "${key}")" ]; then
    echo "  ${key} already set in azd env — leaving unchanged"
    return
  fi
  local pw; pw="$(gen_pw)"
  azd env set "${key}" "${pw}" >/dev/null
  echo "  ${key} generated and stored in azd env"
}

echo ">> Ensuring PG passwords are present in azd env"
set_if_missing AZ_PG_ADMIN_PASSWORD
set_if_missing AZ_PG_SOURCE_PASSWORD
set_if_missing AZ_PG_ODD_PASSWORD
