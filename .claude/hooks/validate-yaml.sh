#!/usr/bin/env bash
# PostToolUse hook for infra-argocd (Write | Edit | MultiEdit).
# After Claude edits a YAML file: check it parses (all documents), and if it is
# under argocd/ or appsets/ also check `kustomize build` of that folder still renders.
# Exit 2 = feed the error back to Claude so it fixes the file.
# Uses macOS system Ruby + kustomize, so nothing extra to install.
# Psych.parse_stream only builds the syntax tree (no object creation), so a
# hostile YAML file with !ruby/object tags can't run code here.

input=$(cat)
f=$(jq -r '.tool_input.file_path // empty' <<<"$input")
[[ "$f" == *.yaml || "$f" == *.yml ]] || exit 0
[[ -f "$f" ]] || exit 0
root="${CLAUDE_PROJECT_DIR:-$(git -C "$(dirname "$f")" rev-parse --show-toplevel 2>/dev/null)}"

if command -v ruby >/dev/null; then
  if ! err=$(ruby -ryaml -e 'Psych.parse_stream(File.read(ARGV[0]))' "$f" 2>&1); then
    echo "YAML parse error in ${f#$root/}:" >&2
    echo "$err" | grep -v '^\s*from ' | head -5 >&2
    exit 2
  fi
fi

for dir in argocd appsets; do
  if [[ "$f" == "$root/$dir/"* ]] && command -v kustomize >/dev/null; then
    if ! err=$(kustomize build "$root/$dir" 2>&1 >/dev/null); then
      echo "kustomize build $dir/ failed after editing ${f#$root/}:" >&2
      echo "$err" | head -10 >&2
      exit 2
    fi
  fi
done
exit 0
