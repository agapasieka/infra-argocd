# later/

Components and apps that are deliberately **not deployed yet**, already in the `base/` + `clusters/` shape.
No ApplicationSet reads this folder.

## Parked

- **`falco/`**: comes back in the security part (with Kyverno and Trivy Operator), after observability.
  To deploy: move `default.yaml` to `base/falco/default.yaml` and `mgmt-values.yaml` to
  `clusters/mgmt/falco/values.yaml`; `appsets/platform.yaml` then generates `falco-mgmt` (destination: mgmt).
- **`podinfo/`**: the first test app (chart `microservice`), comes back as a parked, on-demand study app
  (`make enable`, plan Task 9). It renders exactly as before. To deploy, give it the app layout:
  `default.yaml` → `deploy/base/default.yaml`, `workloads-values.yaml` → `deploy/clusters/workloads/dev/values.yaml`
  (namespace `dev` on `k3d-workloads`; there is no `k3d-dev` cluster) in an app repo, plus an
  `appsets/apps/podinfo.yaml` and that repo in AppProject `apps`.
