# roots/

Root Applications: the "app of apps" entry points. They live here, **not** in `argocd/`, because the
self-managing `argocd` app owns `argocd/` and would re-create or prune anything in it. Keeping them
here lets a lab profile choose which roots exist.

Apply with `make roots` (in home-platform-lab; plain `kubectl apply -f` of every `*.yaml` here).
Remove with `make roots-off`. Every root carries the `resources-finalizer.argocd.argoproj.io`
finalizer (Argo CD 3.6's docs list only this name and `/background`; there is no `/foreground` form),
so deleting a root also deletes what it deployed. All roots keep `prune`, `selfHeal` and `allowEmpty: true`.
Child Applications under `platform/` carry the same finalizer so the cascade reaches the workloads, and have
`retry` because sibling sync waves don't wait for health (the issuer must outlast the cert-manager webhook start-up).

| Root | Watches | Deploys | Applied by profile |
|---|---|---|---|
| `apps-root.yaml` | `apps/` (recursive) | every Application under `apps/<name>/` | `full` |
| `platform-root.yaml` | `platform/` (recursive) | lab platform components, one Application per cluster (today: cert-manager and the `lab-ca` ClusterIssuer on `mgmt` and `workloads`) | `full` |

Profiles: `clusters` (no Argo CD), `gitops` (Argo CD manages only itself, no roots), `full` (gitops + `make roots`).
`platform/` holds only Applications; the plain manifests they deploy (e.g. the ClusterIssuer) live under `base/`, because the root recurses everything in `platform/` and would try to create them in `argocd`.
After `make roots-off` the cert-manager CRDs stay on purpose (`crds.keep: true`), as do namespace `cert-manager` and Secret `lab-ca` (owned by `make ca`).

The lab CA is **name-constrained** (`make ca`): it may only sign `localhost` and `*.localhost` names, never IP addresses, and cannot create sub-CAs (`pathlen:0`).
If its key ever leaks, or you trust the CA in your browser, an attacker still can't mint a valid certificate for a real site.

`cert-manager` needs the Secret `lab-ca` (created locally by `make ca`, never in Git) before the `lab-ca` ClusterIssuer becomes Ready.

## Migrating a live lab

Before this move, `apps-root` was part of `argocd/`. Once this change is merged, the self-app prunes it
(`apps/` is empty today, so nothing is lost). Order: **merge infra-argocd → wait until
`kubectl --context k3d-mgmt -n argocd get application apps-root` says NotFound → `make roots`**.
Applying earlier races the prune: the old object keeps the self-app's tracking annotation and can be pruned again.
`make roots` checks this itself and waits up to 120 s.
