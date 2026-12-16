#!/bin/bash
# ab.sh <binA> <binB> [VAR=value ...]: A/B of two built binaries ($OMK/bin/<name>) on this host, same data, fresh
# instances of the same age, env VAR=value applied to both. Steps:
#   1. ombench serial (--iters $ITERS, default 5) in order A,B and again in order B,A (each also rotates per iteration)
#   2. ombench with 6 concurrent requests (--iters $ITERS6, default 2)
#   3. ../diffout.py A vs B over ../bench-urls.tsv and the URL files in $OMK_IDENTITY_URLS (space separated), FlatBuffers
#      and JSON (byte identity)
# CPU per request = /proc/<pid>/task/*/schedstat of the server. Pinning: A on $OMK_CPUS_A (default 1,5), B on $OMK_CPUS_B (2,6),
# client on $OMK_CPUS_CLIENT (3,7); 1,5 etc. are SMT siblings of one physical core on an 8-thread host (check lscpu).
# Output: $OMK/results/<run>/ (serial-AB.json/.txt, serial-BA.*, c6.*, diffout.txt, meta.json, summary.txt)
source "$(dirname "$0")/common.sh"
A=${1:?binA}; B=${2:?binB}; shift 2
ITERS=${ITERS:-5}; ITERS6=${ITERS6:-2}
CA=${OMK_CPUS_A:-1,5}; CB=${OMK_CPUS_B:-2,6}; CC=${OMK_CPUS_CLIENT:-3,7}
exec 9>"$OMK/locks/cpu"; flock 9
RUN=${OMK_RUN:-$(date -u +%Y%m%dT%H%M%SZ)-$A-vs-$B}
R="$OMK/results/$RUN"; mkdir -p "$R"
IA="A.$A"; IB="B.$B"
cleanup() { "$KITVM/stop.sh" "$IA" "$IB" >/dev/null 2>&1 || true; }
trap cleanup EXIT
t0=$(date -u +%FT%TZ)
ua=$("$KITVM/serve.sh" "$IA" "$A" "$CA" 18081 "$@")
ub=$("$KITVM/serve.sh" "$IB" "$B" "$CB" 18082 "$@")
U="$KITVM/../bench-urls.tsv"
cl() { taskset -c "$CC" nice -n 5 python3 -I "$@"; }
echo "== serial A,B ($ITERS iters)"; cl "$KITVM/ombench.py" --urls "$U" --iters "$ITERS" --json "$R/serial-AB.json" "$IA" "$IB" | tee "$R/serial-AB.txt"
echo "== serial B,A ($ITERS iters)"; cl "$KITVM/ombench.py" --urls "$U" --iters "$ITERS" --json "$R/serial-BA.json" "$IB" "$IA" | tee "$R/serial-BA.txt"
echo "== concurrency 6 ($ITERS6 iters)"; cl "$KITVM/ombench.py" --urls "$U" --iters "$ITERS6" --concurrency 6 --json "$R/c6.json" "$IA" "$IB" | tee "$R/c6.txt"
echo "== identity"
cl "$KITVM/../diffout.py" "$ua" "$ub" "$U" ${OMK_IDENTITY_URLS:-} > "$R/diffout.txt"
tail -1 "$R/diffout.txt"; grep '^DIFF' "$R/diffout.txt" | head -5 || true
python3 -I - "$R" "$A" "$B" "$t0" "$*" <<'EOF'
import json, os, platform, sys
R, A, B, t0, env = sys.argv[1:]
omk = os.path.dirname(os.path.dirname(R))
def tot(f, i):
    d = json.load(open(f"{R}/{f}.json")); return sum(r["cpu_ms"][i] for r in d["rows"]), sum(r["latency_ms"][i] for r in d["rows"]), d
cpu_model = next((l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name")), "?")
a1, la1, d1 = tot("serial-AB", 0); b1, lb1, _ = tot("serial-AB", 1)
b2, lb2, d2 = tot("serial-BA", 0); a2, la2, _ = tot("serial-BA", 1)
a6, la6, d6 = tot("c6", 0); b6, lb6, _ = tot("c6", 1)
dl = [l for l in open(f"{R}/diffout.txt") if l.startswith("TOTAL")]
rev = lambda b: open(f"{omk}/bin/{b}/REV").read().split()
s = {"run": os.path.basename(R), "start": t0, "A": A, "B": B, "revA": rev(A), "revB": rev(B), "env": env, "cpu": cpu_model,
     "nproc": os.cpu_count(),
     "serial_cpu_ms": {"A": [a1, a2], "B": [b1, b2]}, "serial_cpu_B_vs_A_pct": [100 * (b1 / a1 - 1), 100 * (b2 / a2 - 1)],
     "serial_latency_ms": {"A": [la1, la2], "B": [lb1, lb2]},
     "c6_cpu_ms": {"A": a6, "B": b6}, "c6_cpu_B_vs_A_pct": 100 * (b6 / a6 - 1), "c6_latency_ms": {"A": la6, "B": lb6},
     "bench_rows_not_identical": [r["request"] for r in d1["rows"] if not r["identical"]],
     "anon_mb_after_c6": d6["anon_mb"], "diffout": dl[0].strip() if dl else None}
json.dump(s, open(f"{R}/meta.json", "w"), indent=1)
txt = (f"run {s['run']} on {cpu_model} ({s['nproc']} threads), env [{env}]\n"
       f"A = {A} {s['revA']}\nB = {B} {s['revB']}\n"
       f"serial CPU total (ms): A {a1:.0f} / {a2:.0f}, B {b1:.0f} / {b2:.0f}  ->  B vs A {s['serial_cpu_B_vs_A_pct'][0]:+.1f}% (order A,B), {s['serial_cpu_B_vs_A_pct'][1]:+.1f}% (order B,A)\n"
       f"serial latency total (ms): A {la1:.0f} / {la2:.0f}, B {lb1:.0f} / {lb2:.0f}\n"
       f"c6 CPU total (ms/request): A {a6:.0f}, B {b6:.0f}  ->  B vs A {s['c6_cpu_B_vs_A_pct']:+.1f}%; anon MB after c6 {d6['anon_mb']}\n"
       f"identity: {s['diffout']}; bench rows not identical: {len(s['bench_rows_not_identical'])}\n")
open(f"{R}/summary.txt", "w").write(txt); print(txt)
EOF
echo "RESULTS $R"
