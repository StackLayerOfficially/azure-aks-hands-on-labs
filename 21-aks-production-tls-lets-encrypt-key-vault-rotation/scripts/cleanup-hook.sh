#!/usr/bin/env bash
set -euo pipefail

RG="stacklayer-aks-rg"
ZONE="stacklayer.cyou"

if [ "$CERTBOT_DOMAIN" = "$ZONE" ]; then
  RECORD_NAME="_acme-challenge"
else
  SUB="${CERTBOT_DOMAIN%.$ZONE}"
  RECORD_NAME="_acme-challenge.${SUB}"
fi

echo "[cleanup-hook] Removing TXT validation token from ${RECORD_NAME}.${ZONE} ..."

az network dns record-set txt remove-record \
  --resource-group "$RG" \
  --zone-name "$ZONE" \
  --record-set-name "$RECORD_NAME" \
  --value "$CERTBOT_VALIDATION" \
  --only-show-errors
