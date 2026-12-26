#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"

SKIP_BUILD=0
REPORT_ONLY=0
LINES=100000

for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=1 ;;
    --report-only) REPORT_ONLY=1 ;;
    --lines=*) LINES="${arg#--lines=}" ;;
    -h|--help)
      echo "用法：bash scripts/bench.sh [--skip-build] [--report-only] [--lines=100000]"
      exit 0
      ;;
    *)
      echo "未知参数：$arg" >&2
      exit 1
      ;;
  esac
done

# 可通过环境变量覆盖的默认性能预算
BUDGET_COLD_START_MS="${BUDGET_COLD_START_MS:-1500}"
BUDGET_FOOTPRINT_CODE_MB="${BUDGET_FOOTPRINT_CODE_MB:-350}"
BUDGET_FOOTPRINT_LOG_MB="${BUDGET_FOOTPRINT_LOG_MB:-350}"
BUDGET_HIGHLIGHT_P50_MS="${BUDGET_HIGHLIGHT_P50_MS:-15}"
BUDGET_HIGHLIGHT_P95_MS="${BUDGET_HIGHLIGHT_P95_MS:-40}"
BUDGET_SCROLL_P50_MS="${BUDGET_SCROLL_P50_MS:-16}"
BUDGET_SCROLL_P95_MS="${BUDGET_SCROLL_P95_MS:-33}"

if [ "$SKIP_BUILD" -eq 0 ]; then
  echo "=== [BENCH] 编译 Release 构建产物 ==="
  swift build -c release
fi

BIN_PATH="$PROJECT_DIR/.build/release/SwiftFlash"
if [ ! -x "$BIN_PATH" ]; then
  echo "未找到 Release 可执行文件：$BIN_PATH" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/swiftflash-bench.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

CODE_FILE="$TMP_DIR/large_code.swift"
LOG_FILE="$TMP_DIR/large_log.log"
REPORT_CODE="$TMP_DIR/report_code.json"
REPORT_LOG="$TMP_DIR/report_log.json"

echo "=== [BENCH] 生成临时基准样本（${LINES} 行源码与 >5MiB 日志）==="
python3 - "$CODE_FILE" "$LOG_FILE" "$LINES" <<'PY'
import sys
from pathlib import Path

code_path = Path(sys.argv[1])
log_path = Path(sys.argv[2])
lines = int(sys.argv[3])

with code_path.open("w", encoding="utf-8") as f:
    f.write("import Foundation\n\n")
    written = 2
    idx = 0
    while written < lines:
        f.write(
            f"// Block {idx}: sample benchmark function\n"
            f"struct BenchItem_{idx}: Sendable {{\n"
            f"    let id: Int = {idx}\n"
            f"    let label: String = \"item-{idx}\"\n"
            f"    func compute(_ factor: Int) -> Int {{ return id * factor + {idx % 97} }}\n"
            f"}}\n"
        )
        written += 6
        idx += 1

target_bytes = 6 * 1024 * 1024
line_template = "2026-12-26T16:00:00.123Z [INFO] worker-04 request_id=abc123def456 latency_ms=12.34 status=200 path=/api/v1/items/benchmark\n"
with log_path.open("w", encoding="utf-8") as f:
    size = 0
    i = 0
    while size < target_bytes:
        chunk = f"{i:07d} {line_template}"
        f.write(chunk)
        size += len(chunk)
        i += 1

print(f"  code: {code_path.stat().st_size / (1024*1024):.2f} MiB (~{lines} lines)")
print(f"  log : {log_path.stat().st_size / (1024*1024):.2f} MiB ({i} lines)")
PY

