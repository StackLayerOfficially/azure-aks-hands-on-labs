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

echo "[auth-hook] Publishing TXT record ${RECORD_NAME}.${ZONE} ..."

az network dns record-set txt create \
  --resource-group "$RG" \
  --zone-name "$ZONE" \
  --name "$RECORD_NAME" \
  --ttl 30 \
  --only-show-errors

az network dns record-set txt add-record \
  --resource-group "$RG" \
  --zone-name "$ZONE" \
  --record-set-name "$RECORD_NAME" \
  --value "$CERTBOT_VALIDATION" \
  --only-show-errors

echo "[auth-hook] Waiting 25 seconds for Azure Public DNS propagation ..."
sleep 25
