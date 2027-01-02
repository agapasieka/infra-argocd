#!/usr/bin/env bash
# Render what the ApplicationSets would deploy, the way they do it, and validate it (kubeconform -strict).
#   .github/scripts/render.sh kustomize   kustomize build argocd/ and appsets/ | kubeconform (Argo CD CRD schemas)
#   .github/scripts/render.sh platform    every clusters/<cluster>/<comp>/ as appsets/platform.yaml renders it
#   .github/scripts/render.sh apps        every env of every appsets/apps/<app>.yaml, from the app repo's HEAD
# Needs helm, kubeconform, kustomize, yq and git on PATH (.github/scripts/install-tools.sh).
#
# platform mirrors appsets/platform.yaml:
#   - one Application per clusters/<cluster>/<comp>/ folder; a folder with no base/<comp>/default.yaml generates
#     nothing in Argo CD, which is always a mistake, so it FAILS here
#   - argocd.source helm (default): chart.repoURL + chart.name + chart.version (Helm repo) or chart.path +
#     chart.targetRevision (Git, fetched over HTTPS at that ref); values files base/<comp>/default.yaml then
#     clusters/<cluster>/<comp>/values.yaml; release name argocd.releaseName or <comp>-<cluster>;
#     namespace argocd.namespace; CRDs included (Argo CD's default)
#   - argocd.source directory: the plain YAML files in chart.path at chart.targetRevision (not recursive)
#   - unknown keys under argocd: / argocd.chart: fail (Argo CD ignores them, so a typo would be silently dropped)
# apps mirrors appsets/apps/<app>.yaml (chart source, helm.parameters, value-file order and names read from the
# ApplicationSet itself) and its guard: the app repo may only set argocd.chart.targetRevision. Every env values file
# must set image.tag (the base leaves it empty, which renders "<repo>:").
set -euo pipefail
export GIT_TERMINAL_PROMPT=0  # a wrong repo URL fails at once instead of waiting for a password
export GIT_ALLOW_PROTOCOL=https  # no file://, ssh, ext:: transports, whatever a values file says

# Kubernetes version of the lab (home-platform-lab k3d/*.yaml: rancher/k3s:v1.36.8-k3s1).
KUBE_VERSION="${KUBE_VERSION:-1.36.8}"
# Schemas, pinned to a commit: Kubernetes (yannh/kubernetes-json-schema) and CRDs (datreeio/CRDs-catalog:
# Argo CD, cert-manager, Gateway API, Istio). A kind with no schema fails: no -ignore-missing-schemas. Except
# CustomResourceDefinition: no JSON schema is published for it, so CRDs are skipped (counted as Skipped).
K8S_SCHEMAS="https://raw.githubusercontent.com/yannh/kubernetes-json-schema/d1c4696e4196b30341bd6831f1eaead0585ce936/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json"
CRD_SCHEMAS="https://raw.githubusercontent.com/datreeio/CRDs-catalog/30883252474b5f2f5eba6a187d7bdc40da0678da/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"

ARGOCD_KEYS=(chart source releaseName namespace syncWave createNamespace serverSideApply serverSideDiff podSecurity ignoreDifferences extraSyncOptions)
CHART_KEYS=(repoURL name version path targetRevision)

cd "$(git rev-parse --show-toplevel)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cache="${KUBECONFORM_CACHE:-$work/schemas}"
mkdir -p "$cache" "$work/src" "$work/charts" "$work/out"

failed=()
fail() { echo "::error::$*"; failed+=("$*"); }

kc() {
  kubeconform -strict -summary -cache "$cache" -kubernetes-version "$KUBE_VERSION" -skip CustomResourceDefinition \
    -schema-location "$K8S_SCHEMAS" -schema-location "$CRD_SCHEMAS" "$@"
}

