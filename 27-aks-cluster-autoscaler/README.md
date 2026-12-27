# Automatically Scale Azure AKS Worker Nodes with Cluster Autoscaler

Welcome to the hands-on cloud operations lab by [Stack Layer](https://stacklayer.blogspot.com/).

Fixed-size Kubernetes node pools leave teams choosing between stalled `Pending` pods during traffic spikes and idle virtual machines draining cloud spend overnight. In this lab, you will enable the managed **Azure AKS Cluster Autoscaler**, configure safe `--min-count` and `--max-count` boundaries, tune scale-down profile timers for verification, inspect live decisions inside `cluster-autoscaler-status`, and trigger a full automated scale-up (`1 → 2` nodes) and scale-down (`2 → 1` node) cycle.

---

## 📖 Companion Blog Guide

For in-depth architectural diagrams, CoreDNS resolution packet walks, comparison tables, and Azure Portal visual verification, refer to our companion publication:

* Official Guide: [Azure AKS Cluster Autoscaler: Automatically Scale Worker Nodes Under Demand](https://stacklayer.blogspot.com/2026/12/azure-aks-cluster-autoscaler-scale-worker-nodes.html)

---

## 📁 Directory Structure

```text
27-aks-cluster-autoscaler/
├── README.md
└── kube-manifests/
    ├── 01-stacklayer-ca-namespace.yaml    # Isolated namespace for Cluster Autoscaler lab workloads
    └── 02-stacklayer-ca-deployment.yaml   # Genesis Core (v1) Deployment with explicit CPU/memory requests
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

### Step-01: Inspect Node Pool Quota & Enable Cluster Autoscaler

Inspect your existing node pool details and regional vCPU quota before enabling autoscaling (`1` to `2` nodes):

```bash
# Check node pool name, VM SKU, and current autoscaler state
az aks nodepool list \
  --resource-group stacklayer-aks-rg \
  --cluster-name stacklayer-aks-cluster \
  --query "[].{Name:name,Mode:mode,VMSize:vmSize,Count:count,AutoScale:enableAutoScaling,Min:minCount,Max:maxCount}" \
  --output table

# Check regional vCPU quota (replace eastus if your cluster uses another region)
az vm list-usage --location eastus --output table | grep -E "Name|Total Regional vCPUs|Standard DSv3|Standard BS"

# Enable Cluster Autoscaler (use --update-cluster-autoscaler if AutoScale is already True)
az aks nodepool update \
  --resource-group stacklayer-aks-rg \
  --cluster-name stacklayer-aks-cluster \
  --name nodepool1 \
  --enable-cluster-autoscaler \
  --min-count 1 \
  --max-count 2 \
  --output none

# Re-print the updated node pool table cleanly
az aks nodepool list \
  --resource-group stacklayer-aks-rg \
  --cluster-name stacklayer-aks-cluster \
  --query "[].{Name:name,Mode:mode,VMSize:vmSize,Count:count,AutoScale:enableAutoScaling,Min:minCount,Max:maxCount}" \
  --output table
```

### Step-02: Tune the Cluster Autoscaler Profile

Shorten the default `10m` cooldown timers to `2m` temporarily so you can observe scale-down quickly, and inspect the live status ConfigMap:

```bash
# Temporarily tighten scale-down cooldowns to 2 minutes
az aks update \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --cluster-autoscaler-profile \
    scan-interval=10s \
    scale-down-delay-after-add=2m \
    scale-down-unneeded-time=2m \
    scale-down-utilization-threshold=0.5 \
  --output none

# Inspect the full cluster-autoscaler-status ConfigMap
kubectl -n kube-system get configmap cluster-autoscaler-status -o yaml
```

### Step-03: Deploy the Dedicated Namespace & Workload

Deploy the isolated `stacklayer-autoscale` namespace and the `stacklayer-ca-app` Deployment (`stacklayer/kubernetes:nginx-v1`, *Genesis Core / `Web Ver:1`*) with explicit `450m` CPU / `256Mi` memory requests:

```bash
# Create the namespace and baseline 1-replica Deployment
kubectl apply -f kube-manifests/01-stacklayer-ca-namespace.yaml
kubectl apply -f kube-manifests/02-stacklayer-ca-deployment.yaml

# Confirm the baseline pod is running on Node #1
kubectl get pods -n stacklayer-autoscale -o wide
```

### Step-04: Trigger Real Scale-Up (`Pending` Pods → New Node)

Scale the Deployment to **5 replicas** (`2250m` CPU requested) to exceed Node #1's allocatable capacity and trigger automatic VM provisioning:

```bash
# Trigger Pending pods
kubectl scale deployment stacklayer-ca-app -n stacklayer-autoscale --replicas=5

# Observe Pending pods and TriggeredScaleUp event
kubectl get pods -n stacklayer-autoscale
kubectl get events -n stacklayer-autoscale --sort-by='.lastTimestamp' | tail -n 10

# Wait ~2-4 minutes for Node #2 to join (AKS Kubernetes v1.36.x), then verify
kubectl get nodes
kubectl get pods -n stacklayer-autoscale -o wide
kubectl -n kube-system get configmap cluster-autoscaler-status -o yaml | grep -A 8 "clusterWide:"
```

### Step-05: Trigger Safe Scale-Down & Restore Default Profile

Scale back down to **1 replica**, confirm Node #2 drains and terminates automatically, and explicitly restore Azure's production `10m` defaults:

```bash
# Scale back to 1 replica
kubectl scale deployment stacklayer-ca-app -n stacklayer-autoscale --replicas=1

# Wait ~3-5 minutes, then verify scale-down status and node count
kubectl -n kube-system get configmap cluster-autoscaler-status -o yaml | grep -A 8 "clusterWide:"
kubectl get nodes

# Restore production Cluster Autoscaler profile defaults
az aks update \
  --resource-group stacklayer-aks-rg \
  --name stacklayer-aks-cluster \
  --cluster-autoscaler-profile \
    scan-interval=10s \
    scale-down-delay-after-add=10m \
    scale-down-unneeded-time=10m \
    scale-down-utilization-threshold=0.5 \
  --output none
```

> **System Pool Note:** On a `System` pool (`nodepool1`), if a `kube-system` pod (or a pod using local `emptyDir` storage) lands on Node #2 during scale-up, Cluster Autoscaler may temporarily hold Node #2 open (`ScaleDown: NoCandidates` / `pod is not safe to evict`). Check `kubectl get pods -A -o wide --field-selector spec.nodeName=<node-2-name>` to inspect.

---

## 🧹 Cost Safeguards & Cleanup

Remove the lab namespace (and optionally disable Cluster Autoscaler on `nodepool1`):

```bash
# Delete the lab namespace and workload
kubectl delete namespace stacklayer-autoscale

# Optional: disable Cluster Autoscaler on nodepool1
az aks nodepool update \
  --resource-group stacklayer-aks-rg \
  --cluster-name stacklayer-aks-cluster \
  --name nodepool1 \
  --disable-cluster-autoscaler \
  --output none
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
  <h3>🌐 Elastic Infrastructure Built on Predictable Guardrails</h3>
  <p><i>“True cloud elasticity pairs automated node expansion with disciplined resource requests and safe scale-down boundaries.”</i></p>
  <br>
  <p>Built with ❤️ by the <b>Stack Layer Engineering Team</b></p>
</div>
