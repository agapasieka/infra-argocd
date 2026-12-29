# Installing ArgoCD
This installs into the `mgmt` cluster from [home-platform-lab](https://github.com/agapasieka/home-platform-lab),
which manages the `dev` and `staging` namespaces on the `workloads` cluster via GitOps. The normal way is one command from that repo
(after `make create`):
```bash
make argocd
```
It applies the pinned install in [`bootstrap/install`](bootstrap/install/kustomization.yaml)
(Argo CD **v3.6.7**, with the `argocd-server` Service set to `LoadBalancer` so the UI is at
`https://localhost:8080`), waits for `argocd-server`, sets up repo access, then bootstraps
ArgoCD to manage itself from `argocd/`. To upgrade, change the tag in `bootstrap/install/kustomization.yaml`.

By hand, the same steps are:
```bash
kubectl --context k3d-mgmt create namespace argocd
kubectl --context k3d-mgmt apply --server-side --force-conflicts -k bootstrap/install
kubectl --context k3d-mgmt -n argocd wait --for=condition=available --timeout=300s deployment/argocd-server
kubectl --context k3d-mgmt apply -k argocd/
```
(Server-side apply, because the Argo CD CRDs are too big for client-side apply.)
From this point on, ArgoCD watches its own `argocd/` path in this repo — future changes to
`application.yaml`/`project.yaml` sync automatically instead of needing another `kubectl apply`.

# App of Apps

`roots/apps-root.yaml` is a second `Application` that recursively watches `apps/`. It lives in
`roots/`, not `argocd/`, so the self-managing app doesn't own it: the lab applies it with `make roots`
(see `roots/README.md`). Any `Application`
manifest committed under `apps/<name>/` gets discovered and synced automatically from then on
(parked Applications live in `later/`, which no root watches; see `later/README.md`). No manual `kubectl apply` needed per app; that step is
only ever required for the root `argocd/` bootstrap itself and for `roots/`.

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
1. Open https://localhost:8080 (self-signed certificate warning is expected).
2. Retrieve the initial password from the secret in the argocd namespace
```bash
kubectl --context k3d-mgmt -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo
```
3. The default login username is ```admin``` with the password we retrieve above

# Registering the workloads cluster

By default Argo CD only manages the cluster it runs in. To deploy into `workloads` (the second
k3d cluster, which holds the `dev` and `staging` namespaces) it must be registered as a target
cluster: a labeled `Secret` in the `argocd` namespace holding that cluster's API server address,
a bearer token and its CA certificate. From home-platform-lab:
```bash
make register     # or `make up` for create + argocd + register in one go
```
It is idempotent, and `make start` re-applies the Secret after a restart.

What it does (so you can do it by hand):
- In `k3d-workloads`: creates ServiceAccount `argocd-manager` (namespace `kube-system`), a
  ClusterRoleBinding to `cluster-admin`, and a long-lived token Secret
  (`type: kubernetes.io/service-account-token`).
- In `k3d-mgmt`: applies Secret `k3d-workloads-cluster` in `argocd` (shape in
  `bootstrap/clusters/workloads-cluster-secret.yaml.example`).

**Network note**: both clusters sit on the shared Docker network `platform-lab`. Your local
kubeconfig points the API server at `https://127.0.0.1:<port>`, which is meaningless from inside
a pod. The Secret uses the container's DNS name, `https://k3d-workloads-server-0:6443`, which
stays valid across stop/start (container IPs don't). TLS is verified: the API certificate's SANs
include that name, and the CA comes from the workloads kubeconfig.

**No secrets committed to git**: the cluster Secret contains a real bearer token and CA data, so
it's never committed. Only the `*.yaml.example` template with placeholders lives here.

Verify: `kubectl --context k3d-mgmt -n argocd get secret -l argocd.argoproj.io/secret-type=cluster`

These bearer tokens are bootstrap credentials for the GitOps machinery itself, not application
secrets: a candidate to migrate into Vault once Phase 7 exists, same as the repo credential above.