# Repo URLs, refs, chart names and paths come from files a pull request can change, and end up as git/helm
# arguments: accept only plain values (no leading "-", no other scheme than https, no ".." in paths).
valid_url() { [[ "$1" =~ ^https://[A-Za-z0-9./_-]+$ ]]; }
valid_ref() { [[ "$1" =~ ^[A-Za-z0-9._/-]+$ && "$1" != -* ]]; }
valid_path() { valid_ref "$1" && [[ "$1" != /* && "/$1/" != */../* ]]; }  # relative, no ..
valid_glob() { [[ "$1" =~ ^[A-Za-z0-9._/*-]+$ && "$1" != -* && "$1" != /* && "/$1/" != */../* ]]; }
valid_chart_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ && "$1" != -* && "$1" != *..* ]]; }  # Helm repo chart: no /, no ..
# inside <path> <root>: the path (symlinks resolved) is <root> or below it.
inside() {
  local p r
  p=$(realpath "$1" 2>/dev/null) && r=$(realpath "$2" 2>/dev/null) || return 1
  [[ "$p" == "$r" || "$p" == "$r"/* ]]
}
valid_name() { [[ "$1" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; }  # release name / namespace (DNS-1123)
# check <what> <value> <validator>: prints why it is invalid, fails; silent when valid.
check() {
  "$3" "$2" && return 0
  case "$3" in
    valid_url) echo "invalid $1 '$2' (must be https://, letters, digits, ./_- only)" ;;
    valid_name) echo "invalid $1 '$2' (lowercase letters, digits, . and -; no leading/trailing -)" ;;
    valid_chart_name) echo "invalid $1 '$2' (letters, digits, ._- only, no leading -, no ..)" ;;
    valid_path) echo "invalid $1 '$2' (relative: letters, digits, ./_- only, no leading / or -, no ..)" ;;
    valid_glob) echo "invalid $1 '$2' (relative: letters, digits, ./_-* only, no leading / or -, no ..)" ;;
    *) echo "invalid $1 '$2' (letters, digits, ./_- only, no leading -, no ..)" ;;
  esac
  return 1
}

# fetch_git <repoURL> <ref>: shallow checkout of one ref (branch, tag, commit or HEAD), cached; prints its path.
# Called as `if ! x=$(fetch_git ...)`, where set -e is off: every step returns on failure by itself.
fetch_git() {
  local repo=$1 ref=$2 dir
  check repoURL "$repo" valid_url >&2 && check ref "$ref" valid_ref >&2 || return 1
  dir="$work/src/$(printf '%s@%s' "$repo" "$ref" | tr -c 'A-Za-z0-9.-' '_')"
  if [[ ! -f "$dir/.fetched" ]]; then
    rm -rf "$dir"
    git init -q "$dir" >&2 &&
      git -C "$dir" fetch -q --depth 1 -- "$repo" "$ref" >&2 &&
      git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD >&2 &&
      touch "$dir/.fetched" || return 1
  fi
  echo "$dir"
}

# fetch_chart <repoURL> <name> <version>: helm pull from a Helm repo, cached; prints the chart directory.
fetch_chart() {
  local repo=$1 name=$2 version=$3 dir
  check repoURL "$repo" valid_url >&2 && check "chart name" "$name" valid_chart_name >&2 &&
    check version "$version" valid_ref >&2 || return 1
  dir="$work/charts/$(printf '%s_%s_%s' "$repo" "$name" "$version" | tr -c 'A-Za-z0-9.-' '_')"
  if [[ ! -d "$dir/$name" ]]; then
    mkdir -p "$dir"
    helm pull --repo "$repo" --version "$version" --untar --untardir "$dir" -- "$name" >&2 || { rm -rf "$dir"; return 1; }
  fi
  echo "$dir/$name"
}

# unknown_keys <file> <yq path> <allowed...>: prints the keys under path that are not allowed, space-separated.
unknown_keys() {
  local file=$1 path=$2 k bad=""; shift 2
  while IFS= read -r k; do
    [[ -z "$k" || " $* " == *" $k "* ]] || bad+="${bad:+ }$k"
  done < <(yq "$path | keys | .[]" "$file")
  echo "$bad"
}

# get <file> <yq path>: the value, or "" when missing/null.
get() { yq "$1 // \"\"" "$2"; }

cmd_kustomize() {
  local d
  for d in argocd appsets; do
    echo "::group::kustomize build $d/"
    if kustomize build "$d" >"$work/out/kustomize-$d.yaml" && kc "$work/out/kustomize-$d.yaml"; then
      echo "::endgroup::"; echo "ok: $d/"
    else
      echo "::endgroup::"; fail "$d/: kustomize build or kubeconform failed (see above)"
    fi
  done
}

render_component() {
  local dir=$1 cluster comp base values app source repo name version path rev release ns src chart out k bad
  cluster=$(basename "$(dirname "$dir")")
  comp=$(basename "$dir")
  app="$comp-$cluster"
  base="base/$comp/default.yaml"
  values="$dir/values.yaml"

  if [[ ! -f "$base" ]]; then
    fail "$dir: no $base, so appsets/platform.yaml generates no Application for it (typo in the folder name, or a missing base/$comp/)"
    return
  fi
  if [[ "$(yq '.argocd | type' "$base")" != "!!map" ]]; then
    fail "$app: $base has no argocd: block (the ApplicationSet needs argocd.chart)"
    return
  fi
  bad=$(unknown_keys "$base" '.argocd' "${ARGOCD_KEYS[@]}")
  [[ -z "$bad" ]] || { fail "$app: unknown key(s) under argocd: in $base: $bad (allowed: ${ARGOCD_KEYS[*]})"; return; }
  if [[ "$(yq '.argocd.chart | type' "$base")" != "!!map" ]]; then
    fail "$app: $base has no argocd.chart"
    return
  fi
  bad=$(unknown_keys "$base" '.argocd.chart' "${CHART_KEYS[@]}")
  [[ -z "$bad" ]] || { fail "$app: unknown key(s) under argocd.chart: in $base: $bad (allowed: ${CHART_KEYS[*]})"; return; }

  source=$(get .argocd.source "$base"); source=${source:-helm}
  repo=$(get .argocd.chart.repoURL "$base")
  name=$(get .argocd.chart.name "$base")
  version=$(get .argocd.chart.version "$base")
  path=$(get .argocd.chart.path "$base")
  rev=$(get .argocd.chart.targetRevision "$base")
  release=$(get .argocd.releaseName "$base"); release=${release:-$app}
  ns=$(get .argocd.namespace "$base"); ns=${ns:-default}
  out="$work/out/$app.yaml"
  [[ -n "$repo" ]] || { fail "$app: argocd.chart.repoURL is missing in $base"; return; }
  local why
  if ! why=$(
    check repoURL "$repo" valid_url &&
      check "release name" "$release" valid_name &&
      check namespace "$ns" valid_name &&
      { [[ -z "$rev" ]] || check "argocd.chart.targetRevision (ref)" "$rev" valid_ref; } &&
      { [[ -z "$version" ]] || check "argocd.chart.version" "$version" valid_ref; } &&
      { [[ -z "$name" ]] || check "argocd.chart.name" "$name" valid_chart_name; } &&
      { [[ -z "$path" ]] || check "argocd.chart.path" "$path" valid_path; }
  ); then
    fail "$app: $base: $why"; return
  fi

  echo "::group::$app ($source)"
  case "$source" in
    directory)
      if [[ -z "$path" || -z "$rev" ]]; then
        echo "::endgroup::"; fail "$app: source directory needs argocd.chart.path and argocd.chart.targetRevision"; return
      fi
      if ! src=$(fetch_git "$repo" "$rev"); then
        echo "::endgroup::"; fail "$app: cannot fetch $repo at $rev"; return
      fi
      if [[ ! -d "$src/$path" ]]; then
        echo "::endgroup::"; fail "$app: $path does not exist in $repo at $rev"; return
      fi
      if ! inside "$src/$path" "$src"; then
        echo "::endgroup::"; fail "$app: $path resolves outside $repo (symlink?)"; return
      fi
      : >"$out"
      for k in "$src/$path"/*.yaml "$src/$path"/*.yml "$src/$path"/*.json; do
        [[ -f "$k" ]] || continue
        inside "$k" "$src" || { echo "::endgroup::"; fail "$app: ${k#"$src"/} resolves outside $repo (symlink?)"; return; }
        { cat "$k"; echo; echo "---"; } >>"$out"
      done
      ;;
    helm)
      [[ -f "$values" ]] || { echo "::endgroup::"; fail "$app: $values is missing (the ApplicationSet passes it as a value file)"; return; }
      if [[ -n "$name" ]]; then
        [[ -n "$version" ]] || { echo "::endgroup::"; fail "$app: argocd.chart.name needs argocd.chart.version"; return; }
        if ! chart=$(fetch_chart "$repo" "$name" "$version"); then
          echo "::endgroup::"; fail "$app: cannot pull chart $name $version from $repo"; return
        fi
      else
        if [[ -z "$path" || -z "$rev" ]]; then
          echo "::endgroup::"; fail "$app: argocd.chart needs name + version (Helm repo) or path + targetRevision (Git)"; return
        fi
        if ! src=$(fetch_git "$repo" "$rev"); then
          echo "::endgroup::"; fail "$app: cannot fetch $repo at $rev"; return
        fi
        chart="$src/$path"
        [[ -f "$chart/Chart.yaml" ]] || { echo "::endgroup::"; fail "$app: no chart at $path in $repo at $rev"; return; }
        inside "$chart" "$src" || { echo "::endgroup::"; fail "$app: $path resolves outside $repo (symlink?)"; return; }
      fi
      echo "helm template $release ($repo ${name:-$path} ${version:-$rev}) -n $ns -f $base -f $values"
      if ! helm template --namespace "$ns" --include-crds --kube-version "$KUBE_VERSION" \
          -f "$base" -f "$values" -- "$release" "$chart" >"$out"; then
        echo "::endgroup::"; fail "$app: helm template failed (see above)"; return
      fi
      ;;
    *)
      echo "::endgroup::"; fail "$app: argocd.source must be helm or directory, not '$source'"; return ;;
  esac

  if ! grep -q '^kind:' "$out"; then
    echo "::endgroup::"; fail "$app: renders nothing"; return
  fi
  if ! kc "$out"; then
    echo "::endgroup::"; fail "$app: kubeconform failed (see above)"; return
  fi
  echo "::endgroup::"
  echo "ok: $app"
}

cmd_platform() {
  local dir n=0
  for dir in clusters/*/*/; do
    [[ -d "$dir" ]] || continue
    render_component "${dir%/}"
    n=$((n + 1))
  done
  [[ $n -gt 0 ]] || fail "no clusters/<cluster>/<comp>/ folders found"
}

# Expand the two template forms the app ApplicationSets use: {{ .target.path.basename }} and
# {{ index .target.path.segments N }}, for one env folder path.
expand() {
  local tpl=$1 path=$2 out i
  local -a seg
  IFS=/ read -r -a seg <<<"$path"
  out=${tpl//"{{ .target.path.basename }}"/${seg[${#seg[@]}-1]}}
  for i in "${!seg[@]}"; do out=${out//"{{ index .target.path.segments $i }}"/${seg[$i]}}; done
  if [[ "$out" == *"{{"* ]]; then echo "expand: unsupported template in '$tpl'" >&2; return 1; fi
  echo "$out"
}

render_app() {
  local appset=$1 q chart_repo chart_path values_repo values_rev dirs_glob base_rel vsrc base rev chart envdir env
  local nametpl nstpl release ns values tag out k bad
  local -a sets=()
  q='.spec.template.spec.sources'
  chart_repo=$(get "${q}[0].repoURL" "$appset")
  chart_path=$(get "${q}[0].path" "$appset")
  values_repo=$(get "${q}[1].repoURL" "$appset")
  values_rev=$(get "${q}[1].targetRevision" "$appset")
  dirs_glob=$(get '.spec.generators[0].matrix.generators[0].git.directories[0].path' "$appset")
  base_rel=$(get '.spec.generators[0].matrix.generators[1].git.files[0].path' "$appset")
  nametpl=$(get '.spec.template.metadata.name' "$appset")
  nstpl=$(get '.spec.template.spec.destination.namespace' "$appset")
  for k in chart_repo chart_path values_repo values_rev dirs_glob base_rel nametpl nstpl; do
    [[ -n "${!k}" ]] || { fail "$appset: cannot read $k (ApplicationSet shape changed? update .github/scripts/render.sh)"; return; }
  done
  local why
  if ! why=$(
    check "sources[0].repoURL" "$chart_repo" valid_url &&
      check "sources[0].path" "$chart_path" valid_path &&
      check "sources[1].repoURL" "$values_repo" valid_url &&
      check "sources[1].targetRevision" "$values_rev" valid_ref &&
      check "generators[1].git.files[0].path" "$base_rel" valid_path &&
      check "generators[0].git.directories[0].path" "$dirs_glob" valid_glob
  ); then
    fail "$appset: $why"; return
  fi
  if [[ "$(get "${q}[1].ref" "$appset")" != values ]]; then
    fail "$appset: sources[1] is expected to be the \$values ref"; return
  fi
  while IFS= read -r k; do [[ -n "$k" ]] && sets+=(--set "$k"); done \
    < <(yq "${q}[0].helm.parameters // [] | .[] | .name + \"=\" + .value" "$appset")

  if ! vsrc=$(fetch_git "$values_repo" "$values_rev"); then fail "$appset: cannot fetch $values_repo at $values_rev"; return; fi
  base="$vsrc/$base_rel"
  [[ -f "$base" ]] || { fail "$appset: $values_repo has no $base_rel"; return; }
  inside "$base" "$vsrc" || { fail "$appset: $base_rel resolves outside $values_repo (symlink?)"; return; }
  # The ApplicationSet's templatePatch guard.
  bad=$(unknown_keys "$base" '.argocd // {}' chart)
  [[ -z "$bad" ]] || { fail "$appset: $base_rel: argocd.$bad is not allowed (only argocd.chart.targetRevision)"; return; }
  bad=$(unknown_keys "$base" '.argocd.chart // {}' targetRevision)
  [[ -z "$bad" ]] || { fail "$appset: $base_rel: argocd.chart.$bad is not allowed (the chart source is fixed in the ApplicationSet)"; return; }
  rev=$(get .argocd.chart.targetRevision "$base")
  [[ -n "$rev" ]] || { fail "$appset: $base_rel: argocd.chart.targetRevision is required"; return; }
  why=$(check "argocd.chart.targetRevision (ref)" "$rev" valid_ref) || { fail "$appset: $base_rel: $why"; return; }
  if ! chart=$(fetch_git "$chart_repo" "$rev"); then fail "$appset: cannot fetch $chart_repo at $rev"; return; fi
  chart="$chart/$chart_path"
  [[ -f "$chart/Chart.yaml" ]] || { fail "$appset: no chart at $chart_path in $chart_repo at $rev"; return; }
  inside "$chart" "${chart%/"$chart_path"}" || { fail "$appset: $chart_path resolves outside $chart_repo (symlink?)"; return; }

  local found=0
  # $dirs_glob is unquoted on purpose (it is the generator's glob); valid_glob allowed only [A-Za-z0-9._/*-].
  # shellcheck disable=SC2231
  for envdir in "$vsrc"/$dirs_glob/; do
    [[ -d "$envdir" ]] || continue
    found=1
    envdir=${envdir%/}
    inside "$envdir" "$vsrc" || { fail "$appset: ${envdir#"$vsrc"/} resolves outside $values_repo (symlink?)"; continue; }
    env=${envdir#"$vsrc"/}
    release=$(expand "$nametpl" "$env") || { fail "$appset: cannot expand metadata.name"; return; }
    ns=$(expand "$nstpl" "$env") || { fail "$appset: cannot expand destination.namespace"; return; }
    if ! why=$(check "Application name" "$release" valid_name) || ! why=$(check namespace "$ns" valid_name); then
      fail "$appset: $env: $why"; continue
    fi
    values="$envdir/values.yaml"
    out="$work/out/$release.yaml"
    echo "::group::$release ($values_repo $env)"
    if [[ ! -f "$values" ]]; then echo "::endgroup::"; fail "$release: $env/values.yaml is missing"; continue; fi
    tag=$(get .image.tag "$values")
    if [[ -z "$tag" ]]; then echo "::endgroup::"; fail "$release: $env/values.yaml must set image.tag"; continue; fi
    echo "helm template $release ($chart_repo $chart_path $rev) -n $ns -f $base_rel -f $env/values.yaml ${sets[*]}"
    if ! helm template --namespace "$ns" --include-crds --kube-version "$KUBE_VERSION" \
        -f "$base" -f "$values" "${sets[@]}" -- "$release" "$chart" >"$out"; then
      echo "::endgroup::"; fail "$release: helm template failed (see above)"; continue
    fi
    if ! kc "$out"; then echo "::endgroup::"; fail "$release: kubeconform failed (see above)"; continue; fi
    echo "::endgroup::"
    echo "ok: $release"
  done
  # Zero folders = the ApplicationSet generates nothing, and Argo CD deletes (and prunes) every Application it made.
  [[ $found -eq 1 ]] || fail "$appset: no $dirs_glob folders in $values_repo at $values_rev: the ApplicationSet would generate nothing and delete its Applications (typo in directories[0].path?)"
}

cmd_apps() {
  local a
  for a in appsets/apps/*.yaml; do
    [[ -f "$a" ]] && render_app "$a"
  done
}

case "${1:-}" in
  kustomize|platform|apps) "cmd_$1" ;;
  *) echo "usage: $0 kustomize|platform|apps" >&2; exit 2 ;;
esac

if [[ ${#failed[@]} -gt 0 ]]; then
  printf '\nFAILED:\n'; printf '  %s\n' "${failed[@]}"
  exit 1
fi
echo "all OK"
