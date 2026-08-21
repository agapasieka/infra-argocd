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