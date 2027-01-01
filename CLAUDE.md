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
- `argocd/`: the root app. Argo CD manages itself from here (`application.yaml`, `project.yaml`,
  `project-apps.yaml` = AppProject `apps`, `kustomization.yaml`).
- Every component, ours or upstream, lives in exactly two places: `base/<comp>/default.yaml` (the `argocd:` block
  with chart reference + namespace + sync options, then the default values, one file) and
  `clusters/<cluster>/<comp>/values.yaml` (that cluster's overrides, one file; the folder existing = install there).
  Nothing else: no Application files, no Kustomize for charts, no third folder.
- `appsets/platform.yaml` generates `<comp>-<cluster>` from those two (matrix generator). `appsets/apps/<app>.yaml`:
  one ApplicationSet per app, reading the app's own repo `deploy/base/default.yaml` +
  `deploy/clusters/<cluster>/<env>/values.yaml` (project `apps`, namespace `<env>`). `appsets/kustomization.yaml` is
  applied by `make roots` in home-platform-lab, not by the self-app: don't put appsets in `argocd/`.
- Application names are part of the contract (`<comp>-<cluster>`, `<app>-<env>`): renaming a `base/` or
  `clusters/` folder deletes the old Application and everything it deployed, then creates a new one.
- A third-party chart that needs changing (or has a strict values schema that rejects the `argocd:` key) is wrapped
  in infra-helm-charts; `default.yaml` then points at our chart. Our own manifests (ClusterIssuer, Gateway, routes)
  are charts there too, never raw YAML here.
- Each app host needs a listener in `clusters/workloads/gateway/values.yaml` with `certificate: true` (the Gateway's
  chart makes the Certificate); the app only renders its HTTPRoute (chart `microservice` `httpRoute`).
- `appsets/apps/*.yaml`: the app repo may only choose the chart version (`argocd.chart.targetRevision`) and values.
  Keep the chart source, project (`apps`), namespace labels (PSA `restricted`) and sync options in the
  ApplicationSet, never read from the app repo (its templatePatch fails on any other `argocd:` key). Keep the
  directories generator FIRST in every matrix: the first child's params win the merge, so file contents can't
  override `.target.*` (name, destination). `service.type` stays pinned to ClusterIP (helm.parameters). AppProject `apps`
  (`argocd/project-apps.yaml`) stays narrow: destinations `k3d-workloads` `dev`/`staging`, the chart's kinds only.
- `later/`: parked components/apps in the same shape (`default.yaml` + `<cluster>-values.yaml`), read by nothing.
  Moving the files into `base/` + `clusters/` deploys them.

## Rules
- `bootstrap/clusters/` holds only `*.example` templates. Never create the filled-in
  secret (token/CA data). It is gitignored and a hook blocks writing it.
- The AppProject in `argocd/project.yaml` is deliberately permissive (wildcard
  destinations). Don't narrow it without asking, because apps target clusters by name. The apps get the narrow
  project `apps` instead.
- Pin versions: Argo CD install URL tag, chart `targetRevision`s. No `latest`/`HEAD`
  for upstream charts.
- Keep the README in sync when adding a pattern or bootstrap step.

## Checking changes
- A hook checks that edited YAML parses and runs `kustomize build` on `argocd/` or `appsets/` after edits there.
- Manual checks: `kubectl kustomize argocd/`, `kubectl kustomize appsets/` (client-side, safe),
  `kubectl --context k3d-mgmt apply --dry-run=server -k appsets/` (schema only, changes nothing).
- Chart values: `helm template <chart> -f base/<comp>/default.yaml -f clusters/<cluster>/<comp>/values.yaml` (what
  Argo CD renders). There is no argocd CLI here to render an ApplicationSet: read the template against the folders.
