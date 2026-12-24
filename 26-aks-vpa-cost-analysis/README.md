# Rightsize Workloads and Track Namespace Spend on Azure AKS with VPA and Cost Analysis

Welcome to the hands-on cloud operations lab by [Stack Layer](https://stacklayer.blogspot.com/).

Over-provisioned CPU and memory requests quietly waste compute capacity across Kubernetes clusters—leaving nodes looking full while actual utilization sits idle. At the same time, shared clusters make it hard to see which team or namespace drives monthly cloud spend. In this lab, you will enable the managed **Azure AKS Vertical Pod Autoscaler (VPA)** add-on to gather live usage recommendations (`Off` mode), enforce automated pod rightsizing (`Recreate` mode), and enable **AKS Cost Analysis** to surface namespace-level spend inside the Azure Portal.

---

## 📖 Companion Blog Guide

For in-depth architectural diagrams, CoreDNS resolution packet walks, comparison tables, and Azure Portal visual verification, refer to our companion publication:

* Official Guide: [Azure AKS Vertical Pod Autoscaler (VPA) and Cost Analysis: Rightsize Workloads](https://stacklayer.blogspot.com/2026/12/azure-aks-vertical-pod-autoscaler-vpa-cost-analysis.html)

---

## 📁 Directory Structure

```text
26-aks-vpa-cost-analysis/
├── README.md
└── kube-manifests/
    ├── 01-stacklayer-finops-namespace.yaml   # Isolated FinOps namespace with cost-center labels
    ├── 02-stacklayer-vpa-deployment.yaml     # 2-replica Genesis Core (v1) workload with oversized requests
    ├── 03-stacklayer-vpa-recommender.yaml    # Safe advisory-only VPA policy (updateMode: "Off")
    └── 04-stacklayer-vpa-recreate.yaml       # Automated rightsizing VPA policy (updateMode: "Recreate")
```

---

## 📋 Prerequisites

* An active **Azure Subscription** (Free Trial, Student Credits, or Pay-As-You-Go).
* A running **Azure AKS Cluster** (provisioned as shown in [Deploy Your First Containerized App on Azure Kubernetes Service (AKS)](https://stacklayer.blogspot.com/2026/08/azure-aks-tutorial-deploy-first-app.html)).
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

## ⚙️ Lab Execution Steps

> **Note:** `az aks show --query "sku.tier"` prints **`Free`** by default even on Pay-As-You-Go subscriptions—it reflects the AKS control-plane SLA tier (`Free` = $0/hr, `Standard` = ~$0.10/hr, `Premium` = LTS). **VPA** works on all tiers; **AKS Cost Analysis** requires the **`Standard`** or **`Premium`** tier.

### Step-01: Inspect Cluster Tier & Enable Managed VPA Add-On

Check your current AKS tier and add-on state, then enable the managed Vertical Pod Autoscaler:

```bash
# Check control-plane tier and current add-on status
az aks show \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --query "{Name:name,Location:location,Tier:sku.tier,VPA:workloadAutoScalerProfile.verticalPodAutoscaler.enabled,CostAnalysis:metricsProfile.costAnalysis.enabled}" \
  --output table

# Check regional vCPU quota availability (optional)
az vm list-usage --location eastus --output table | grep -E "Name|Standard DSv3|Standard BS"

# Enable managed VPA add-on
az aks update \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --enable-vpa

# Confirm VPA system pods are running in kube-system
kubectl get pods -n kube-system | grep vpa
```

### Step-02: Deploy the FinOps Namespace & Oversized Workload

Deploy the isolated `stacklayer-finops` namespace and a **2-replica** `stacklayer/kubernetes:nginx-v1` (*Genesis Core / `Web Ver:1`*) Deployment with intentionally oversized requests (`500m` CPU / `512Mi` memory, limits `1` CPU / `1Gi` memory):

> **Why `replicas: 2`?** AKS's managed `vpa-updater` defaults to `--min-replicas=2` to protect single-pod workloads from availability drops during eviction.

```bash
# Create the labeled FinOps namespace and oversized 2-replica Deployment
kubectl apply -f kube-manifests/01-stacklayer-finops-namespace.yaml
kubectl apply -f kube-manifests/02-stacklayer-vpa-deployment.yaml

# Wait for both pods to reach Running state
kubectl get pods -n stacklayer-finops

# Inspect initial oversized CPU and memory requests on both pods
kubectl get pod -n stacklayer-finops -l app=stacklayer-vpa-app \
  -o jsonpath="{range .items[*]}{.metadata.name}{' => '}{.spec.containers[0].resources}{'\n'}{end}"
```

### Step-03: Inspect Safe VPA Recommendations (`updateMode: "Off"`)

Apply the advisory-only VPA policy and review calculated target requests without evicting running pods:

```bash
# Apply VPA in recommendation-only mode (no pod restarts)
kubectl apply -f kube-manifests/03-stacklayer-vpa-recommender.yaml

# Wait briefly for vpa-recommender to calculate initial targets
kubectl get vpa -n stacklayer-finops
kubectl describe vpa stacklayer-vpa -n stacklayer-finops
```

### Step-04: Enable Automated Rightsizing (`updateMode: "Recreate"`)

Switch the existing `stacklayer-vpa` resource to `Recreate` mode so `vpa-updater` evicts oversized pods and `vpa-admission-controller` injects rightsized values at pod creation time:

```bash
# Switch VPA policy to Recreate mode
kubectl apply -f kube-manifests/04-stacklayer-vpa-recreate.yaml

# Wait ~30-60 seconds, then verify brand-new pod names and fresh AGE
kubectl get pods -n stacklayer-finops

# Confirm injected rightsized resources (expected: 25m/64Mi requests, 50m/128Mi limits)
kubectl get pod -n stacklayer-finops -l app=stacklayer-vpa-app \
  -o jsonpath="{range .items[*]}{.metadata.name}{' => '}{.spec.containers[0].resources}{'\n'}{end}"
```

### Step-05: Enable AKS Cost Analysis & Verify Agent Health

Upgrade the cluster control-plane tier to `Standard` (if currently `Free`) and enable the Cost Analysis add-on:

```bash
# Upgrade control-plane tier (if needed) and enable AKS Cost Analysis
az aks update \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --tier standard \
  --enable-cost-analysis

# Confirm the cost-analysis-agent pod is healthy (3/3 containers Running)
kubectl get pods -n kube-system | grep cost-analysis
```

Open the Azure Portal view:
`Azure Portal → Kubernetes services → stacklayer-aks-cluster → Cost analysis` *(top-level menu item directly below **Microsoft Defender for Cloud**, not inside **Monitoring**)*.

> **First-Time Ingestion Delay:** Azure Cost Management reconciliation takes up to **24 hours** after enabling the add-on. Seeing *"No cost data to show... please make sure you have selected the correct filters"* immediately after activation is normal.

---

## 🧹 Cost Safeguards & Cleanup

First, delete the lab namespace, disable both add-ons, and optionally revert the AKS control-plane tier back to `Free` (`$0/hr`):

```bash
# Delete the FinOps namespace and all workload/VPA resources
kubectl delete namespace stacklayer-finops

# Disable Cost Analysis and VPA add-ons
az aks update \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --disable-cost-analysis \
  --disable-vpa

# Optional: revert control-plane SLA tier back to Free ($0/hr)
az aks update \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --tier free
```

Then choose your preferred cluster teardown option:

### Option A: Pause Cluster Nodes (Recommended If Practicing Later Labs)

```bash
az aks stop --resource-group stacklayer-aks-rg --name stacklayer-aks-cluster
```

### Option B: Complete Deletion (Zero Cost)

```bash
az group delete --name stacklayer-aks-rg --yes --no-wait
```

---

## 🤝 Community & Support

* 💬 Have questions or run into an issue? Join the conversation in [GitHub Discussions](https://github.com/StackLayerOfficially/azure-aks-hands-on-labs/discussions).
* 🌐 Explore more hands-on cloud operations guides on [Stack Layer](https://stacklayer.blogspot.com/).

---

<div align="center">
  <h3>🌐 Engineer Leaner, Smarter Kubernetes Capacity</h3>
  <p><i>“Precision in resource requests turns cloud infrastructure from an unpredictable expense into a disciplined engineering advantage.”</i></p>
  <br>
  <p>Built with ❤️ by the <b>Stack Layer Engineering Team</b></p>
</div>
