# Azure AKS Production TLS: Let's Encrypt, Key Vault Auto-Rotation, and HTTPS Redirects

Welcome to the hands-on cloud operations lab by [Stack Layer](https://stacklayer.blogspot.com/).

Self-signed certificates validate TLS wiring in a sandbox, but production traffic demands a publicly trusted Certificate Authority (CA), automatic `301` HTTP-to-HTTPS enforcement, and zero-downtime certificate rotation before expiration hits. In this production-aligned engineering lab, you automate Let's Encrypt DNS-01 certificates against Azure Public DNS using rootless `certbot` hooks, enable 2-minute Azure Key Vault CSI auto-rotation (`--enable-secret-rotation`), expose **Nexus Edition** (`stacklayer/kubernetes:nginx-v3`) on a dual-listener Istio Gateway (`approuting-istio`), and isolate plaintext port `80` `RequestRedirect` rules from HTTPS port `443` traffic via `sectionName` binding.

---

## 📖 Companion Blog Guide

For in-depth architectural diagrams, CoreDNS resolution packet walks, comparison tables, and Azure Portal visual verification, refer to our companion publication:

* Official Guide: [Azure AKS Production TLS: Let's Encrypt, Key Vault Auto-Rotation, and HTTPS Redirects](https://stacklayer.blogspot.com/2026/12/azure-aks-production-tls-lets-encrypt-key-vault-rotation-https-redirect.html)

---

## 📁 Directory Structure

```text
21-aks-production-tls-lets-encrypt-key-vault-rotation/
├── README.md                                    # Lab architecture, execution runbook & cleanup guide
├── scripts/
│   ├── auth-hook.sh                             # Rootless Certbot DNS-01 Azure DNS TXT publisher hook
│   └── cleanup-hook.sh                          # Rootless Certbot DNS-01 Azure DNS TXT cleanup hook
└── kube-manifests/
    ├── 01-stacklayer-routing-sa.yaml            # Workload Identity ServiceAccount bound to stacklayer-routing-mi
    ├── 02-stacklayer-v3-deployment.yaml         # Nexus Edition (stacklayer/kubernetes:nginx-v3) 2-replica Deployment
    ├── 03-stacklayer-v3-service.yaml            # Internal ClusterIP Service exposing Nexus Edition on port 80
    ├── 04-stacklayer-gateway.yaml               # Dual-listener (80/443) approuting-istio Gateway with unversioned KV TLS URI
    ├── 05-stacklayer-http-redirect-route.yaml   # Port 80 (sectionName: http) 301 HTTPS RequestRedirect HTTPRoute
    ├── 06-stacklayer-https-app-route.yaml       # Port 443 (sectionName: https) backend HTTPRoute to Nexus Edition v3
    ├── 07-stacklayer-cluster-dns.yaml           # ClusterExternalDNS resource automating Azure Public DNS A/TXT sync
    └── 08-stacklayer-gw-options.yaml            # Optional ConfigMap tuning istio-proxy CPU to 25m on single 2-vCPU nodes
```

---

## 📋 Prerequisites

* An active **Azure Subscription** (Free Trial, Student Credits, or Pay-As-You-Go).
* A running **Azure AKS Cluster** (provisioned as shown in [Deploy Your First Containerized App on Azure Kubernetes Service (AKS)](https://stacklayer.blogspot.com/2026/08/azure-aks-tutorial-deploy-first-app.html).
* **Azure CLI** (`az`) and **Kubectl** installed and authenticated.

Connect your local terminal to your running cluster:

```bash
# Connect Azure CLI to your running AKS cluster
az aks get-credentials --resource-group stacklayer-aks-rg --name stacklayer-aks-cluster --overwrite-existing

# Verify cluster connectivity and healthy nodes
kubectl cluster-info
kubectl get nodes
```

---

## 🚀 Execution Steps

### Step 0: Pre-Flight Machine & Cluster Readiness Check

Verify `certbot`, `openssl`, `curl`, AKS add-ons (`AppRouting`, `KeyVaultCSI`, `OIDC`, `WorkloadIdentity`), Key Vault, `stacklayer-routing-mi`, and your Azure Public DNS zone (`stacklayer.cyou`) inside `stacklayer-aks-rg`:

```bash
cd 21-aks-production-tls-lets-encrypt-key-vault-rotation

# Verify local CLI tools
az version --output table
kubectl version --client
certbot --version
openssl version
curl --version | head -n 1

# Verify AKS add-on flags and required CRDs
RG="stacklayer-aks-rg"
CLUSTER="stacklayer-aks-cluster"
ZONE="stacklayer.cyou"

az aks show -g "$RG" -n "$CLUSTER" \
  --query "{AppRouting:ingressProfile.webAppRouting.enabled, KeyVaultCSI:addonProfiles.azureKeyvaultSecretsProvider.enabled, OIDC:oidcIssuerProfile.enabled, WorkloadID:securityProfile.workloadIdentity.enabled}" \
  -o table

kubectl get gatewayclass approuting-istio
kubectl get crd gateways.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io secretproviderclasses.secrets-store.csi.x-k8s.io clusterexternaldnses.approuting.kubernetes.azure.com

# Verify Key Vault, Managed Identity, and Azure Public DNS Zone
az keyvault list -g "$RG" --query "[].{KeyVaultName:name, Location:location}" -o table
az identity list -g "$RG" --query "[].{IdentityName:name, ClientId:clientId}" -o table
az network dns zone list -g "$RG" --query "[].{DnsZone:name, NameServer1:nameServers[0]}" -o table
```

### Step 1: Enable Key Vault CSI Auto-Rotation & Ensure Identity RBAC

```bash
LOCATION=$(az group show -n "$RG" --query location -o tsv)

# Enable 2-minute Secret auto-rotation polling on AKS
az aks update \
  --resource-group "$RG" \
  --name "$CLUSTER" \
  --enable-secret-rotation \
  --rotation-poll-interval 2m

# Grant current user Key Vault Certificates Officer to import .pfx certs
KV_NAME=$(az keyvault list -g "$RG" --query "[0].name" -o tsv)
KV_ID=$(az keyvault show -n "$KV_NAME" -g "$RG" --query id -o tsv)
USER_OBJECT_ID=$(az ad signed-in-user show --query id -o tsv)

az role assignment create \
  --assignee-object-id "$USER_OBJECT_ID" \
  --assignee-principal-type User \
  --role "Key Vault Certificates Officer" \
  --scope "$KV_ID" \
  --only-show-errors

# Reuse stacklayer-routing-mi (create if missing) and ensure Key Vault + DNS RBAC
MI_EXISTS=$(az identity list -g "$RG" --query "[?name=='stacklayer-routing-mi'].name" -o tsv)
if [ -z "$MI_EXISTS" ]; then
  az identity create --name stacklayer-routing-mi --resource-group "$RG" --location "$LOCATION"
fi

MI_CLIENT_ID=$(az identity show -g "$RG" -n stacklayer-routing-mi --query clientId -o tsv)
MI_PRINCIPAL_ID=$(az identity show -g "$RG" -n stacklayer-routing-mi --query principalId -o tsv)
DNS_ZONE_ID=$(az network dns zone show -n "$ZONE" -g "$RG" --query id -o tsv)

az role assignment create --assignee-object-id "$MI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal --role "Key Vault Secrets User" --scope "$KV_ID" --only-show-errors
az role assignment create --assignee-object-id "$MI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal --role "Key Vault Certificate User" --scope "$KV_ID" --only-show-errors
az role assignment create --assignee-object-id "$MI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal --role "DNS Zone Contributor" --scope "$DNS_ZONE_ID" --only-show-errors
```

### Step 2: Issue Let's Encrypt Certificate (Path A Staging or Path B Production) & Import to Key Vault

Replace `you@yourdomain.com` with any real, accessible email address you own (no prior Let's Encrypt signup required):

```bash
chmod +x scripts/auth-hook.sh scripts/cleanup-hook.sh

DOMAIN="web.stacklayer.cyou"
CERT_EMAIL="you@yourdomain.com"
mkdir -p ~/.certbot/config ~/.certbot/work ~/.certbot/logs

# Path A (Safe First Run — Staging CA): keep --test-cert
# Path B (Direct Production CA): omit --test-cert below
certbot certonly \
  --manual \
  --preferred-challenges dns \
  --manual-auth-hook ./scripts/auth-hook.sh \
  --manual-cleanup-hook ./scripts/cleanup-hook.sh \
  --config-dir ~/.certbot/config \
  --work-dir ~/.certbot/work \
  --logs-dir ~/.certbot/logs \
  --test-cert \
  --non-interactive \
  --agree-tos \
  --email "$CERT_EMAIL" \
  -d "$DOMAIN"

# Bundle into .pfx and import into Azure Key Vault
PFX_PASS=$(openssl rand -base64 16)
openssl pkcs12 -export \
  -out /tmp/stacklayer-tls.pfx \
  -inkey "$HOME/.certbot/config/live/$DOMAIN/privkey.pem" \
  -in "$HOME/.certbot/config/live/$DOMAIN/cert.pem" \
  -certfile "$HOME/.certbot/config/live/$DOMAIN/chain.pem" \
  -passout "pass:$PFX_PASS"

az keyvault certificate import \
  --vault-name "$KV_NAME" \
  --name stacklayer-web-cert \
  --file /tmp/stacklayer-tls.pfx \
  --password "$PFX_PASS" \
  --only-show-errors

rm -f /tmp/stacklayer-tls.pfx
```

### Step 3: Ensure Federated Trust & Deploy Nexus Edition (`v3`)

```bash
OIDC_ISSUER=$(az aks show -g "$RG" -n "$CLUSTER" --query "oidcIssuerProfile.issuerUrl" -o tsv)
FIC_EXISTS=$(az identity federated-credential list --identity-name stacklayer-routing-mi -g "$RG" --query "[?name=='stacklayer-routing-fic'].name" -o tsv)
if [ -z "$FIC_EXISTS" ]; then
  az identity federated-credential create \
    --name stacklayer-routing-fic \
    --identity-name stacklayer-routing-mi \
    --resource-group "$RG" \
    --issuer "$OIDC_ISSUER" \
    --subject "system:serviceaccount:default:stacklayer-routing-sa" \
    --audiences "api://AzureADTokenExchange"
fi

sed -i "s/REPLACE_WITH_MI_CLIENT_ID/${MI_CLIENT_ID}/g" kube-manifests/01-stacklayer-routing-sa.yaml

kubectl apply -f kube-manifests/01-stacklayer-routing-sa.yaml
kubectl apply -f kube-manifests/02-stacklayer-v3-deployment.yaml
kubectl apply -f kube-manifests/03-stacklayer-v3-service.yaml
kubectl rollout status deployment/stacklayer-web-v3
```

### Step 4: Apply Dual-Listener Gateway, 301 Redirect, HTTPS Route & ClusterExternalDNS

```bash
SUB_ID=$(az account show --query id -o tsv)
sed -i "s/REPLACE_WITH_KV_NAME/${KV_NAME}/g" kube-manifests/04-stacklayer-gateway.yaml
sed -i "s/REPLACE_WITH_SUB_ID/${SUB_ID}/g" kube-manifests/07-stacklayer-cluster-dns.yaml

# Remove prior Genesis Core v1 route if migrating directly from the previous lab
kubectl delete httproute stacklayer-web-httproute -n default --ignore-not-found

kubectl apply -f kube-manifests/04-stacklayer-gateway.yaml
kubectl apply -f kube-manifests/05-stacklayer-http-redirect-route.yaml
kubectl apply -f kube-manifests/06-stacklayer-https-app-route.yaml
kubectl apply -f kube-manifests/07-stacklayer-cluster-dns.yaml

sleep 30
kubectl logs deploy/stacklayer-azure-dns-external-dns -n default --tail=10
az network dns record-set a list -g "$RG" -z "$ZONE" -o table
```

> **Single 2-vCPU Node Tip:** If `stacklayer-azure-dns-external-dns` pauses in `Pending (Insufficient cpu)`, apply `kube-manifests/08-stacklayer-gw-options.yaml` and patch `stacklayer-managed-gateway` with `parametersRef` pointing to `stacklayer-gw-options`.

### Step 5 & 6: Verify 301 Redirect, Promote Staging → Production (Path A) & Confirm Zero Restarts

```bash
GATEWAY_IP=$(kubectl get gateway stacklayer-managed-gateway -o jsonpath='{.status.addresses[0].value}')

# Verify 301 Redirect on port 80 and Web Ver:3 over TLS
curl -sI --resolve "web.stacklayer.cyou:80:$GATEWAY_IP" http://web.stacklayer.cyou | grep -iE "HTTP/|location:"
printf "" | openssl s_client -servername web.stacklayer.cyou -connect "${GATEWAY_IP}:443" | openssl x509 -noout -subject -issuer -dates
curl -skL --resolve "web.stacklayer.cyou:443:$GATEWAY_IP" https://web.stacklayer.cyou | grep -oi "Web Ver:[0-9]" | head -n 1

# (If you used Path A) Promote Staging -> Production by re-running certbot without --test-cert + --force-renewal,
# import the updated .pfx into Key Vault, wait ~2 minutes for CSI polling, and confirm zero restarts:
kubectl get pods -n default -l gateway.networking.k8s.io/gateway-name=stacklayer-managed-gateway
printf "" | openssl s_client -servername web.stacklayer.cyou -connect web.stacklayer.cyou:443 | openssl x509 -noout -subject -issuer -dates
curl -sL https://web.stacklayer.cyou | grep -oi "Web Ver:[0-9]" | head -n 1
```

---

## 🧹 Cost Safeguards & Cleanup

Remove all lab Kubernetes resources and temporary local ACME state first:

```bash
kubectl delete \
  -f kube-manifests/07-stacklayer-cluster-dns.yaml \
  -f kube-manifests/06-stacklayer-https-app-route.yaml \
  -f kube-manifests/05-stacklayer-http-redirect-route.yaml \
  -f kube-manifests/04-stacklayer-gateway.yaml \
  -f kube-manifests/03-stacklayer-v3-service.yaml \
  -f kube-manifests/02-stacklayer-v3-deployment.yaml \
  -f kube-manifests/01-stacklayer-routing-sa.yaml \
  --ignore-not-found

# Optional: Uncomment if applied on a single 2-vCPU cluster
# kubectl delete -f kube-manifests/08-stacklayer-gw-options.yaml --ignore-not-found

rm -rf ~/.certbot /tmp/stacklayer-tls.pfx
```

Choose one cost safeguard option below:

* **Option A — Pause Cluster Nodes (Recommended If Practicing Later Labs):**
  ```bash
  az aks stop --resource-group stacklayer-aks-rg --name stacklayer-aks-cluster
  ```
* **Option B — Complete Deletion (Zero Cost):**
  ```bash
  az group delete --name stacklayer-aks-rg --yes --no-wait
  ```

---

## 🤝 Community & Support

* 💬 Have questions or run into an issue? Join the conversation in [GitHub Discussions](https://github.com/StackLayerOfficially/azure-aks-hands-on-labs/discussions).
* 🌐 Explore more hands-on cloud operations guides on [Stack Layer](https://stacklayer.blogspot.com/).

---

<div align="center">
  <h3>🌐 Trusted TLS Automation on Azure Kubernetes Service</h3>
  <p><i>“Automate trust at the edge, rotate secrets without downtime, and let resilient infrastructure stay silently secure.”</i></p>
  <br>
  <p>Built with ❤️ by the <b>Stack Layer Engineering Team</b></p>
</div>
