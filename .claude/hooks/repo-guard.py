#!/usr/bin/env python3
"""PreToolUse hook for infra-argocd (Bash | Write | Edit | MultiEdit).

1. GitOps: Argo CD owns the clusters. Mutating kubectl commands against a live
   cluster cause drift, so they need the user's OK (client dry-runs and
   `kubectl kustomize` are fine). In auto/bypass modes an "ask" is never shown
   to a human, so it becomes a deny.
2. Never write a filled-in cluster secret: only *.example files may live in
   bootstrap/clusters/.
"""
import json
import os
import re
import shlex
import sys

MUTATING = {"apply", "create", "patch", "edit", "replace", "scale", "annotate",
            "label", "set", "rollout", "delete", "drain", "cordon", "taint"}
NO_PROMPT_MODES = {"auto", "bypassPermissions", "dontAsk"}

data = json.load(sys.stdin)
mode = data.get("permission_mode")
tool = data.get("tool_name", "")
ti = data.get("tool_input") or {}


def decide(decision, reason):
    if decision == "ask" and mode in NO_PROMPT_MODES:
        decision = "deny"
        reason += (f" [Blocked: in '{mode}' mode the user can't confirm this. Stop and ask "
                   "the user to run it with `! <command>`, or change it in Git instead.]")
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": decision,
        "permissionDecisionReason": reason}}))
    sys.exit(0)


if tool == "Bash":
    cmd = ti.get("command") or ""
    for part in re.split(r"&&|\|\||;|\||\n|\$\(|`", cmd):
        try:
            toks = shlex.split(part, comments=True)
        except ValueError:
            toks = part.split()
        while toks and (toks[0] in {"sudo", "command", "env", "time"} or "=" in toks[0]):
            toks = toks[1:]
        if not toks or os.path.basename(toks[0]) != "kubectl":
            continue
        words = [t for t in toks[1:] if not t.startswith("-")]
        sub = next((w for w in words if w in MUTATING), None)
        if not sub:
            continue
        if any(t.startswith("--dry-run") and not t.endswith("=none") for t in toks):
            continue
        decide("ask", f"GitOps repo: `{part.strip()}` changes a live cluster outside Argo CD "
                      "(drift). Prefer committing the change under argocd/ or apps/. Run it anyway?")

elif tool in {"Write", "Edit", "MultiEdit"}:
    path = ti.get("file_path") or ""
    root = os.environ.get("CLAUDE_PROJECT_DIR") or data.get("cwd") or ""
    rel = os.path.relpath(path, root) if os.path.isabs(path) and root else path
    if rel.startswith("bootstrap/clusters/") and not rel.endswith(".example"):
        decide("deny", f"Blocked: '{rel}' would be a real cluster secret (token + CA). Only "
                       "*.example templates belong in bootstrap/clusters/. The user fills "
                       "these in and applies them by hand; never write them to disk here.")
sys.exit(0)