run_case() {
  local label="$1"
  local fixture="$2"
  local report="$3"
  echo "=== [BENCH] 运行场景：$label ==="
  SWIFTFLASH_BENCH=1 \
  SWIFTFLASH_BENCH_AUTOSCROLL=1 \
  SWIFTFLASH_BENCH_EXIT=1 \
  SWIFTFLASH_BENCH_OUT="$report" \
  "$BIN_PATH" "$fixture" > "$TMP_DIR/${label}.stdout" 2> "$TMP_DIR/${label}.stderr" &
  local pid=$!

  local waited=0
  local max_wait=45
  while kill -0 "$pid" 2>/dev/null; do
    sleep 0.5
    waited=$((waited + 1))
    if [ "$waited" -ge $((max_wait * 2)) ]; then
      echo "场景 $label 超时 (${max_wait}s)，终止进程 $pid" >&2
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      return 1
    fi
  done
  wait "$pid" || true

  if [ ! -s "$report" ]; then
    # Fallback: parse SWIFTFLASH_BENCH_JSON line from stdout
    python3 - "$TMP_DIR/${label}.stdout" "$report" <<'PY'
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text(encoding="utf-8", errors="ignore")
for line in text.splitlines():
    if line.startswith("SWIFTFLASH_BENCH_JSON:"):
        Path(sys.argv[2]).write_text(line.split(":", 1)[1], encoding="utf-8")
        break
PY
  fi

  if [ ! -s "$report" ]; then
    echo "场景 $label 未产出基准 JSON 报告" >&2
    tail -n 20 "$TMP_DIR/${label}.stderr" >&2 || true
    return 1
  fi
}

run_case "large_code" "$CODE_FILE" "$REPORT_CODE"
run_case "large_log" "$LOG_FILE" "$REPORT_LOG"

echo "=== [BENCH] 汇总与预算门禁检查 ==="
python3 - "$REPORT_CODE" "$REPORT_LOG" "$REPORT_ONLY" \
  "$BUDGET_COLD_START_MS" "$BUDGET_FOOTPRINT_CODE_MB" "$BUDGET_FOOTPRINT_LOG_MB" \
  "$BUDGET_HIGHLIGHT_P50_MS" "$BUDGET_HIGHLIGHT_P95_MS" \
  "$BUDGET_SCROLL_P50_MS" "$BUDGET_SCROLL_P95_MS" <<'PY'
import json
import sys
from pathlib import Path

code = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
log = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
report_only = sys.argv[3] == "1"

b_cold = float(sys.argv[4])
b_fp_code = float(sys.argv[5])
b_fp_log = float(sys.argv[6])
b_hl_p50 = float(sys.argv[7])
b_hl_p95 = float(sys.argv[8])
b_sc_p50 = float(sys.argv[9])
b_sc_p95 = float(sys.argv[10])

rows = [
    ("Cold Start → First Frame (code)", code.get("coldStartToFirstFrameMs"), b_cold, "ms"),
    ("Large Source Open Time", code.get("fileOpenMs"), 2000.0, "ms"),
    ("Large Source Peak Footprint", code.get("peakPhysicalFootprintMB"), b_fp_code, "MB"),
    ("Large Log (>5MiB) Open Time", log.get("fileOpenMs"), 2000.0, "ms"),
    ("Large Log Peak Footprint", log.get("peakPhysicalFootprintMB"), b_fp_log, "MB"),
    ("Highlight Tokenize p50 (code)", code.get("highlightP50Ms"), b_hl_p50, "ms"),
    ("Highlight Tokenize p95 (code)", code.get("highlightP95Ms"), b_hl_p95, "ms"),
    ("Scroll Frame p50 (code)", code.get("scrollFrameP50Ms"), b_sc_p50, "ms"),
    ("Scroll Frame p95 (code)", code.get("scrollFrameP95Ms"), b_sc_p95, "ms"),
]

print(f"| {'Metric':<34} | {'Measured':>10} | {'Budget':>10} | {'Status':>6} |")
print(f"|{'-'*36}|{'-'*12}|{'-'*12}|{'-'*8}|")

failed = False
for name, measured, budget, unit in rows:
    if measured is None:
        status = "SKIP"
        val_str = "N/A"
    else:
        ok = measured <= budget
        status = "PASS" if ok else "FAIL"
        if not ok:
            failed = True
        val_str = f"{measured:.2f} {unit}"
    print(f"| {name:<34} | {val_str:>10} | {budget:>7.1f} {unit:<2} | {status:>6} |")

if failed and not report_only:
    print("\n[BENCH] 存在超出性能预算的指标！", file=sys.stderr)
    sys.exit(2)
print("\n[BENCH] 完成。")
PY
