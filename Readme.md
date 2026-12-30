# Install the ECK and ELK stack

Run these commands from the project directory on a machine with `kubectl` and Helm access to the cluster.

## Step 1: Check the cluster

Confirm the worker labels and Longhorn StorageClass exist:

```bash
kubectl get nodes -L node-role
kubectl get storageclass longhorn
```

The chart schedules its pods on nodes labeled `node-role=general`. Longhorn must be installed first, with disks available on worker-02 and worker-03. This chart creates `longhorn-replicated` with two Longhorn replicas for Elasticsearch volumes.

## Step 2: Create the namespace

```bash
kubectl create namespace elastic-system --dry-run=client -o yaml | kubectl apply -f -
```

## Step 3: Install the ECK operator

The operator image must be available from the configured Harbor registry on the worker nodes.

```bash
helm repo add elastic https://helm.elastic.co
helm repo update
helm upgrade --install elastic-operator elastic/eck-operator \
  --version 3.5.0 \
  --namespace elastic-system \
  --values deploy/eck-operator-values.yml \
  --timeout 10m
```

Wait for ECK:

```bash
kubectl rollout status statefulset/elastic-operator -n elastic-system --timeout=5m
```

## Step 4: Check the chart

```bash
helm lint .
helm template eck-elk .
```

## Step 5: Install Elasticsearch, Kibana, and Fleet

When using Helm 4, disable server-side apply for this chart. ECK also manages
fields in the Elasticsearch resource, so server-side apply can conflict with
the operator over `spec.nodeSets`.

```bash
helm upgrade --install eck-elk . \
  --namespace elastic-system \
  --server-side=false \
  --timeout 30m
```

The chart uses the images and settings in `values.yaml`. Confirm the configured Harbor images exist (including the pinned ILM helper image) and that HAProxy routes these hostnames to the corresponding Kubernetes services:

- `https://elasticsearch.soc.caspian.com`
- `https://kibana.soc.caspian.com`
- `https://fleet.soc.caspian.com`

## Step 6: Check the rollout

```bash
kubectl get pods -n elastic-system -o wide
kubectl get pvc -n elastic-system
kubectl get jobs -n elastic-system
```

ELK pods should land on worker-02 and worker-03. Elasticsearch PVCs should bind using `longhorn-replicated`. The ILM job installs a policy and data-stream index template for `logs-*`, `metrics-*`, and `traces-*`, and applies the policy to existing matching indices and data streams. Changing the StorageClass does not migrate existing PVCs; existing Elasticsearch data needs a planned migration before replacing those PVCs. Check failed jobs and pod events if anything is not ready:

```bash
kubectl describe pod -n elastic-system <pod-name>
kubectl logs -n elastic-system job/caspian-logs-ilm-policy-creator
```

## Step 7: Get the Elasticsearch password

```bash
kubectl get secret elasticsearch-es-elastic-user -n elastic-system \
  -o jsonpath='{.data.elastic}' | base64 -d; echo
```

## Uninstall

Remove the ELK resources with Helm:

```bash
helm uninstall eck-elk -n elastic-system
```

Keep the ECK operator installed if other Elastic resources use it. Review PVC retention and back up Elasticsearch data before deleting storage resources.
