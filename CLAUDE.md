# infra-argocd

GitOps repo for Argo CD on the `k3d-mgmt` cluster (clusters come from
`home-platform-lab`). Argo CD deploys to the `k3d-workloads` cluster (namespaces `dev` and
`staging`) from here; `make register` in that repo registers it.

## Merging to master = deploying
- Argo CD auto-syncs from `master`. A merged PR changes the live clusters, so
  every change goes through a branch + PR. Never push to master.
- Make changes in Git, not with `kubectl apply/patch/edit`. The only manual
  `kubectl apply` is the one-time bootstrap (`kubectl apply -k argocd/`) in the README.
  A hook asks before any mutating `kubectl` command.

## Layout
- `argocd/`: the root app. Argo CD manages itself from here (`project.yaml`,
  `application.yaml`, `kustomization.yaml`).
- `roots/`: root Applications (`apps-root.yaml`), applied by `make roots` in home-platform-lab, not
  managed by the self-app. Don't put them in `argocd/`: it would re-create any root left out.
- `apps/<name>/application.yaml`: one `Application` per app, found automatically by
  `apps-root`. Adding a folder here is how you deploy something new.
- Platform tools (Falco, Crossplane, Vault, …): shared values go in
  `base/<tool>/default.yaml`, per-cluster overrides go in `clusters/<cluster>/<tool>/values.yaml`,
  and there is **one Application per cluster** (`apps/<tool>-<cluster>/`), multi-source
  with `$values`.
- Our own manifests (ClusterIssuer, Gateway, routes) are charts in `infra-helm-charts`, never raw YAML here.
  `platform/<comp>/application-<cluster>.yaml` is multi-source: chart from infra-helm-charts + `$values` from
  `base/<comp>/default.yaml` and `clusters/<cluster>/<comp>/values.yaml` (both files must exist).
- `later/`: parked Applications, not watched by any root. Moving a folder into `apps/` deploys it.
- `apps/solar-system/application-<env>.yaml` (one per env, `dev`/`staging` on `k3d-workloads`): chart
  `microservice` + chart `gateway-route` from infra-helm-charts, values from home-platform-lab `apps/solar-system/`.
  Namespaces come from Argo (`CreateNamespace=true`) with the PSA `restricted` labels in `managedNamespaceMetadata`.
  Each host needs a listener in `clusters/workloads/gateway/values.yaml`.
- `later/podinfo` (parked) uses the same multi-source pattern, but its chart comes from
  `infra-helm-charts` and its values from `home-platform-lab`.

## Rules
- `bootstrap/clusters/` holds only `*.example` templates. Never create the filled-in
  secret (token/CA data). It is gitignored and a hook blocks writing it.
- The AppProject in `argocd/project.yaml` is deliberately permissive (wildcard
  destinations). Don't narrow it without asking, because apps target clusters by name.
- Pin versions: Argo CD install URL tag, chart `targetRevision`s. No `latest`/`HEAD`
  for upstream charts.
- Keep the README in sync when adding a pattern or bootstrap step.

## Checking changes
- A hook checks that edited YAML parses and runs `kustomize build argocd/` after edits there.
- Manual checks: `kustomize build argocd/` and `kubectl kustomize argocd/` (client-side, safe).
