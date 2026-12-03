#!/usr/bin/env bash
# Local real test of isytask-metrics with bounded test processes.
#   - a busy loop (timeout-bounded) must read ~100/ncpu % of the machine
#   - an idle sleeper must read a TRUE 0 (not cold, not null)
#   - an exited PID must not be returned
#   - the value is compared against an independent /proc/<pid>/stat delta taken
#     over a DIFFERENT window (no shared snapshot): explicit tolerance.
# Usage: scripts/metrics-smoke.sh [path/to/isytask-metrics]
set -euo pipefail
BIN="${1:-$(dirname "$0")/../zig-out/bin/isytask-metrics}"
NCPU=$(nproc)
TOL_PP=${TOL_PP:-3.0}   # tolerance, percentage points of the whole machine

# bounded by construction: the loop ends by itself after 20 s
python3 -c 'import time
e = time.time() + 20
while time.time() < e: pass' &
BUSY=$!
sleep 20 &
IDLE=$!
trap 'kill $BUSY $IDLE 2>/dev/null || true' EXIT
sleep 0.3

# independent reference: utime+stime delta over 1 s, read directly from /proc
ticks() { awk '{print $14+$15}' "/proc/$1/stat"; }
t0=$(ticks $BUSY); s0=$(date +%s.%N); sleep 1; t1=$(ticks $BUSY); s1=$(date +%s.%N)
REF=$(python3 -c "print(100*($t1-$t0)/(($s1-$s0)*100*$NCPU))")

OUT_BUSY=$("$BIN" --pid "$BUSY" --interval-ms 1000)
OUT_IDLE=$("$BIN" --pid "$IDLE" --interval-ms 300)
DEAD_PID=$(sh -c 'echo $$')
OUT_DEAD=$("$BIN" --pid "$DEAD_PID" --interval-ms 100)

python3 - "$NCPU" "$REF" "$TOL_PP" "$OUT_BUSY" "$OUT_IDLE" "$OUT_DEAD" <<'EOF'
import json, sys
ncpu, ref, tol = int(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3])
busy, idle, dead = (json.loads(x) for x in sys.argv[4:7])
assert busy["schema"] == "isytask.process-metrics" and busy["version"] == 1
assert len(busy["host"]["boot_id"]) == 36
b = busy["processes"][0]
expect = 100.0 / ncpu
print(f"busy pid={b['pid']} cpu_pct={b['cpu_pct']} expected~{expect:.2f} independent_ref={ref:.2f} tol=±{tol}pp")
assert b["cpu_unknown"] is None and b["cpu_pct"] is not None
assert abs(b["cpu_pct"] - ref) <= tol, "isytask-metrics vs independent /proc delta outside tolerance"
assert abs(b["cpu_pct"] - expect) <= tol, "busy loop should use one core"
for k in ("cmdline", "exe", "env", "user", "argv"):
    assert k not in b, f"must not expose {k}"
i = idle["processes"][0]
print(f"idle pid={i['pid']} cpu_pct={i['cpu_pct']} cpu_unknown={i['cpu_unknown']}")
assert i["cpu_pct"] == 0 and i["cpu_unknown"] is None, "idle must be a true zero, not cold"
assert dead["returned"] == 0 and dead["processes"] == [], "exited pid must not be returned"
ov = busy["overhead"]
print(f"overhead: sample {ov['second_sample_ms']} ms, self cpu {ov['self_cpu_ms']} ms, {ov['procs_scanned']} procs, interval {busy['interval_ms']} ms")
print("metrics-smoke: OK")
EOF
