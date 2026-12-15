# Azure AKS Production Clusters with Azure CLI: Node Pools, Node Selectors & Spot FinOps

Welcome to the hands-on cloud operations lab by [Stack Layer](https://stacklayer.blogspot.com/).

In production Kubernetes environments, co-locating core cluster controllers (`coredns`, `metrics-server`), steady-state customer microservices, and interruptible batch workloads on a single shared VM pool creates noisy-neighbor instability and unnecessary cloud spend. This lab provisions a multi-pool **Azure Kubernetes Service (AKS)** architecture via **Azure CLI**, enforces strict isolation with `CriticalAddonsOnly` node taints, targets On-Demand User pools via `nodeSelector`, and slashes compute costs up to 90% using Azure Spot VM pools paired with Kubernetes `tolerations`.

---

## 📖 Companion Blog Guide

For in-depth architectural diagrams, CoreDNS resolution packet walks, comparison tables, and Azure Portal visual verification, refer to our companion publication:

* Official Guide: [Azure AKS Production Clusters with Azure CLI: Node Pools, Node Selectors & Spot FinOps](https://stacklayer.blogspot.com/2026/12/azure-aks-cli-node-pools-node-selectors-spot-finops.html)

---

## 📁 Directory Structure

```text
24-aks-cli-nodepools-spot-finops/
├── README.md                                       # Complete CLI multi-pool & Spot FinOps runbook
└── kube-manifests/
    ├── 01-stacklayer-user-web-deployment.yaml      # Genesis Core (v1) Deployment pinned to On-Demand User pool
    ├── 02-stacklayer-user-web-service.yaml         # Public LoadBalancer Service for Genesis Core on userpool
    ├── 03-stacklayer-spot-web-deployment.yaml      # Velocity Edition (v2) Deployment with Spot nodeSelector & toleration
    └── 04-stacklayer-spot-web-service.yaml         # Public LoadBalancer Service for Velocity Edition on spotpool
```

---

## 📋 Prerequisites

* An active **Azure Subscription** (Free Trial, Student Credits, or Pay-As-You-Go) with at least **8 vCPUs** available in your target region (`4` System + `2` User + `2` Spot).
* A running **Azure AKS Cluster** (provisioned as shown in [Deploy Your First Containerized App on Azure Kubernetes Service (AKS)](https://stacklayer.blogspot.com/2026/08/azure-aks-tutorial-deploy-first-app.html)) — *or delete any idle sandbox cluster inside `stacklayer-aks-rg` and provision fresh from scratch in Step 1 below*.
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

## 🏗️ Multi-Pool Architecture Overview

| Node Pool Name | Mode | VM SKU Baseline | Taint / Scheduling Guard | Target Workloads |
| :--- | :--- | :--- | :--- | :--- |
| **`syspool`** | `System` | `Standard_D4s_v3` (>= 4 vCPU, 4 GB RAM) | `CriticalAddonsOnly=true:NoSchedule` | CoreDNS, `metrics-server`, tunnel agents |
| **`userpool`** | `User` | `Standard_D2s_v3` (On-Demand) | Labels: `role=user workload=general` | `stacklayer/kubernetes:nginx-v1` (**Genesis Core**) |
| **`spotpool`** | `User` | `Standard_D2s_v3` (`--priority Spot`) | Auto taint: `kubernetes.azure.com/scalesetpriority=spot:NoSchedule` | `stacklayer/kubernetes:nginx-v2` (**Velocity Edition**) |

> **Official Microsoft Learn References:**
> * System Node Pools: [https://learn.microsoft.com/azure/aks/use-system-pools](https://learn.microsoft.com/azure/aks/use-system-pools)
> * Spot Virtual Machine Node Pools: [https://learn.microsoft.com/azure/aks/spot-node-pool](https://learn.microsoft.com/azure/aks/spot-node-pool)

---

## 🚀 Step-by-Step Deployment Runbook

### Step 1: Provision the Cluster with a Compliant System Pool (`syspool`)

```bash
# Register AKS provider and verify regional quota
az provider register --namespace Microsoft.ContainerService
az vm list-usage --location eastus --query "[?contains(name.value, 'cores') || contains(name.value, 'DSv3')].{Quota:name.localizedValue, Used:currentValue, Limit:limit}" --output table

# Create resource group and Free-tier AKS cluster with dedicated System pool
az group create --name stacklayer-aks-rg --location eastus

az aks create \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --tier free \
  --nodepool-name syspool \
  --node-vm-size Standard_D4s_v3 \
  --node-count 1 \
  --nodepool-labels role=system \
  --generate-ssh-keys

# Retrieve kubeconfig credentials
az aks get-credentials \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --overwrite-existing
```

### Step 2: Lock Down `syspool` & Add Dedicated On-Demand `userpool`

```bash
# Prevent regular application pods from landing on System nodes
az aks nodepool update \
  --resource-group stacklayer-aks-rg \
  --cluster-name stacklayer-aks-cluster \
  --name syspool \
  --node-taints CriticalAddonsOnly=true:NoSchedule

# Add On-Demand User node pool
az aks nodepool add \
  --resource-group stacklayer-aks-rg \
  --cluster-name stacklayer-aks-cluster \
  --name userpool \
  --mode User \
  --node-vm-size Standard_D2s_v3 \
  --node-count 1 \
  --labels role=user workload=general
```

### Step 3: Add the FinOps Spot Node Pool (`spotpool`)

```bash
# Add Spot VM User pool (automatically labeled and tainted by AKS)
az aks nodepool add \
  --resource-group stacklayer-aks-rg \
  --cluster-name stacklayer-aks-cluster \
  --name spotpool \
  --priority Spot \
  --eviction-policy Delete \
  --spot-max-price -1 \
  --mode User \
  --node-vm-size Standard_D2s_v3 \
  --node-count 1 \
  --labels role=spot workload=batch

# Verify node labels and taints across all three pools
kubectl get nodes -L agentpool,kubernetes.azure.com/scalesetpriority,workload
kubectl describe nodes | grep -E "Name:|Taints:"
```

### Step 4: Deploy Genesis Core (`v1`) to `userpool` & Velocity Edition (`v2`) to `spotpool`

```bash
# Deploy On-Demand User Pool Workload (nodeSelector only)
kubectl apply -f kube-manifests/01-stacklayer-user-web-deployment.yaml
kubectl apply -f kube-manifests/02-stacklayer-user-web-service.yaml

# Deploy Spot FinOps Pool Workload (nodeSelector + Spot Toleration)
kubectl apply -f kube-manifests/03-stacklayer-spot-web-deployment.yaml
kubectl apply -f kube-manifests/04-stacklayer-spot-web-service.yaml
```

### Step 5: Verify Node Placement & Live HTTP Endpoints

```bash
# Confirm pod-to-node isolation across syspool, userpool, and spotpool
kubectl get pods --all-namespaces -o wide | grep -E "coredns|stacklayer"

# Fetch LoadBalancer Public IPs and verify rendered editions
USER_IP=$(kubectl get svc stacklayer-user-web-service -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
SPOT_IP=$(kubectl get svc stacklayer-spot-web-service -o jsonpath='{.status.loadBalancer.ingress[0].ip}')

echo "User Pool Endpoint (Genesis Core): http://$USER_IP"
curl -s "http://$USER_IP" | grep -oi "Web Ver:[0-9]" | head -n 1

echo "Spot Pool Endpoint (Velocity Edition): http://$SPOT_IP"
curl -s "http://$SPOT_IP" | grep -oi "Web Ver:[0-9]" | head -n 1
```

Expected output:

```text
User Pool Endpoint (Genesis Core): http://<USER_IP>
Web Ver:1
Spot Pool Endpoint (Velocity Edition): http://<SPOT_IP>
Web Ver:2
```

---

## 🧹 Cost Safeguards & Cleanup

Protect your Azure balance immediately once verification is complete:

### Option A: Pause Cluster Nodes (Keep Configuration for Next Lab)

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

---

<div align="center">
  <h3>🌐 Precision Scheduling Meets Cloud FinOps</h3>
  <p><i>“Resilient platforms isolate control, guarantee mission-critical lanes, and turn surplus cloud capacity into pure architectural leverage.”</i></p>
  <br>
  <p>Built with ❤️ by the <b>Stack Layer Engineering Team</b></p>
</div>
