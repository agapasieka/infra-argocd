# later/

Components and apps that are deliberately **not deployed yet**, already in the `base/` + `clusters/` shape.
No ApplicationSet reads this folder.

## Parked

- **`falco/`**: comes back in the security part (with Kyverno and Trivy Operator), after observability.
  To deploy: move `default.yaml` to `base/falco/default.yaml` and `mgmt-values.yaml` to
  `clusters/mgmt/falco/values.yaml`; `appsets/platform.yaml` then generates `falco-mgmt` (destination: mgmt).
- **`podinfo/`**: the first test app (chart `microservice`), comes back as a parked, on-demand study app
  (`make enable`, plan Task 9). It is already in the app `deploy/` shape: its `argocd:` block holds only
  `chart.targetRevision` (the app ApplicationSet fixes the chart source and rejects other keys), and its values carry
  the same PSA `restricted` security contexts as solar-system (numeric uid 100/gid 101, read-only root with `/tmp`,
  no capabilities) plus the gateway-only NetworkPolicy. To unpark: `default.yaml` → `deploy/base/default.yaml`,
  `workloads-values.yaml` → `deploy/clusters/workloads/dev/values.yaml` in an app repo, an `appsets/apps/podinfo.yaml`
  (copy of `solar-system.yaml` with that repo) and the repo in AppProject `apps` `sourceRepos`.
