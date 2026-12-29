## 1. Install ECK operator and CRDs

If the repository is not already configured, add it once and update the chart index:

```bash
helm repo add elastic https://helm.elastic.co
helm repo update
```

Install the operator chart version matching the image tag in its values file:

```bash
helm upgrade --install elastic-operator elastic/eck-operator \
  --version 3.5.0 \
  --namespace elastic-system \
  --create-namespace `
  --values .\deploy\eck-operator\eck-operator-values.yml \
  --timeout 10m
```

`installCRDs: true` in the operator values installs the ECK CRDs. `managedNamespaces: []` makes this operator watch all namespaces; the Elasticsearch and Kibana resources below are created in `elastic`.

Wait for the operator and verify the CRDs:

```bash
kubectl rollout status statefulset/elastic-operator -n elastic-system --timeout=5m
kubectl get crd elasticsearches.elasticsearch.k8s.elastic.co kibanas.kibana.k8s.elastic.co
```