# Azure AKS Zero-Ops Traffic Routing: Automate Gateway API, Key Vault TLS, and DNS

Welcome to the hands-on cloud operations lab by [Stack Layer](https://stacklayer.blogspot.com/).

Self-managed Kubernetes Ingress controllers, external Cert-Manager deployments, and custom ExternalDNS Helm charts introduce continuous upgrade toil—especially following the upstream retirement of community `ingress-nginx` (March 2026) and AKS managed NGINX end-of-support (November 2026). This production-aligned lab demonstrates how to replace manual ingress stacks with the managed **Azure AKS Application Routing Add-On (`approuting-istio`)**, passwordless **Microsoft Entra Workload Identity** TLS synchronization from **Azure Key Vault**, standard **Kubernetes Gateway API (`Gateway` & `HTTPRoute`)**, and optional **Azure DNS** automation via `ClusterExternalDNS`.

---

## 📖 Companion Blog Guide

For in-depth architectural diagrams, CoreDNS resolution packet walks, comparison tables, and Azure Portal visual verification, refer to our companion publication:

* Official Guide: [Azure AKS Zero-Ops Traffic Routing: Automate Gateway API, Key Vault TLS, and DNS](https://stacklayer.blogspot.com/2026/11/azure-aks-zero-ops-traffic-routing-gateway-api-key-vault-dns.html)

---

## 📁 Directory Structure

```text
20-aks-managed-app-routing-gateway-api/
├── README.md
└── kube-manifests/
    ├── 01-stacklayer-routing-sa.yaml     # Workload Identity ServiceAccount for Key Vault & DNS
    ├── 02-stacklayer-v1-deployment.yaml  # Genesis Core (v1) web tier replica deployment
    ├── 03-stacklayer-v1-service.yaml     # Internal ClusterIP Service backing Genesis Core (v1)
    ├── 04-stacklayer-gateway.yaml        # Managed approuting-istio Gateway with Key Vault TLS
    ├── 05-stacklayer-web-httproute.yaml  # Gateway API HTTPRoute routing web.stacklayer.cyou to v1
    ├── 06-stacklayer-cluster-dns.yaml    # Optional ClusterExternalDNS automating Azure DNS A records
    └── 07-stacklayer-gw-options.yaml     # Optional Envoy proxy CPU tuning ConfigMap for 2-vCPU nodes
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

## 🚀 Quick-Start Deployment Workflow

> **Official Source Attribution:** The CLI flags and custom resource schemas used in this lab follow the official [Microsoft Learn AKS Application Routing with Gateway API Documentation](https://learn.microsoft.com/en-us/azure/aks/app-routing-gateway-api), [AKS Gateway API DNS & Key Vault TLS Guide](https://learn.microsoft.com/en-us/azure/aks/app-routing-gateway-dns-tls), and the upstream [Kubernetes Gateway API Specification](https://gateway-api.sigs.k8s.io/). Always consult Microsoft Learn for regional availability and latest CLI flag updates.

### 1. Enable Managed Gateway API, App Routing CRDs & Key Vault CSI Sync

Enable the meshless `approuting-istio` Gateway API controller, Entra Workload Identity, `ClusterExternalDNS` CRDs, and the Key Vault Secrets Provider (`--enable-kv`) without deploying unused NGINX pods (`--nginx None`):

```bash
az aks update \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --enable-gateway-api \
  --enable-app-routing-istio \
  --enable-oidc-issuer \
  --enable-workload-identity

az aks approuting enable \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --nginx None \
  --enable-kv

kubectl get gatewayclass
kubectl get crd | grep -iE "approuting|secretproviderclass"
```

### 2. Provision Azure Key Vault, TLS Certificate & Workload Identity

```bash
KV_NAME="stacklayerkv-$RANDOM"
LOCATION=$(az group show --name stacklayer-aks-rg --query location -o tsv)

az keyvault create --name "$KV_NAME" --resource-group stacklayer-aks-rg --location "$LOCATION" --enable-rbac-authorization true

USER_ID=$(az ad signed-in-user show --query id -o tsv)
KV_ID=$(az keyvault show --name "$KV_NAME" --resource-group stacklayer-aks-rg --query id -o tsv)

az role assignment create --assignee-object-id "$USER_ID" --assignee-principal-type User --role "Key Vault Certificates Officer" --scope "$KV_ID"
sleep 30

az keyvault certificate create \
  --vault-name "$KV_NAME" \
  --name stacklayer-web-cert \
  --policy "$(az keyvault certificate get-default-policy | sed 's/CN=CLIGetDefaultPolicy/CN=web.stacklayer.cyou/')"

az identity create --name stacklayer-routing-mi --resource-group stacklayer-aks-rg --location "$LOCATION"
MI_CLIENT_ID=$(az identity show --name stacklayer-routing-mi --resource-group stacklayer-aks-rg --query clientId -o tsv)
MI_PRINCIPAL_ID=$(az identity show --name stacklayer-routing-mi --resource-group stacklayer-aks-rg --query principalId -o tsv)

az role assignment create --assignee-object-id "$MI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal --role "Key Vault Secrets User" --scope "$KV_ID"
az role assignment create --assignee-object-id "$MI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal --role "Key Vault Certificate User" --scope "$KV_ID"

OIDC_ISSUER=$(az aks show --resource-group stacklayer-aks-rg --name stacklayer-aks-cluster --query "oidcIssuerProfile.issuerUrl" -o tsv)

az identity federated-credential create \
  --name stacklayer-routing-fic \
  --identity-name stacklayer-routing-mi \
  --resource-group stacklayer-aks-rg \
  --issuer "$OIDC_ISSUER" \
  --subject "system:serviceaccount:default:stacklayer-routing-sa" \
  --audiences "api://AzureADTokenExchange"

echo "MI_CLIENT_ID=$MI_CLIENT_ID"
echo "KEYVAULT_CERT_URI=https://$KV_NAME.vault.azure.net/certificates/stacklayer-web-cert"
```

Update `kube-manifests/01-stacklayer-routing-sa.yaml` (`azure.workload.identity/client-id`) and `kube-manifests/04-stacklayer-gateway.yaml` (`kubernetes.azure.com/tls-cert-keyvault-uri`) with the printed values above.

### 3. Deploy ServiceAccount, Genesis Core (v1), Gateway & HTTPRoute

```bash
kubectl apply \
  -f kube-manifests/01-stacklayer-routing-sa.yaml \
  -f kube-manifests/02-stacklayer-v1-deployment.yaml \
  -f kube-manifests/03-stacklayer-v1-service.yaml \
  -f kube-manifests/04-stacklayer-gateway.yaml \
  -f kube-manifests/05-stacklayer-web-httproute.yaml

sleep 25
kubectl get gateway stacklayer-managed-gateway
kubectl get secretproviderclass,secret -n default
kubectl get httproute stacklayer-web-httproute
```

### 4. (Optional) Automate Public DNS via Azure DNS (`ClusterExternalDNS`)

> Skip this step if you do not manage a domain in Azure Public DNS—HTTPS verification in Step 5 still works via `curl --resolve`.

```bash
DNS_RG="stacklayer-aks-rg"
DNS_DOMAIN="stacklayer.cyou"
DNS_ZONE_ID=$(az network dns zone show --name "$DNS_DOMAIN" --resource-group "$DNS_RG" --query id -o tsv)

az role assignment create \
  --assignee-object-id "$MI_PRINCIPAL_ID" \
  --assignee-principal-type ServicePrincipal \
  --role "DNS Zone Contributor" \
  --scope "$DNS_ZONE_ID"

echo "Paste into kube-manifests/06-stacklayer-cluster-dns.yaml -> dnsZoneResourceIDs:"
echo "$DNS_ZONE_ID"
```

Update `dnsZoneResourceIDs` inside `kube-manifests/06-stacklayer-cluster-dns.yaml`, then apply and verify:

```bash
kubectl apply -f kube-manifests/06-stacklayer-cluster-dns.yaml
sleep 30
kubectl logs deploy/stacklayer-azure-dns-external-dns -n default --tail=10
az network dns record-set a list --resource-group "$DNS_RG" --zone-name "$DNS_DOMAIN" -o table
```

> **Single 2-vCPU Lab Node Sizing Fix:** If `stacklayer-azure-dns-external-dns` pauses in `Pending` (`Insufficient cpu`) on a constrained single-node `Standard_D2as_v4` cluster, apply `kube-manifests/07-stacklayer-gw-options.yaml` and attach it to `stacklayer-managed-gateway`:
> ```bash
> kubectl apply -f kube-manifests/07-stacklayer-gw-options.yaml
> kubectl patch gateway stacklayer-managed-gateway -n default --type merge -p '{"spec":{"infrastructure":{"parametersRef":{"group":"","kind":"ConfigMap","name":"stacklayer-gw-options"}}}}'
> ```

### 5. Verify Key Vault TLS Certificate & Live HTTPS Traffic

```bash
GATEWAY_IP=$(kubectl get gateway stacklayer-managed-gateway -o jsonpath='{.status.addresses[0].value}')

kubectl get secret kv-gw-cert-stacklayer-managed-gateway-https -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -subject -issuer
curl -sk --resolve "web.stacklayer.cyou:443:$GATEWAY_IP" "https://web.stacklayer.cyou/" | grep -oi "Web Ver:[0-9]" | head -n 1
curl -sk -o /dev/null -w "HTTPS Status: %{http_code} | Latency: %{time_total}s\n" --resolve "web.stacklayer.cyou:443:$GATEWAY_IP" "https://web.stacklayer.cyou/"
```

---

## 🧹 Cost Safeguards & Cleanup

Remove all Kubernetes lab resources before pausing or deleting your Azure infrastructure:

```bash
kubectl delete \
  -f kube-manifests/05-stacklayer-web-httproute.yaml \
  -f kube-manifests/04-stacklayer-gateway.yaml \
  -f kube-manifests/03-stacklayer-v1-service.yaml \
  -f kube-manifests/02-stacklayer-v1-deployment.yaml \
  -f kube-manifests/01-stacklayer-routing-sa.yaml

# Optional: Uncomment if you deployed ClusterExternalDNS or the 2-vCPU proxy sizing ConfigMap
# kubectl delete -f kube-manifests/06-stacklayer-cluster-dns.yaml
# kubectl delete -f kube-manifests/07-stacklayer-gw-options.yaml
```

### Option A: Pause AKS Compute Nodes (Recommended If Practicing Later Labs)

```bash
az aks stop --resource-group stacklayer-aks-rg --name stacklayer-aks-cluster
```

### Option B: Permanently Delete Resource Group (Zero Ongoing Cost)

```bash
az group delete --name stacklayer-aks-rg --yes --no-wait
```

---

## 🤝 Community & Support

* 💬 Have questions or run into an issue? Join the conversation in [GitHub Discussions](https://github.com/StackLayerOfficially/azure-aks-hands-on-labs/discussions).
* 🌐 Explore more hands-on cloud operations guides on [Stack Layer](https://stacklayer.blogspot.com/).

---

<div align="center">
  <h3>🌐 Automated Ingress, Passwordless Trust &amp; Resilient Routing</h3>
  <p><i>“Eliminate controller toil, automate every certificate, and route cloud-native traffic with precision.”</i></p>
  <br>
  <p>Built with ❤️ by the <b>Stack Layer Engineering Team</b></p>
</div>
