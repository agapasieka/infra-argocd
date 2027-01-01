#!/usr/bin/env python3
"""PreToolUse hook for infra-argocd (Bash | Write | Edit | MultiEdit).

1. GitOps: Argo CD owns the clusters. Mutating kubectl commands against a live
   cluster cause drift, so they need the user's OK (client dry-runs, get,
   kustomize, port-forward are fine). In auto/bypass modes an "ask" is never
   shown to a human, so it becomes a deny.
2. Never write a filled-in cluster secret: only *.example files may live in
   bootstrap/clusters/.

Shell parsing is quote-aware and unwraps bash -c / su -c / eval / ssh host '…'
/ $(…) / backticks / sudo, xargs, timeout … so wrapped kubectl is still seen,
while text that only mentions kubectl (commit messages, echo) is not.
Self-contained on purpose: works without the user's global ~/.claude hooks.
This guards against accidents. Read-only kubeconfig/RBAC is the real boundary.
"""
import json
import os
import re
import shlex
import sys

MUTATING = {"apply", "create", "patch", "edit", "replace", "scale", "annotate",
            "label", "set", "rollout", "delete", "drain", "cordon", "uncordon", "taint"}
# kubectl global flags that take a separate value (before the subcommand)
KUBECTL_VALUE_FLAGS = {"-n", "--namespace", "--context", "--kubeconfig", "--cluster",
                       "--user", "-s", "--server", "--as", "--token"}
NO_PROMPT_MODES = {"auto", "bypassPermissions", "dontAsk"}

WRAPPERS = {"sudo", "command", "env", "time", "nohup", "exec", "xargs", "doas",
            "nice", "ionice", "timeout", "caffeinate", "stdbuf", "watch"}
VALUE_FLAGS = {"-u", "-g", "-I", "-n", "-d", "-P", "-L", "-s", "-k", "-C", "-E"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "fish"}
SHELL_KEYWORDS = {"if", "then", "else", "elif", "do", "while", "until", "!", "{", "}"}
SEPARATORS = {";", "&&", "||", "|", "&", "(", ")", ";;", "|&"}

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


# ---- shell parsing (same approach as the global guard-bash.py) ----

def split_commands(cmd):
    """Quote-aware split into simple commands (lists of tokens)."""
    lex = shlex.shlex(cmd.replace("\n", " ; "), posix=True, punctuation_chars=";&|()")
    lex.whitespace_split = True
    lex.commenters = "#"
    try:
        toks = list(lex)
    except ValueError:  # unbalanced quotes: fall back to a crude split
        toks = re.split(r"\s+|(?=[;&|()])|(?<=[;&|()])", cmd)
    cur = []
    for t in toks:
        if not t:
            continue
        if t in SEPARATORS or set(t) <= set(";&|()"):
            if cur:
                yield cur
            cur = []
        else:
            cur.append(t)
    if cur:
        yield cur


def strip_wrappers(toks):
    """Drop VAR=val, shell keywords, wrapper commands and their flags."""
    while toks:
        head = os.path.basename(toks[0])
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", toks[0]) or toks[0] in SHELL_KEYWORDS:
            toks = toks[1:]
        elif head in WRAPPERS:
            toks = toks[1:]
            while toks and toks[0].startswith("-"):
                toks = toks[2:] if toks[0] in VALUE_FLAGS else toks[1:]
            if head == "timeout" and toks and re.match(r"^\d", toks[0]):
                toks = toks[1:]
        else:
            return toks
    return toks


def inner_commands(toks):
    """Commands nested inside a runner: bash -c '…', eval …, su -c '…', ssh host '…'."""
    head = os.path.basename(toks[0])
    if head in SHELLS or head == "su":
        for i, t in enumerate(toks[1:-1], 1):
            if t == "-c" or (t.startswith("-") and not t.startswith("--") and t.endswith("c")):
                return [toks[i + 1]]
    if head == "eval":
        return [" ".join(toks[1:])]
    if head == "ssh":
        i = 1
        while i < len(toks) and toks[i].startswith("-"):
            i += 2 if toks[i] in {"-i", "-p", "-l", "-o", "-F", "-J", "-L", "-R", "-D"} else 1
        if i + 1 < len(toks):
            return [" ".join(toks[i + 1:])]
    return []


def segments(cmd, depth=0):
    """Yield the token list of every simple command, including nested ones."""
    if depth > 3:
        return
    for sub in re.findall(r"\$\(([^()]*)\)|`([^`]*)`", cmd):
        yield from segments(sub[0] or sub[1], depth + 1)
    for toks in split_commands(re.sub(r"`[^`]*`", " ", cmd)):
        toks = strip_wrappers(toks)
        if not toks:
            continue
        yield toks
        for inner in inner_commands(toks):
            yield from segments(inner, depth + 1)


def kubectl_subcommand(toks):
    if os.path.basename(toks[0]) != "kubectl":
        return None
    i = 1
    while i < len(toks):
        t = toks[i]
        if t.startswith("-"):
            i += 2 if t in KUBECTL_VALUE_FLAGS else 1
            continue
        return t
    return None


if tool == "Bash":
    cmd = ti.get("command") or ""
    for toks in segments(cmd):
        sub = kubectl_subcommand(toks)
        if sub not in MUTATING:
            continue
        if any(t.startswith("--dry-run") and not t.endswith("=none") for t in toks):
            continue
        decide("ask", f"GitOps repo: `{' '.join(toks)[:200]}` changes a live cluster outside "
                      "Argo CD (drift). Prefer committing the change under argocd/, base/ + clusters/ or appsets/. "
                      "Run it anyway?")

elif tool in {"Write", "Edit", "MultiEdit"}:
    path = ti.get("file_path") or ""
    root = os.environ.get("CLAUDE_PROJECT_DIR") or data.get("cwd") or ""
    full = os.path.realpath(os.path.join(root, os.path.expanduser(path)))
    secrets_dir = os.path.realpath(os.path.join(root, "bootstrap", "clusters"))
    # macOS filesystems are case-insensitive: compare lower-cased paths.
    f_l, d_l = full.lower(), secrets_dir.lower()
    inside = f_l != d_l and os.path.commonpath([f_l, d_l]) == d_l
    rel = os.path.relpath(full, root) if root else full
    if inside and not f_l.endswith(".example"):
        decide("deny", f"Blocked: '{rel}' would be a real cluster secret (token + CA). Only "
                       "*.example templates belong in bootstrap/clusters/. The user fills "
                       "these in and applies them by hand; never write them to disk here.")
sys.exit(0)
