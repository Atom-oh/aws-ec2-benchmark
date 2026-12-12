#!/bin/bash
# 8세대 Graviton/Intel 짝 같은 세션·호스트 3대 재측정 (2026-12).
# 종합 판정표에서 Graviton ÷ Intel 가격 대비 성능이 0.85~1.15라 호스트 편차(SpringBoot 재측정에서 최대 13~33%)로
# 판정이 뒤집힐 수 있는 칸만 다시 잰다. 벤치마크마다 라운드 A/B/C(라운드마다 그 벤치마크 서버가 쓴 노드를 지워
# 새 EC2 호스트)를 돌리고, 벤치마크끼리는 병렬. 측정 조건은 각 정본 실행기 그대로(출력 폴더만 다름).
#   결과: results/hostcheck/<bench>/round<X>/<inst>/...   (SpringBoot r8g/r8i만 results/springboot-clock/round<X>/ —
#         기존 같은 세션 재측정 파서가 그 폴더를 읽는다)
# 사용: scripts/hostcheck-8gen.sh [bench ...]   (기본: 전부)   ROUNDS="A B C"
set -uo pipefail
kubectl(){ command kubectl --context mall-apne2-mgmt "$@"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"
OUT="$BASE_DIR/results/hostcheck"
ROUNDS="${ROUNDS:-A B C}"
log(){ echo "[$(date '+%H:%M:%S')] $*"; }
C8="c8g.xlarge c8i.xlarge"; M8="m8g.xlarge m8i.xlarge"; R8="r8g.xlarge r8i.xlarge"

# bench → "타입 목록|서버 app 라벨"
declare -A TYPES=([kafka-max]="$C8 $M8 $R8" [valkey-io4]="$C8 $M8 $R8" [redis-io4]="$C8" [iperf3]="$C8"
                  [redis]="$M8" [valkey]="$M8" [springboot]="$R8" [postgres]="$C8 $M8 $R8")
declare -A LABEL=([kafka-max]=kafka-server [valkey-io4]=valkey-io4-remote-server [redis-io4]=redis-io4-remote-server
                  [iperf3]=iperf3-server [redis]=redis-remote-server [valkey]=valkey-remote-server [springboot]=springboot-server
                  [postgres]=postgres-remote-server)

cache(){ # <name> <server-tpl> <client-tpl> <label> <round> <types>
  RESULTS_DIR="$OUT/$1/round$5" INSTANCES_OVERRIDE="$6" "$SCRIPT_DIR/generate-cache-remote-benchmark.sh" \
    "$1" "$BASE_DIR/$2" "$BASE_DIR/$3" "$4" 5 ap-northeast-2a; }
run_round(){ # <bench> <round>
  local b=$1 r=$2 t="${TYPES[$1]}" i pids=()
  case "$b" in
    redis)      cache redis benchmarks/redis/redis-server-remote.yaml benchmarks/redis/redis-benchmark-remote.yaml redis-remote-server "$r" "$t" ;;
    valkey)     cache valkey benchmarks/valkey/valkey-server-remote.yaml benchmarks/valkey/valkey-benchmark-remote.yaml valkey-remote-server "$r" "$t" ;;
    redis-io4)  cache redis-io4 benchmarks/redis-io4/redis-io4-server-remote.yaml benchmarks/redis/redis-benchmark-remote.yaml redis-io4-remote-server "$r" "$t" ;;
    valkey-io4) cache valkey-io4 benchmarks/valkey-io4/valkey-io4-server-remote.yaml benchmarks/valkey/valkey-benchmark-remote.yaml valkey-io4-remote-server "$r" "$t" ;;
    postgres)   SERVER_READY_TIMEOUT=600 JOB_TIMEOUT=2400 cache postgres benchmarks/postgres/postgres-server-remote.yaml benchmarks/postgres/postgres-benchmark-remote.yaml postgres-remote-server "$r" "$t" ;;
    kafka-max)  RESULTS_DIR="$OUT/kafka-max/round$r" INSTANCES_OVERRIDE="$t" CODECS=uncompressed RUNS=5 "$SCRIPT_DIR/generate-kafka-max-benchmark.sh" ;;
    # 맨 wait 금지 — chain()의 track 무한 루프까지 기다려 멈춘다(2026-12-12 실제 발생). 띄운 PID만 기다릴 것.
    iperf3)     for i in $t; do OUTNAME="hostcheck/iperf3/round$r" "$SCRIPT_DIR/backfill-job.sh" iperf3 "$i" 5 & pids+=($!); done; wait "${pids[@]}" ;;
    springboot) for i in $t; do RESULTS_SUBDIR="springboot-clock/round$r" SKIP_COLDSTART=1 "$SCRIPT_DIR/backfill-springboot.sh" "$i" 5 & pids+=($!); done; wait "${pids[@]}" ;;
  esac
}
track(){ # <label> <types> <file> — 라운드 동안 서버 Pod가 올라간 노드를 기록(라운드 끝에 그 노드만 해제)
  local sel; sel="app=$1"
  while true; do
    kubectl get pods -n benchmark -l "$sel" -o jsonpath='{range .items[*]}{.metadata.labels.instance-type} {.spec.nodeName}{"\n"}{end}' 2>/dev/null \
      | awk -v ty=" $2 " 'index(ty, " "$1" ") && $2!=""{print $2}' >> "$3"
    sleep 20
  done
}
chain(){ local b=$1 r nf tp
  mkdir -p "$OUT/$b"
  for r in $ROUNDS; do
    nf="$OUT/$b/round$r.nodes"; : > "$nf"
    track "${LABEL[$b]}" "${TYPES[$b]}" "$nf" & tp=$!
    log "$b round$r 시작"
    run_round "$b" "$r"
    kill "$tp" 2>/dev/null; wait "$tp" 2>/dev/null
    log "$b round$r 끝 — 노드: $(sort -u "$nf" | tr '\n' ' ')"
    "$SCRIPT_DIR/release-benchmark-nodes.sh" --nodes $(sort -u "$nf")
  done
  log "$b 끝"
}

BENCHES=("$@"); [ ${#BENCHES[@]} -eq 0 ] && BENCHES=(kafka-max valkey-io4 redis-io4 iperf3 redis valkey springboot postgres)
mkdir -p "$OUT/logs"
# 시작 전 대상 타입의 빈 노드를 한 번 정리(이전 측정의 호스트 재사용 방지). 체인별로 하면 같은 타입을 쓰는
# 다른 체인의 서버 노드가 사라지길 기다리느라 멈춘다.
# 사용 중인 노드(다른 측정)는 기다리지 않는다(BUSY_WAIT=0) — 우리 서버는 그 노드에 못 들어간다(podAntiAffinity).
ALLT=$(for b in "${BENCHES[@]}"; do echo ${TYPES[$b]:-}; done | tr ' ' '\n' | sort -u | paste -sd, -)
EMPTY=$(kubectl get nodes -l "node.kubernetes.io/instance-type in ($ALLT),karpenter.sh/nodepool=benchmark-server" -o name 2>/dev/null | sed 's|node/||')
[ -n "$EMPTY" ] && BUSY_WAIT=0 "$SCRIPT_DIR/release-benchmark-nodes.sh" --nodes $EMPTY
CP=()
for b in "${BENCHES[@]}"; do
  [ -n "${TYPES[$b]:-}" ] || { log "알 수 없는 벤치마크: $b"; continue; }
  chain "$b" > "$OUT/logs/$b.log" 2>&1 & CP+=($!)
done
wait "${CP[@]}"
log "전체 끝"
