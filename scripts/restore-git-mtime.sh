#!/usr/bin/env bash
set -euo pipefail

# 将所有 Git 跟踪文件的 mtime 还原为各自最后一次提交的时间戳。
# 在 CI 中配合 actions/checkout@v4 (fetch-depth: 0) 与 actions/cache@v4 使用，
# 避免 checkout 将未修改文件（如 Vendor/CodeEditTextView）的时间戳刷成当前时间导致全量重编。

python3 - <<'PY'
import os
import subprocess

tracked = {
    p for p in subprocess.check_output(["git", "ls-files", "-z"]).decode("utf-8").split("\0") if p
}
mtimes = {}
raw = subprocess.check_output(
    ["git", "log", "--format=format:%x00COMMIT:%ct%x00", "--name-only", "-z", "--no-renames", "-m", "--first-parent"]
).decode("utf-8", errors="surrogateescape")

cur_ts = None
for token in raw.split("\0"):
    token = token.lstrip("\n")
    if not token:
        continue
    if token.startswith("COMMIT:"):
        cur_ts = int(token[7:])
    elif cur_ts is not None and token in tracked and token not in mtimes:
        mtimes[token] = cur_ts
        if len(mtimes) == len(tracked):
            break

restored = 0
for path, ts in mtimes.items():
    if os.path.islink(path) or not os.path.exists(path):
        continue
    os.utime(path, (ts, ts))
    restored += 1

print(f"Restored git commit mtime for {restored}/{len(tracked)} tracked files")
PY
