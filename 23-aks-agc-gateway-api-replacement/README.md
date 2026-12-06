# Azure AKS Cloud-Native Routing: Deploy Application Gateway for Containers with Gateway API

Welcome to the hands-on cloud operations lab by [Stack Layer](https://stacklayer.blogspot.com/). In modern production Kubernetes environments, platform engineers need high-throughput external Layer 7 routing, sub-second canary cutovers, and declarative path rewriting without operating in-cluster ingress proxies or waiting on full appliance rebuilds. This lab deploys **Azure Application Gateway for Containers (AGC)** and the official **ALB Controller** (`oci://mcr.microsoft.com/application-lb/charts/alb-controller`) via passwordless Microsoft Entra Workload Identity to orchestrate multi-version traffic across **Genesis Core** (`v1`) and **Apex Edition** (`v5`) using native **Kubernetes Gateway API** (`v1`) manifests.

---

## 📖 Companion Blog Guide

For in-depth architectural diagrams, CoreDNS resolution packet walks, comparison tables, and Azure Portal visual verification, refer to our companion publication:

* Official Guide: [Azure AKS Cloud-Native Routing: Deploy Application Gateway for Containers with Gateway API](https://stacklayer.blogspot.com/2026/12/azure-aks-cloud-native-routing-application-gateway-containers-gateway-api.html)

---

## 📁 Directory Structure

```text
23-aks-agc-gateway-api-replacement/
├── README.md
└── kube-manifests/
    ├── 01-stacklayer-v1-deployment.yaml   # Genesis Core (v1) baseline web deployment (Web Ver:1)
    ├── 02-stacklayer-v1-service.yaml      # ClusterIP Service routing internally to Genesis Core pods
    ├── 03-stacklayer-v5-deployment.yaml   # Apex Edition (v5) canary release deployment (Web Ver:5)
    ├── 04-stacklayer-v5-service.yaml      # ClusterIP Service routing internally to Apex Edition pods
    ├── 05-stacklayer-alb.yaml             # Managed ApplicationLoadBalancer CRD provisioning Azure AGC
    ├── 06-stacklayer-agc-gateway.yaml     # Kubernetes Gateway API frontend bound to azure-alb-external
    └── 07-stacklayer-agc-httproute.yaml   # Gateway API HTTPRoute with /apex URLRewrite and 80/20 canary split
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

> **Note on Additional Tooling:** Application Gateway for Containers requires **Azure CNI / Overlay** (`kubenet` unsupported), **OIDC Issuer + Workload Identity**, and **Helm v3.8+** (pre-installed in Azure Cloud Shell; local workstations can install via the [Official Helm Installation Guide](https://helm.sh/docs/intro/install/)).

---

## 🚀 Execution Walkthrough

### Step-00: Pre-Flight Cluster Check & Provider Registration

```bash
# Verify Azure CLI, Helm v3, Azure CNI, OIDC Issuer, and Workload Identity
az version --output table
helm version --short
az aks show -g stacklayer-aks-rg -n stacklayer-aks-cluster \
  --query "{cni:networkProfile.networkPlugin, oidc:oidcIssuerProfile.enabled, wi:securityProfile.workloadIdentity.enabled}" -o table

# Register Microsoft.ServiceNetworking provider required for AGC
az provider register --namespace Microsoft.ServiceNetworking
az provider show --namespace Microsoft.ServiceNetworking --query "registrationState" -o tsv

# Inspect existing Gateway API CRDs and current VNet subnets
kubectl get crd gateways.gateway.networking.k8s.io
NODE_RG=$(az aks show -g stacklayer-aks-rg -n stacklayer-aks-cluster --query nodeResourceGroup -o tsv)
VNET_NAME=$(az network vnet list -g "$NODE_RG" --query "[0].name" -o tsv)
az network vnet subnet list -g "$NODE_RG" --vnet-name "$VNET_NAME" -o table
```

*If `oidc` or `wi` reports `null`/`False`, enable them first with `az aks update -g stacklayer-aks-rg -n stacklayer-aks-cluster --enable-oidc-issuer --enable-workload-identity`.*

---

### Step-01A: Provision ALB Workload Identity, Delegated Subnet & Scoped RBAC

```bash
CLUSTER_NAME="stacklayer-aks-cluster"
RESOURCE_GROUP="stacklayer-aks-rg"
LOCATION=$(az group show -n "$RESOURCE_GROUP" --query location -o tsv)
NODE_RG=$(az aks show -g "$RESOURCE_GROUP" -n "$CLUSTER_NAME" --query nodeResourceGroup -o tsv)
NODE_RG_ID=$(az group show -n "$NODE_RG" --query id -o tsv)
OIDC_ISSUER=$(az aks show -g "$RESOURCE_GROUP" -n "$CLUSTER_NAME" --query "oidcIssuerProfile.issuerUrl" -o tsv)

# 1. Create Entra Managed Identity for the ALB Controller
az identity create --resource-group "$RESOURCE_GROUP" --name azure-alb-identity --location "$LOCATION"
ALB_MI_CLIENT_ID=$(az identity show -g "$RESOURCE_GROUP" -n azure-alb-identity --query clientId -o tsv)
ALB_MI_PRINCIPAL_ID=$(az identity show -g "$RESOURCE_GROUP" -n azure-alb-identity --query principalId -o tsv)

# 2. Establish OIDC Federated Credential targeting azure-alb-system:alb-controller-sa
az identity federated-credential create \
  --name azure-alb-fic \
  --identity-name azure-alb-identity \
  --resource-group "$RESOURCE_GROUP" \
  --issuer "$OIDC_ISSUER" \
  --subject "system:serviceaccount:azure-alb-system:alb-controller-sa" \
  --audience "api://AzureADTokenExchange"

# 3. Create dedicated /24 subnet delegated to Microsoft.ServiceNetworking/trafficControllers
VNET_NAME=$(az network vnet list -g "$NODE_RG" --query "[0].name" -o tsv)
az network vnet subnet create \
  --resource-group "$NODE_RG" \
  --vnet-name "$VNET_NAME" \
  --name stacklayer-alb-subnet \
  --address-prefixes 10.226.0.0/24 \
  --delegations "Microsoft.ServiceNetworking/trafficControllers"

ALB_SUBNET_ID=$(az network vnet subnet show -g "$NODE_RG" --vnet-name "$VNET_NAME" --name stacklayer-alb-subnet --query id -o tsv)

# 4. Grant required least-privilege RBAC roles
sleep 15
az role assignment create --assignee-object-id "$ALB_MI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal --role "Reader" --scope "$NODE_RG_ID"
az role assignment create --assignee-object-id "$ALB_MI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal --role "AppGw for Containers Configuration Manager" --scope "$NODE_RG_ID"
az role assignment create --assignee-object-id "$ALB_MI_PRINCIPAL_ID" --assignee-principal-type ServicePrincipal --role "Network Contributor" --scope "$ALB_SUBNET_ID"
```

---

### Step-01B: Install Official MCR ALB Controller Helm Chart

> **Official Source Attribution:** Following the [Microsoft Learn Quickstart: Deploy Application Gateway for Containers ALB Controller](https://learn.microsoft.com/en-us/azure/application-gateway/for-containers/quickstart-deploy-application-gateway-for-containers-alb-controller), Microsoft distributes the controller exclusively via its official OCI Helm chart (`oci://mcr.microsoft.com/application-lb/charts/alb-controller`). Inspect `helm show chart` before installing for active versions.

```bash
sleep 30
helm show chart oci://mcr.microsoft.com/application-lb/charts/alb-controller | head -n 10

# Auto-detect existing Gateway API CRDs to prevent Helm ownership conflicts
if kubectl get crd gateways.gateway.networking.k8s.io -o name; then
  GW_CRD_FLAG="false"
  echo "Existing Gateway API CRDs detected: setting installGatewayApiCRDs=false"
else
  GW_CRD_FLAG="true"
  echo "No Gateway API CRDs found: Helm will install CRDs automatically"
fi

helm upgrade --install alb-controller oci://mcr.microsoft.com/application-lb/charts/alb-controller \
  --namespace azure-alb-system \
  --create-namespace \
  --set albController.namespace=azure-alb-system \
  --set albController.podIdentity.clientID="$ALB_MI_CLIENT_ID" \
  --set albController.installGatewayApiCRDs="$GW_CRD_FLAG"

# Verify two HA controller pods and accepted GatewayClass
kubectl get pods -n azure-alb-system
kubectl get gatewayclass azure-alb-external
```

---

### Step-02 & Step-03: Deploy Genesis Core (`v1`) and Apex Edition (`v5`) Backends

```bash
# Deploy Genesis Core (v1)
kubectl apply \
  -f kube-manifests/01-stacklayer-v1-deployment.yaml \
  -f kube-manifests/02-stacklayer-v1-service.yaml

# Deploy Apex Edition (v5)
kubectl apply \
  -f kube-manifests/03-stacklayer-v5-deployment.yaml \
  -f kube-manifests/04-stacklayer-v5-service.yaml

kubectl get pods,svc -l 'app in (stacklayer-v1,stacklayer-v5)'
```

---

### Step-04: Provision Application Gateway for Containers via `ApplicationLoadBalancer` CRD

```bash
# Inject your delegated subnet ARM ID cleanly and apply
sed -i "s|REPLACE_WITH_ALB_SUBNET_ID|${ALB_SUBNET_ID}|g" kube-manifests/05-stacklayer-alb.yaml
kubectl apply -f kube-manifests/05-stacklayer-alb.yaml

# Poll every 15s until DEPLOYMENT reports True (~5-7 minutes)
until kubectl get applicationloadbalancer stacklayer-agc-alb -n default --no-headers | grep -q "True"; do
  echo "Provisioning Azure AGC... checking again in 15s"
  sleep 15
done

kubectl get applicationloadbalancer stacklayer-agc-alb -o wide
```

---

### Step-05: Bind Gateway API `Gateway`, `URLRewrite` (`/apex`) & 80/20 Canary Split (`/`)

```bash
kubectl apply \
  -f kube-manifests/06-stacklayer-agc-gateway.yaml \
  -f kube-manifests/07-stacklayer-agc-httproute.yaml

kubectl wait --for=condition=Programmed=true gateway/stacklayer-agc-gateway -n default --timeout=180s
kubectl get gateway stacklayer-agc-gateway

AGC_FQDN=$(kubectl get gateway stacklayer-agc-gateway -n default -o jsonpath='{.status.addresses[0].value}')
echo "AGC Live Endpoint: http://$AGC_FQDN"

# Verify /apex URLRewrite routes cleanly to Apex Edition (Web Ver:5)
curl -s "http://$AGC_FQDN/apex" | grep -oi "Web Ver:[0-9]" | head -n 1

# Sample 10 requests on root / to verify 80/20 canary distribution
for i in $(seq 1 10); do
  curl -s "http://$AGC_FQDN/" | grep -oi "Web Ver:[0-9]" | head -n 1
done
```

---

### Step-06: Live Zero-Downtime Cutover to 100% Apex Edition (`v5`) & Verify

```bash
kubectl patch httproute stacklayer-agc-httproute -n default \
  --type='json' \
  -p='[{"op": "replace", "path": "/spec/rules/1/backendRefs", "value": [{"name": "stacklayer-v5-svc", "port": 80, "weight": 100}]}]'

# Confirm immediate data-plane convergence across 5 consecutive requests
sleep 3
for i in $(seq 1 5); do
  curl -s "http://$AGC_FQDN/" | grep -oi "Web Ver:[0-9]" | head -n 1
done

curl -s -o /dev/null -w "AGC Status: %{http_code} | Total Latency: %{time_total}s\n" "http://$AGC_FQDN/"
```

Open `http://<YOUR-AGC-FQDN>/` in a browser to inspect the live **Apex Edition (`Web Ver:5`)** portal served directly by Azure Application Gateway for Containers.

---

## 🧹 Cost Safeguards & Cleanup

> **Important Ordering Safeguard:** Delete `HTTPRoute` and `Gateway` first, then delete `05-stacklayer-alb.yaml` (~6–10 minutes while Azure ARM removes the cloud AGC instance and subnet association) *before* uninstalling `alb-controller` so no orphaned billed AGC resources remain.

```bash
# 1. Remove HTTPRoute and Gateway first
kubectl delete -f kube-manifests/07-stacklayer-agc-httproute.yaml -f kube-manifests/06-stacklayer-agc-gateway.yaml --ignore-not-found
sleep 10

# 2. Delete ApplicationLoadBalancer CRD (~6-10 mins while Azure ARM deletes cloud AGC)
kubectl delete -f kube-manifests/05-stacklayer-alb.yaml --ignore-not-found

# 3. Remove application workloads
kubectl delete \
  -f kube-manifests/04-stacklayer-v5-service.yaml \
  -f kube-manifests/03-stacklayer-v5-deployment.yaml \
  -f kube-manifests/02-stacklayer-v1-service.yaml \
  -f kube-manifests/01-stacklayer-v1-deployment.yaml \
  --ignore-not-found

# 4. Uninstall ALB Controller Helm release, namespace, and GatewayClass
helm uninstall alb-controller -n azure-alb-system
kubectl delete ns azure-alb-system --ignore-not-found
kubectl delete gatewayclass azure-alb-external --ignore-not-found

# 5. Clean up delegated subnet and Entra Managed Identity (skip if running Option B full RG delete)
NODE_RG=$(az aks show -g stacklayer-aks-rg -n stacklayer-aks-cluster --query nodeResourceGroup -o tsv)
VNET_NAME=$(az network vnet list -g "$NODE_RG" --query "[0].name" -o tsv)
az network vnet subnet delete -g "$NODE_RG" --vnet-name "$VNET_NAME" --name stacklayer-alb-subnet
az identity delete -g stacklayer-aks-rg -n azure-alb-identity
```

### Option A: Pause Cluster Nodes (Recommended If Practicing Later Labs)

```bash
az aks stop --resource-group stacklayer-aks-rg --name stacklayer-aks-cluster
```

### Option B: Complete Deletion (Zero Ongoing Cost)

```bash
az group delete --name stacklayer-aks-rg --yes --no-wait
```

---

## 🤝 Community & Support

* 💬 Have questions or run into an issue? Join the conversation in [GitHub Discussions](https://github.com/StackLayerOfficially/azure-aks-hands-on-labs/discussions).
* 🌐 Explore more hands-on cloud operations guides on [Stack Layer](https://stacklayer.blogspot.com/).

<div align="center">
  <h3>🌐 Built for Cloud-Native Speed &amp; Declarative Precision</h3>
  <p><i>“Decouple infrastructure from traffic intent—let Kubernetes Gateway API steer every packet effortlessly at cloud scale.”</i></p>
  <br>
  <p>Built with ❤️ by the <b>Stack Layer Engineering Team</b></p>
</div>
