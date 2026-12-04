# Azure AKS AGIC Routing: External Application Gateway v2 and OWASP WAF

Welcome to the hands-on cloud operations lab by [Stack Layer](https://stacklayer.blogspot.com/).

In-cluster ingress proxies share CPU and memory with application containers while allowing malicious traffic inside the cluster boundary before inspection. In this enterprise cloud-security lab, you offload Layer-7 routing outside your AKS worker nodes onto **Azure Application Gateway v2 (`WAF_v2`)** managed by the **Application Gateway Ingress Controller (AGIC)** add-on (`ingress-appgw`), enforce **OWASP CRS 3.2** in active **Prevention** mode via `appgw.ingress.kubernetes.io/waf-policy-for-path`, expose **Prism Edition** (`stacklayer/kubernetes:nginx-v4`) directly to pod endpoint IPs, and verify perimeter `HTTP 403` blocking against SQL injection and XSS probes.

---

## 📖 Companion Blog Guide

For in-depth architectural diagrams, CoreDNS resolution packet walks, comparison tables, and Azure Portal visual verification, refer to our companion publication:

* Official Guide: [Azure AKS AGIC Routing: External Application Gateway v2 and OWASP WAF](https://stacklayer.blogspot.com/2026/12/azure-aks-agic-application-gateway-v2-owasp-waf-routing.html)

---

## 📁 Directory Structure

```text
22-aks-agic-application-gateway-v2-owasp-waf/
├── README.md                              # Lab architecture, live-verified WAF_v2 runbook & teardown guide
└── kube-manifests/
    ├── 01-stacklayer-v4-deployment.yaml   # Prism Edition (stacklayer/kubernetes:nginx-v4) 2-replica Deployment
    ├── 02-stacklayer-v4-service.yaml      # Internal ClusterIP Service backing Prism Edition pod endpoints
    └── 03-stacklayer-agic-ingress.yaml    # AGIC Ingress (azure-application-gateway) with OWASP WAF path policy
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

### Step 0: Pre-Flight Network & VNet CIDR Verification

Inspect your cluster's CNI plugin and VNet address space so your Application Gateway subnet (`10.225.0.0/24` on standard `10.224.0.0/12` VNets) allocates cleanly with zero IP overlap:

```bash
cd 22-aks-agic-application-gateway-v2-owasp-waf

RG="stacklayer-aks-rg"
CLUSTER="stacklayer-aks-cluster"

az aks show -g "$RG" -n "$CLUSTER" \
  --query "{Plugin:networkProfile.networkPlugin, Mode:networkProfile.networkPluginMode, NodeRG:nodeResourceGroup}" \
  -o table

NODE_RG=$(az aks show -g "$RG" -n "$CLUSTER" --query nodeResourceGroup -o tsv)

az network vnet list -g "$NODE_RG" \
  --query "[].{VNet:name, AddressSpace:addressSpace.addressPrefixes[0], ExistingSubnets:subnets[].addressPrefix}" \
  -o table
```

### Step 1: Deploy Prism Edition (`v4`) Workload & Internal Service

```bash
kubectl apply -f kube-manifests/01-stacklayer-v4-deployment.yaml
kubectl apply -f kube-manifests/02-stacklayer-v4-service.yaml
kubectl rollout status deployment/stacklayer-web-v4
kubectl get pods,svc -l app=stacklayer-web-v4
```

### Step 2: Create OWASP 3.2 WAF Policy (`Prevention` Mode)

```bash
WAF_POLICY_NAME="stacklayer-owasp-waf-policy"
LOCATION=$(az group show -n "$RG" --query location -o tsv)

az network application-gateway waf-policy create \
  --name "$WAF_POLICY_NAME" \
  --resource-group "$RG" \
  --location "$LOCATION" \
  --type OWASP \
  --version 3.2

az network application-gateway waf-policy policy-setting update \
  --resource-group "$RG" \
  --policy-name "$WAF_POLICY_NAME" \
  --mode Prevention \
  --state Enabled

WAF_POLICY_ID=$(az network application-gateway waf-policy show -g "$RG" -n "$WAF_POLICY_NAME" --query id -o tsv)
echo "WAF_POLICY_ID=$WAF_POLICY_ID"
```

### Step 3: Enable AGIC Add-On, Grant WAF RBAC & Upgrade SKU + Tier to `WAF_v2`

```bash
# 1. Enable managed AGIC add-on (provisions external stacklayer-appgw inside 10.225.0.0/24)
az aks enable-addons \
  --resource-group "$RG" \
  --name "$CLUSTER" \
  --addons ingress-appgw \
  --appgw-name stacklayer-appgw \
  --appgw-subnet-cidr 10.225.0.0/24

# 2. Grant AGIC Managed Identity Network Contributor on stacklayer-aks-rg
AGIC_PRINCIPAL_ID=$(az aks show -g "$RG" -n "$CLUSTER" --query addonProfiles.ingressApplicationGateway.identity.objectId -o tsv)
RG_ID=$(az group show -n "$RG" --query id -o tsv)

az role assignment create \
  --assignee-object-id "$AGIC_PRINCIPAL_ID" \
  --assignee-principal-type ServicePrincipal \
  --role "Network Contributor" \
  --scope "$RG_ID" \
  --only-show-errors

sleep 30

# 3. Atomically update BOTH sku.name & sku.tier to WAF_v2 and bind WAF Policy
az network application-gateway update \
  --resource-group "$NODE_RG" \
  --name stacklayer-appgw \
  --set sku.name=WAF_v2 sku.tier=WAF_v2 "firewallPolicy.id=$WAF_POLICY_ID"

kubectl get pods -n kube-system -l app=ingress-appgw
```

### Step 4: Expose Prism Edition (`v4`) via AGIC Ingress with Per-Path WAF

```bash
sed -i "s|REPLACE_WITH_WAF_POLICY_ID|${WAF_POLICY_ID}|g" kube-manifests/03-stacklayer-agic-ingress.yaml
kubectl apply -f kube-manifests/03-stacklayer-agic-ingress.yaml

sleep 45
kubectl get ingress stacklayer-agic-ingress
kubectl describe ingress stacklayer-agic-ingress | tail -n 10
kubectl logs -n kube-system deploy/ingress-appgw-deployment --tail=100 | grep -v "Forcing resync" | tail -n 10
```

### Step 5 & 6: Verify Direct Pod Routing (`Web Ver:4`) & OWASP `403` Perimeter Blocking

```bash
INGRESS_IP=$(kubectl get ingress stacklayer-agic-ingress -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
echo "Testing AGIC WAF_v2 Gateway on Public IP: $INGRESS_IP"

# 1. Confirm direct pod endpoints are Healthy in Application Gateway
az network application-gateway show-backend-health \
  --resource-group "$NODE_RG" \
  --name stacklayer-appgw \
  --query "backendAddressPools[0].backendHttpSettingsCollection[0].servers[].{PodEndpoint:address, Health:health}" \
  -o table

# 2. Confirm legitimate traffic passes (HTTP 200 + Web Ver:4)
curl -s -o /dev/null -w "Legitimate Request -> HTTP %{http_code}\n" "http://${INGRESS_IP}/"
curl -s "http://${INGRESS_IP}/" | grep -oi "Web Ver:[0-9]" | head -n 1

# 3. Confirm OWASP 3.2 Prevention blocks SQLi and XSS at the external gateway (HTTP 403)
curl -s -o /dev/null -w "SQL Injection Test -> HTTP %{http_code}\n" "http://${INGRESS_IP}/?id=1%20OR%201=1"
curl -s -o /dev/null -w "XSS Script Test    -> HTTP %{http_code}\n" "http://${INGRESS_IP}/?q=%3Cscript%3Ealert(1)%3C%2Fscript%3E"

# 4. Confirm zero attack requests reached Prism Edition pods
kubectl logs -l app=stacklayer-web-v4 --tail=5
```

---

## 🧹 Cost Safeguards & Cleanup

> **FinOps Note:** `Application Gateway WAF_v2` bills hourly independently of AKS node state. Always disable the AGIC add-on and delete `stacklayer-appgw` before pausing AKS nodes.

```bash
kubectl delete -f kube-manifests/03-stacklayer-agic-ingress.yaml --ignore-not-found
kubectl delete -f kube-manifests/02-stacklayer-v4-service.yaml --ignore-not-found
kubectl delete -f kube-manifests/01-stacklayer-v4-deployment.yaml --ignore-not-found

az aks disable-addons -g stacklayer-aks-rg -n stacklayer-aks-cluster --addons ingress-appgw

NODE_RG=$(az aks show -g stacklayer-aks-rg -n stacklayer-aks-cluster --query nodeResourceGroup -o tsv)
az network application-gateway delete -g "$NODE_RG" -n stacklayer-appgw --no-wait
az network application-gateway waf-policy delete -g stacklayer-aks-rg -n stacklayer-owasp-waf-policy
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
  <h3>🌐 Perimeter Security &amp; External Ingress on Azure AKS</h3>
  <p><i>“Stop threats at the cloud perimeter, route directly to healthy pods, and keep cluster compute focused strictly on workloads.”</i></p>
  <br>
  <p>Built with ❤️ by the <b>Stack Layer Engineering Team</b></p>
</div>
