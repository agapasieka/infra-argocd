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
| `platform-root.yaml` | `platform/` (recursive) | lab platform components, one Application per cluster (today: cert-manager and the `lab-ca` ClusterIssuer, the Gateway API CRDs, a lean Istio (gateway only, no mesh) and `Gateway lab`, each on `mgmt` and `workloads`; on `mgmt` also Argo CD behind the gateway) | `full` |

Profiles: `clusters` (no Argo CD), `gitops` (Argo CD manages only itself, no roots), `full` (gitops + `make roots`).
Sync waves order the gateway stack: Gateway API CRDs (0) → `istio-base` (1) → `istiod` (2) → `gateway` (3) → `argocd-gateway` (4, mgmt only); `retry` covers the gaps.
`platform/` holds only Applications, because the root recurses everything in `platform/` and would try to create anything else in `argocd`.
Our own manifests are Helm charts in [infra-helm-charts](https://github.com/agapasieka/infra-helm-charts) (`lab-issuers`, `lab-gateway`, `gateway-route`); this repo holds only their values: `base/<comp>/default.yaml` (shared) + `clusters/<cluster>/<comp>/values.yaml` (per cluster), pulled in through `$values` (multi-source Applications, charts at `targetRevision: master` until they are pinned to tags).
Upstream pieces stay upstream: cert-manager and Istio from their Helm repos, the Gateway API CRDs as a directory source.
`make roots-off` removes the Gateway API CRDs and the Istio CRDs with their Applications (the cascade finalizer); only run it on a lab with no routes you care about.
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

## Gateway

`Gateway lab` (namespace `gateway`, class `istio`) runs on both clusters. Istio generates its Deployment and a LoadBalancer
Service, so k3s ServiceLB binds node port 80 now and 443 once the first HTTPS listener lands in 4C2, plus Istio's status port 15021 (host: mgmt `127.0.0.1:8080`, workloads `127.0.0.1:8081` → 443; the http→https redirect carries the host port per cluster, `http.redirectPort` in `clusters/{mgmt,workloads}/gateway/values.yaml`, chart `lab-gateway`).
Its pod is sized by `global.proxy.resources` in `base/istio/default.yaml` (Istio's gateway template reads it; there are no sidecars).
Argo CD's own LoadBalancer is on **8443 only** (`bootstrap/install`), reachable at `https://localhost:8443` in every profile.
HTTPS listeners are added per app host, each with its own Certificate from `lab-ca` (browsers refuse `*.localhost`).
The Gateway API CRDs come straight from the upstream repo (`config/crd/standard` at the pinned tag, plain YAML, server-side apply).
The Istio charts come from `https://blob.istio.io/istio-release/charts`: Istio retired its Google Cloud artifacts (`istio-release.storage.googleapis.com`, `gcr.io/istio-release`) on 2026-12-16; released images are `docker.io/istio`.
The gateway Applications use server-side apply and server-side diff, and the HTTPRoute spells out the Gateway API defaults, so API-server defaulting never shows as drift.

## Argo CD behind the gateway (mgmt)

`https://argocd.localhost:8080` (UI, `HTTPRoute argocd`) and `grpc.argocd.localhost:8080` (CLI, `GRPCRoute argocd-grpc`, no `--grpc-web`) terminate TLS at `Gateway lab`
(`argocd-gateway-tls`; chart `gateway-route`, values `base/argocd-gateway/default.yaml`, listeners in `clusters/mgmt/gateway/values.yaml`) and re-encrypt to argocd-server (`BackendTLSPolicy`, validated against the lab CA in ConfigMap `argocd/lab-ca`, which `make ca` writes; the CA certificate is public, the key never goes in a ConfigMap).
Argo CD serves its own certificate (`argocd-server-tls`, from `lab-ca`), so the direct door `https://localhost:8443` stays HTTPS and works in every profile (in `gitops` with Argo's self-signed one).
The gRPC route has its own host because the Gateway API lets an implementation reject an HTTPRoute and a GRPCRoute sharing a hostname on one listener.
The gateway reaches Argo CD over two Services: `argocd-server` (HTTP/1.1, UI) and `argocd-server-grpc` (`appProtocol: http2`, CLI), because Argo CD's TLS only offers http/1.1 and its cmux drops non-gRPC HTTP/2 (Argo's documented split-service pattern). Existing labs: re-run `make argocd` once to drop the old `appProtocol` from `argocd-server`.
The backend name is `argocd-server.localhost`, not `argocd-server.argocd.svc...`: the lab CA is name-constrained to `localhost` and its subdomains, and verifiers check every SAN of a leaf against that, so in-cluster `*.svc` names can't be issued. The name is only SNI plus SAN match for the gateway's upstream TLS; nothing resolves it.
The `argocd` and `argocd-grpc` listeners accept only their route kind, and only from namespace `argocd`.
The shared `http` listener (:80) accepts only HTTPRoutes from namespace `gateway` (the redirect), so no other namespace can skip the https redirect for a host (chart `lab-gateway` 0.2.0, `http.extraAllowedNamespace` to add one namespace).
