# later/

Applications that are deliberately **not deployed yet**.

`apps-root` only watches `apps/`, so anything in this folder is ignored by Argo CD.
To deploy one, move its folder back into `apps/` (or `platform/` for platform components)
in a PR.

## Parked

- **`falco-mgmt`**: comes back in the security part (with Kyverno and Trivy Operator), after
  observability. Its values stay in `base/falco/` and `clusters/mgmt/falco/`. Its
  `destination.name` still says `kind-mgmt` (kind-era, on purpose); it must become `k3d-mgmt` when it returns.
- **`podinfo`**: comes back as a parked, on-demand study app (`make enable`, plan Task 9).
  Its `destination.name` says `kind-dev` (kind-era, on purpose); it must become `k3d-workloads` with `destination.namespace: dev` (there is no `k3d-dev` cluster). Its values path will move
  to `home-platform-lab` `apps/podinfo/values-dev.yaml`.
