#!/usr/bin/env bash
# 按 upstream/sources.json 锁定的 commit，把上游源码拉到 vendor/<name>/
# 只读拉取，不会改你的工作区。需要 git + python3。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${ROOT}/vendor"
mkdir -p "$DEST"

python3 - "$ROOT" "$DEST" <<'PY'
import json, os, subprocess, sys

root, dest = sys.argv[1], sys.argv[2]
data = json.load(open(os.path.join(root, "upstream", "sources.json"), encoding="utf-8"))

for u in data["upstreams"]:
    name = u["name"]
    url = u["url"]
    ref = u.get("commit") or u.get("ref")
    out = os.path.join(dest, name)
    if os.path.isdir(os.path.join(out, ".git")):
        print("[skip] %s 已存在" % name)
        continue
    print("[clone] %s @ %s" % (name, ref[:12]))
    subprocess.run(["git", "init", "-q", out], check=True)
    subprocess.run(["git", "-C", out, "remote", "add", "origin", url], check=True)
    subprocess.run(["git", "-C", out, "fetch", "--depth", "1", "origin", ref], check=True)
    subprocess.run(["git", "-C", out, "checkout", "-q", "FETCH_HEAD"], check=True)

print("done ->", dest)
PY