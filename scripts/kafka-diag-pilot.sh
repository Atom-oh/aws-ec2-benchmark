#!/bin/bash
# Kafka 베이스라인 고지연 진단 파일럿 (2026-12).
# 베이스라인에서 produce 지연 70~150ms·처리량 ~200MB/s로 갈리는 인스턴스와 ~1ms·~280MB/s인 인스턴스를
# 같은 세션·호스트 3대(라운드마다 노드를 지워 새 EC2 호스트)에서 다시 재고, 조건을 바꿔 원인을 가린다:
#   base   — 베이스라인과 같은 produce(무제한) ×2
#   thr150 — --throughput 150000 rec/s(≈146MB/s, 느린 무리 상한 아래) ×1 → 지연이 ~1ms로 떨어지면 버퍼 대기
#   buf128 — buffer.memory 128MiB(기본 32MiB의 4배) ×1 → 지연이 ~4배가 되면 지연 = 버퍼 ÷ 처리량
# 로그: results/kafka-diag/round<X>/<inst>/<variant>-run<N>.log (앞에 SERVER_NODE/ZONE/INSTANCE_ID 헤더)
# 진단 샘플러: benchmarks/kafka/kafka-diag-sampler.yaml → results/kafka-diag/sampler/<type>/<node>.log
# 사용: scripts/kafka-diag-pilot.sh [types...]  (기본: c8i c7g c8g c7gd)   ROUNDS="A B C"
set -uo pipefail
kubectl(){ command kubectl --context mall-apne2-mgmt "$@"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"
BM="$BASE_DIR/benchmarks/kafka"
OUT="$BASE_DIR/results/kafka-diag"
INSTANCE_FILE="$BASE_DIR/config/instances-4vcpu.txt"
NS=benchmark
KAFKA_VERSION="3.9.1"
ROUNDS="${ROUNDS:-A B C}"
JOB_TIMEOUT=900
VARIANTS=("base:1:-1:" "base:2:-1:" "thr150:1:150000:" "buf128:1:-1:buffer.memory=134217728")
log(){ echo "[$(date '+%H:%M:%S')] $*"; }
get_arch(){ local a; a=$(awk -v i="$1" '$1==i{print $2}' "$INSTANCE_FILE"); [ "$a" = arm64 ] && echo arm64 || echo amd64; }
find_pod(){ local p; for t in 1 2 3 4 5; do
  p=$(kubectl get pods -n "$NS" -l job-name="$1" --no-headers -o custom-columns=":metadata.name" 2>/dev/null | head -1)
  [ -n "$p" ] && { echo "$p"; return 0; }; sleep 2; done; return 1; }
node_meta(){ kubectl get node "$1" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone} {.spec.providerID}' 2>/dev/null; }

round(){ # <inst> <round>
  local inst=$1 r=$2 safe arch dir node zone pid
  safe=$(echo "$inst" | tr '.' '-'); arch=$(get_arch "$inst"); dir="$OUT/round$r/$inst"; mkdir -p "$dir"
  sed "s/INSTANCE_SAFE/${safe}/g" "$BM/kafka-server.yaml" | sed "s/INSTANCE_TYPE/${inst}/g" \
    | sed "s/KAFKA_VERSION/${KAFKA_VERSION}/g" | sed "s|kubernetes.io/arch: ARCH|kubernetes.io/arch: ${arch}|g" \
    | kubectl apply -f - >/dev/null 2>&1 || { sleep 5; log "$inst apply 재시도"; return 1; }
  if ! kubectl wait --for=condition=available "deployment/kafka-server-${safe}" -n "$NS" --timeout=900s >/dev/null 2>&1; then
    log "$inst round$r 브로커 기동 실패"; return 1
  fi
  node=$(kubectl get pods -n "$NS" -l "app=kafka-server,instance-type=${inst}" -o jsonpath='{.items[0].spec.nodeName}')
  read -r zone pid <<< "$(node_meta "$node")"
  log "$inst round$r 브로커 $node $zone ${pid##*/}"
  local v name run tput props lf job pod cnode cmeta
  for v in "${VARIANTS[@]}"; do
    IFS=: read -r name run tput props <<< "$v"
    lf="$dir/${name}-run${run}.log"; [ -s "$lf" ] && grep -q '===== Complete' "$lf" && continue
    job="kafka-diag-${safe}-${name}-run${run}"
    sed "s/INSTANCE_SAFE/${safe}/g" "$BM/kafka-benchmark-diag.yaml" | sed "s/INSTANCE_TYPE/${inst}/g" \
      | sed "s/RUN_NUMBER/${run}/g" | sed "s/KAFKA_VERSION/${KAFKA_VERSION}/g" \
      | sed "s/DIAG_VARIANT/${name}/g" | sed "s/DIAG_TPUT/${tput}/g" | sed "s|DIAG_PROPS|${props}|g" \
      | kubectl apply -f - >/dev/null 2>&1
    if kubectl wait --for=condition=complete "job/$job" -n "$NS" --timeout="${JOB_TIMEOUT}s" >/dev/null 2>&1; then
      pod=$(find_pod "$job")
      cnode=$(kubectl get pod -n "$NS" "$pod" -o jsonpath='{.spec.nodeName}' 2>/dev/null)
      cmeta=$(node_meta "$cnode")
      { echo "SERVER_NODE: $node"; echo "SERVER_ZONE: $zone"; echo "SERVER_INSTANCE_ID: ${pid##*/}"
        echo "CLIENT_INSTANCE_ID: ${cmeta##*/}"; kubectl logs -n "$NS" "$pod" 2>/dev/null; } > "$lf"
      grep -q '===== Complete' "$lf" && log "$inst round$r $name-run$run 수집" || log "$inst round$r $name-run$run 로그 불완전"
    else
      log "$inst round$r $name-run$run 실패/타임아웃"
    fi
    kubectl delete job "$job" -n "$NS" --wait=false >/dev/null 2>&1
  done
  kubectl delete deployment,service -n "$NS" "kafka-server-${safe}" --wait=true >/dev/null 2>&1
  kubectl delete pvc -n "$NS" "kafka-data-${safe}" --wait=false >/dev/null 2>&1
}

chain(){ local inst=$1 r
  "$SCRIPT_DIR/release-benchmark-nodes.sh" "$inst"
  for r in $ROUNDS; do
    round "$inst" "$r" || round "$inst" "$r"
    "$SCRIPT_DIR/release-benchmark-nodes.sh" "$inst"
  done
  log "$inst 끝"
}

TYPES=("$@"); [ ${#TYPES[@]} -eq 0 ] && TYPES=(c8i.xlarge c7g.xlarge c8g.xlarge c7gd.xlarge)
kubectl apply -f "$BM/kafka-storageclass.yaml" >/dev/null 2>&1
kubectl apply -f "$BM/kafka-diag-sampler.yaml" >/dev/null
mkdir -p "$OUT/logs"
SAMPLER_APP=kafka-diag-sampler OUT="$OUT/sampler" INTERVAL=30 "$SCRIPT_DIR/collect-node-sampler.sh" > "$OUT/logs/sampler.log" 2>&1 & SP=$!
CP=()
for t in "${TYPES[@]}"; do chain "$t" > "$OUT/logs/$t.log" 2>&1 & CP+=($!); done
wait "${CP[@]}"
sleep 45; kill "$SP" 2>/dev/null
log "전체 끝: $(find "$OUT" -path '*/round*' -name '*-run*.log' -size +0 | wc -l) 로그"
