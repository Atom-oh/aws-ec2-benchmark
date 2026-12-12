#!/bin/bash
# PostgreSQL Graviton3 진단 (2026-12-12): 본측정에서 c7g/c6g TPS가 1.04배뿐인(다른 네트워크 서버 벤치마크는 1.3~1.5배)
# 원인을 좁힌다. Graviton2/3/4 + Intel 6/7세대 대조군을 같은 세션에서 라운드 A/B(라운드마다 서버 노드를 지워 새 호스트) × 3회.
# 템플릿 benchmarks/postgres/postgres-benchmark-g3diag.yaml — 서버 CPU 범주별 분해·트랜잭션당 문맥 전환·서버 안 pgbench·
# 왕복 없는 서버 연산. 결과 results/postgres-g3diag/round<X>/<inst>/run<N>.log (파서 미참조, 진단용).
# 사용: scripts/postgres-g3-diag.sh   ROUNDS="A B" TYPES="..." RUNS=3
set -uo pipefail
kubectl(){ command kubectl --context mall-apne2-mgmt "$@"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"
OUT="$BASE_DIR/results/postgres-g3diag"
ROUNDS="${ROUNDS:-A B}"
RUNS="${RUNS:-3}"
# c7g(비 d, 본측정 먼 배치)·c7gd(d, 가까운 배치)를 모두 넣어 배치와 d 변형을 분리
TYPES="${TYPES:-c6g.xlarge c7g.xlarge c7gd.xlarge c8g.xlarge c6i.xlarge c7i.xlarge}"
log(){ echo "[$(date '+%H:%M:%S')] $*"; }

mkdir -p "$OUT"
ALLT=$(echo $TYPES | tr ' ' ',');
EMPTY=$(kubectl get nodes -l "node.kubernetes.io/instance-type in ($ALLT),karpenter.sh/nodepool=benchmark-server" -o name 2>/dev/null | sed 's|node/||')
[ -n "$EMPTY" ] && BUSY_WAIT=0 "$SCRIPT_DIR/release-benchmark-nodes.sh" --nodes $EMPTY

for r in $ROUNDS; do
  nf="$OUT/round$r.nodes"; : > "$nf"
  # 라운드 동안 서버 Pod가 올라간 노드를 기록(라운드 끝에 그 노드만 해제)
  ( while true; do
      kubectl get pods -n benchmark -l app=postgres-remote-server \
        -o jsonpath='{range .items[*]}{.metadata.labels.instance-type} {.spec.nodeName}{"\n"}{end}' 2>/dev/null \
        | awk -v ty=" $TYPES " 'index(ty, " "$1" ") && $2!=""{print $2}' >> "$nf"
      sleep 20
    done ) & tp=$!
  log "round$r 시작"
  RESULTS_DIR="$OUT/round$r" INSTANCES_OVERRIDE="$TYPES" SERVER_READY_TIMEOUT=600 JOB_TIMEOUT=2400 \
    "$SCRIPT_DIR/generate-cache-remote-benchmark.sh" postgres \
    "$BASE_DIR/benchmarks/postgres/postgres-server-remote.yaml" \
    "$BASE_DIR/benchmarks/postgres/postgres-benchmark-g3diag.yaml" postgres-remote-server "$RUNS" ap-northeast-2a
  kill "$tp" 2>/dev/null; wait "$tp" 2>/dev/null
  log "round$r 끝 — 노드: $(sort -u "$nf" | tr '\n' ' ')"
  "$SCRIPT_DIR/release-benchmark-nodes.sh" --nodes $(sort -u "$nf")
done
log "전체 끝"
