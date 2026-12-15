# Azure AKS Horizontal Pod Autoscaler (HPA): Autoscale Workloads Under Real Load with k6

Welcome to the hands-on cloud operations lab by [Stack Layer](https://stacklayer.blogspot.com/).

Static pod replica counts force teams to choose between overpaying for idle compute overnight or suffering timeouts during unexpected traffic spikes. This lab deploys **Genesis Core (`stacklayer/kubernetes:nginx-v1`)** with explicit CPU/memory requests and readiness probes, attaches a modern **`autoscaling/v2` Horizontal Pod Autoscaler (HPA)** with anti-thrashing stabilization windows, drives 100 concurrent virtual users with **Grafana `k6`**, and validates real-time scale-out (`1 -> 5`) and cool-down scale-in on **Azure Kubernetes Service (AKS)**.

---

## 📖 Companion Blog Guide

For in-depth architectural diagrams, CoreDNS resolution packet walks, comparison tables, and Azure Portal visual verification, refer to our companion publication:

* Official Guide: [Azure AKS Horizontal Pod Autoscaler (HPA): Autoscale Workloads Under Real Load with k6](https://stacklayer.blogspot.com/2026/12/azure-aks-horizontal-pod-autoscaler-hpa-real-load-k6.html)

---

## 📁 Directory Structure

```text
25-aks-hpa-autoscaling-load-test/
├── README.md                                        # Complete HPA autoscaling & k6 load-testing runbook
├── load-test.js                                     # Grafana k6 multi-stage virtual user stress script
└── kube-manifests/
    ├── 01-stacklayer-hpa-web-deployment.yaml        # Genesis Core (v1) Deployment with 20m CPU requests & readiness probe
    ├── 02-stacklayer-hpa-web-service.yaml           # Public Azure LoadBalancer Service across autoscaled pods
    └── 03-stacklayer-web-hpa.yaml                   # HorizontalPodAutoscaler (autoscaling/v2) policy & behavior rules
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

## 🏗️ HPA Policy & Telemetry Architecture

| Parameter | Configuration | Purpose |
| :--- | :--- | :--- |
| **API Version** | `autoscaling/v2` | Enables multi-metric targets (CPU + Memory) and fine-grained `behavior` tuning |
| **Metrics Provider** | Built-in `metrics-server` (`kube-system`) | Scrapes container CPU/memory from kubelets every 15 seconds |
| **Container Baseline** | `requests.cpu: 20m`, `requests.memory: 64Mi` | Mandatory denominator used by HPA percentage utilization math |
| **Replica Boundaries** | `minReplicas: 1`, `maxReplicas: 5` | Guarantees high availability baseline while capping runaway scale-out |
| **Scale-Up / Down Behavior** | `scaleUp: 0s` window / `scaleDown: 60s` window | Immediate spike reaction (`+2 pods/15s`), anti-thrashing cool-down (`-1 pod/15s`) |

> **Official References:**
> * Microsoft Learn — Autoscale Pods on AKS: [https://learn.microsoft.com/azure/aks/tutorial-scale](https://learn.microsoft.com/azure/aks/tutorial-scale)
> * Grafana k6 Official Installation Docs & Releases: [https://grafana.com/docs/k6/latest/set-up/install-k6/](https://grafana.com/docs/k6/latest/set-up/install-k6/) | [https://github.com/grafana/k6/releases](https://github.com/grafana/k6/releases)

---

## 🚀 Step-by-Step Deployment Runbook

### Step 1: Verify Metrics Server & Install Grafana k6

```bash
# Confirm AKS built-in Metrics Server is reporting node usage
kubectl get deployment metrics-server -n kube-system
kubectl top nodes

# Install Grafana k6 (choose your OS or Azure Cloud Shell):
# macOS:    brew install k6
# Windows:  winget install k6 --source winget
# Cloud Shell / User-Space Linux (no sudo required):
K6_TAG=$(curl -s https://api.github.com/repos/grafana/k6/releases/latest | grep -o '"tag_name": *"[^"]*"' | cut -d'"' -f4)
K6_VER=${K6_TAG#v}
mkdir -p ~/.local/bin
curl -fsSL -o /tmp/k6.tar.gz "https://github.com/grafana/k6/releases/download/${K6_TAG}/k6-v${K6_VER}-linux-amd64.tar.gz"
tar -xzf /tmp/k6.tar.gz -C /tmp
mv "/tmp/k6-v${K6_VER}-linux-amd64/k6" ~/.local/bin/k6
export PATH="$HOME/.local/bin:$PATH"

k6 version
```

### Step 2: Deploy Genesis Core (`v1`), Service & HPA Policy

```bash
# Deploy workload, LoadBalancer Service, and autoscaling/v2 HPA
kubectl apply -f kube-manifests/01-stacklayer-hpa-web-deployment.yaml
kubectl apply -f kube-manifests/02-stacklayer-hpa-web-service.yaml
kubectl apply -f kube-manifests/03-stacklayer-web-hpa.yaml

# Wait ~30s for initial Metrics Server scrape and inspect baseline HPA state
sleep 30
kubectl get hpa stacklayer-web-hpa
kubectl get svc stacklayer-hpa-web-service
```

### Step 3: Run Live k6 Stress Test & Watch Autoscaling

Open a second terminal to watch HPA scale replicas live (`1 -> 3 -> 5`) while `k6` drives 100 concurrent virtual users:

```bash
# Terminal 1: Watch live CPU utilization and replica count
kubectl get hpa stacklayer-web-hpa --watch

# Terminal 2: Trigger the 90-second multi-stage load spike
export APP_IP=$(kubectl get svc stacklayer-hpa-web-service -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
k6 run load-test.js
```

### Step 4: Verify Cool-Down Scale-In, Scaling Events & HTTP Endpoint

```bash
# Allow 60s scaleDown stabilization window to complete after k6 ends
sleep 75
kubectl get hpa stacklayer-web-hpa
kubectl describe hpa stacklayer-web-hpa

# Verify live Genesis Core web endpoint
APP_IP=$(kubectl get svc stacklayer-hpa-web-service -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
echo "Testing HPA Endpoint on Public IP: $APP_IP"
curl -s "http://$APP_IP" | grep -oi "Web Ver:[0-9]" | head -n 1
```

Expected output:

```text
Testing HPA Endpoint on Public IP: <EXTERNAL-IP>
Web Ver:1
```

---

## 🧹 Cost Safeguards & Cleanup

Protect your Azure balance immediately once verification is complete:

### Option A: Pause Cluster Nodes (Keep Configuration for Next Lab)

```bash
kubectl delete -f kube-manifests/03-stacklayer-web-hpa.yaml
kubectl delete -f kube-manifests/02-stacklayer-hpa-web-service.yaml
kubectl delete -f kube-manifests/01-stacklayer-hpa-web-deployment.yaml

az aks stop --resource-group stacklayer-aks-rg --name stacklayer-aks-cluster
```

### Option B: Complete Deletion (Zero Ongoing Cost)

```bash
az group delete --name stacklayer-aks-rg --yes --no-wait
```

### Optional: Keep or Uninstall Local Lab Software (`k6`)

Keep Grafana `k6` if you plan to run upcoming Cluster Autoscaler or KEDA load tests (zero cost/CPU when idle), or uninstall it cleanly:

```bash
# macOS (Homebrew):     brew uninstall k6
# Windows (Winget):     winget uninstall --id GrafanaLabs.k6 --exact
# Cloud Shell / Linux:  rm -rf ~/.local/bin/k6 /tmp/k6.tar.gz /tmp/k6-v*
```

---

## 🤝 Community & Support

* 💬 Have questions or run into an issue? Join the conversation in [GitHub Discussions](https://github.com/StackLayerOfficially/azure-aks-hands-on-labs/discussions).
* 🌐 Explore more hands-on cloud operations guides on [Stack Layer](https://stacklayer.blogspot.com/).

---

<div align="center">
  <h3>🌐 Elastic Workloads Without Over-Provisioning</h3>
  <p><i>“True cloud resilience scales out in seconds when demand surges and contracts gracefully when calm returns.”</i></p>
  <br>
  <p>Built with ❤️ by the <b>Stack Layer Engineering Team</b></p>
</div>
