# Installing ArgoCD
This installs into the `mgmt` kind cluster from [home-platform-lab](https://github.com/agapasieka/home-platform-lab),
which manages `dev` and `staging` via GitOps. Create the clusters there first, then run these steps here.

1. Switch context to the mgmt cluster.
```bash
kubectl config use-context kind-mgmt
```
2. Create a namespace for argocd
```bash
kubectl create namespace argocd
```
3. Apply ArgoCD manifest installation file from ArgoCD [github repository](https://github.com/argoproj/argo-cd/releases) 
```bash
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.5.1/manifests/install.yaml
```
4. Verify the installation by getting all the objects in the ArgoCD namespace.
```bash
kubectl get all -n argocd
```
5. Wait for the ArgoCD server to be ready, then bootstrap ArgoCD to manage itself by applying the
   `AppProject` and root `Application` in this repo's `argocd/` folder.
```bash
kubectl wait --for=condition=available --timeout=120s deployment/argocd-server -n argocd
kubectl apply -k argocd/
```
   From this point on, ArgoCD watches its own `argocd/` path in this repo — future changes to
   `application.yaml`/`project.yaml` sync automatically instead of needing another `kubectl apply`.

# App of Apps

`argocd/apps-root.yaml` is a second `Application` (also picked up automatically, since it lives
in the already-watched `argocd/` path) that recursively watches `apps/`. Any `Application`
manifest committed under `apps/<name>/` gets discovered and synced automatically from then on
(parked Applications live in `later/`, which no root watches; see `later/README.md`). No manual `kubectl apply` needed per app; that step is
only ever required once, for the root `argocd/` bootstrap itself.

Root App (`argocd`) → Platform App (`apps-root`) → Application Apps (`apps/<name>/`, …)

# Platform tool values layering

Shared platform tools (Falco, Crossplane, Vault, …) still get an `Application` under `apps/`
like any other app — same `apps-root` discovery, nothing new there. What differs is where their
Helm values come from: `base/<tool>/default.yaml` holds values shared across every cluster that
runs the tool, `clusters/<cluster>/<tool>/values.yaml` holds that cluster's overrides, and the
`Application` is multi-source — chart from the tool's own upstream Helm repo, values layered
from both files in this repo via `$values`. One `Application` per cluster the tool runs on
(e.g. `later/falco-mgmt/` (parked, see `later/README.md`), and `apps/falco-dev/` too if Falco later runs there), since a single
`Application` can only target one destination cluster.

This is distinct from `later/podinfo/` (parked, see `later/README.md`), which uses the same multi-source mechanism but pulls its
chart from `infra-helm-charts` (something we author) and its values from `home-platform-lab`
(per-environment, not shared platform defaults) — different repos, same underlying pattern.

# Access ArgoCD UI
1. Run port forwarding from the argocd-server service
```bash
kubectl port-forward svc/argocd-server -n argocd 8080:443
```
2. Access UI via browser http://localhost:8080
3. Retrieve password from secret in argocd namespace
```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo
```
4. The default login username is ```admin``` with the password we retrieve above

# Registering Target Clusters (dev, staging)

By default ArgoCD only manages the cluster it runs in. To deploy into `dev` and `staging`
(both separate kind clusters), each needs to be registered as a target cluster — a labeled
`Secret` in the `argocd` namespace containing that cluster's API server address, a bearer
token, and its CA certificate.

**Network note**: all three kind clusters (`mgmt`, `dev`, `staging`) sit on the same Docker
`kind` network. Your local kubeconfig points each cluster's API server at
`https://127.0.0.1:<random-port>` (the host-mapped port) — that's meaningless from inside a
pod. Use each control-plane container's internal Docker IP instead
(`docker network inspect kind` to find them).

**No secrets committed to git**: the cluster Secret contains a real bearer token and CA data,
so it's never committed as-is. `bootstrap/clusters/*.yaml.example` holds the non-sensitive
shape (structure, `server`, label) for reference — the real Secret is generated and applied
directly with `kubectl` from your terminal, straight to the `mgmt` cluster.

1. In the target cluster, create a ServiceAccount ArgoCD will use and grab a long-lived token:
```bash
kubectl config use-context kind-dev
kubectl create serviceaccount argocd-manager -n kube-system
kubectl create clusterrolebinding argocd-manager-role --clusterrole=cluster-admin --serviceaccount=kube-system:argocd-manager
TOKEN=$(kubectl create token argocd-manager -n kube-system --duration=87600h)
CA_DATA=$(kubectl config view --raw --minify --flatten -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
```
2. Switch back to `mgmt` and apply the cluster Secret (see `bootstrap/clusters/dev-cluster-secret.yaml.example`
   for the full shape):
```bash
kubectl config use-context kind-mgmt
kubectl apply -f -  <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: kind-dev-cluster
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
type: Opaque
stringData:
  name: kind-dev
  server: https://<dev-control-plane-ip>:6443
  config: |
    {
      "bearerToken": "$TOKEN",
      "tlsClientConfig": {
        "insecure": false,
        "caData": "$CA_DATA"
      }
    }
EOF
```
3. Repeat for `staging`.
4. Verify: `kubectl get secret -n argocd -l argocd.argoproj.io/secret-type=cluster`

These bearer tokens are bootstrap credentials for the GitOps machinery itself, not application
secrets — they're a candidate to migrate into Vault once Phase 7 exists, same as the repo
credential above, but there's no chicken-and-egg problem forcing that now.