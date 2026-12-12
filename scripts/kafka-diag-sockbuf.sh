#!/bin/bash
# Kafka 베이스라인 고지연 진단 2단계 (2026-12): 소켓 버퍼 고정이 원인인지 같은 브로커 호스트에서 검증.
# 1단계(kafka-diag-pilot.sh)에서 느림/빠름이 타입·AZ·클라이언트가 아니라 브로커 호스트를 따라가고, 느린 호스트는
# 같은 처리량에서도 요청 왕복이 ~4배였다. 가설: 브로커 socket.receive.buffer.bytes 기본 102400(자동 조정 꺼짐)과
# producer send.buffer.bytes 131072 때문에 단일 연결 처리량 ≤ 창 ÷ RTT → 호스트 간 RTT가 크면 상한이 내려간다.
# 라운드마다(새 호스트) 브로커 기본값으로 base ×2 → 같은 노드에서 브로커를 소켓 버퍼 -1(OS 자동 조정)로 재기동 →
# producer도 -1로 autobuf ×2. 진단 클라이언트는 브로커까지 TCP 연결 시간(≈RTT)도 기록.
# 로그: results/kafka-diag/sockbuf/round<X>/<inst>/<variant>-run<N>.log
# 사용: scripts/kafka-diag-sockbuf.sh [types...]  (기본: c7g m7gd r7gd m6in)   ROUNDS="A B C"
set -uo pipefail
kubectl(){ command kubectl --context mall-apne2-mgmt "$@"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"
BM="$BASE_DIR/benchmarks/kafka"
OUT="$BASE_DIR/results/kafka-diag/sockbuf"
INSTANCE_FILE="$BASE_DIR/config/instances-4vcpu.txt"
NS=benchmark
KAFKA_VERSION="3.9.1"
ROUNDS="${ROUNDS:-A B C}"
log(){ echo "[$(date '+%H:%M:%S')] $*"; }
get_arch(){ local a; a=$(awk -v i="$1" '$1==i{print $2}' "$INSTANCE_FILE"); [ "$a" = arm64 ] && echo arm64 || echo amd64; }
find_pod(){ local p; for t in 1 2 3 4 5; do
  p=$(kubectl get pods -n "$NS" -l job-name="$1" --no-headers -o custom-columns=":metadata.name" 2>/dev/null | head -1)
  [ -n "$p" ] && { echo "$p"; return 0; }; sleep 2; done; return 1; }
node_meta(){ kubectl get node "$1" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone} {.spec.providerID}' 2>/dev/null; }
broker_node(){ kubectl get pods -n "$NS" -l "app=kafka-server,instance-type=$1" --field-selector=status.phase=Running -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null; }

client(){ # <inst> <safe> <dir> <variant> <run> <props> <node> <zone> <iid> <broker_sockbuf>
  local inst=$1 safe=$2 dir=$3 name=$4 run=$5 props=$6 node=$7 zone=$8 iid=$9 sb=${10} lf job pod cnode cmeta
  lf="$dir/${name}-run${run}.log"; [ -s "$lf" ] && grep -q '===== Complete' "$lf" && return
  job="kafka-diag-${safe}-${name}-run${run}"
  sed "s/INSTANCE_SAFE/${safe}/g" "$BM/kafka-benchmark-diag.yaml" | sed "s/INSTANCE_TYPE/${inst}/g" \
    | sed "s/RUN_NUMBER/${run}/g" | sed "s/KAFKA_VERSION/${KAFKA_VERSION}/g" \
    | sed "s/DIAG_VARIANT/${name}/g" | sed "s/DIAG_TPUT/-1/g" | sed "s|DIAG_PROPS|${props}|g" \
    | kubectl apply -f - >/dev/null 2>&1
  if kubectl wait --for=condition=complete "job/$job" -n "$NS" --timeout=900s >/dev/null 2>&1; then
    pod=$(find_pod "$job"); cnode=$(kubectl get pod -n "$NS" "$pod" -o jsonpath='{.spec.nodeName}' 2>/dev/null); cmeta=$(node_meta "$cnode")
    { echo "SERVER_NODE: $node"; echo "SERVER_ZONE: $zone"; echo "SERVER_INSTANCE_ID: $iid"
      echo "CLIENT_INSTANCE_ID: ${cmeta##*/}"; echo "BROKER_SOCKET_BUFFERS: $sb"; kubectl logs -n "$NS" "$pod" 2>/dev/null; } > "$lf"
    grep -q '===== Complete' "$lf" && log "$inst $name-run$run 수집" || log "$inst $name-run$run 로그 불완전"
  else
    log "$inst $name-run$run 실패/타임아웃"
  fi
  kubectl delete job "$job" -n "$NS" --wait=false >/dev/null 2>&1
}

round(){ # <inst> <round>  → 마지막 줄에 사용한 노드 이름 출력(해제용)
  local inst=$1 r=$2 safe arch dir node node2 zone pid sbset
  safe=$(echo "$inst" | tr '.' '-'); arch=$(get_arch "$inst"); dir="$OUT/round$r/$inst"; mkdir -p "$dir"
  sed "s/INSTANCE_SAFE/${safe}/g" "$BM/kafka-server.yaml" | sed "s/INSTANCE_TYPE/${inst}/g" \
    | sed "s/KAFKA_VERSION/${KAFKA_VERSION}/g" | sed "s|kubernetes.io/arch: ARCH|kubernetes.io/arch: ${arch}|g" \
    | kubectl apply -f - >/dev/null 2>&1
  kubectl wait --for=condition=available "deployment/kafka-server-${safe}" -n "$NS" --timeout=900s >/dev/null 2>&1 \
    || { log "$inst round$r 브로커 기동 실패"; return 1; }
  node=$(broker_node "$inst"); read -r zone pid <<< "$(node_meta "$node")"
  log "$inst round$r 브로커 $node $zone ${pid##*/}"
  client "$inst" "$safe" "$dir" base 1 "" "$node" "$zone" "${pid##*/}" default
  client "$inst" "$safe" "$dir" base 2 "" "$node" "$zone" "${pid##*/}" default
  # 같은 노드에서 소켓 버퍼 자동 조정으로 재기동(Recreate) — 노드가 그대로 비어 있어 같은 노드로 돌아온다
  kubectl set env "deployment/kafka-server-${safe}" -n "$NS" KAFKA_SOCKET_RECEIVE_BUFFER_BYTES=-1 KAFKA_SOCKET_SEND_BUFFER_BYTES=-1 >/dev/null
  kubectl rollout status "deployment/kafka-server-${safe}" -n "$NS" --timeout=600s >/dev/null 2>&1
  sleep 15; node2=$(broker_node "$inst")
  sbset=$(kubectl logs -n "$NS" -l "app=kafka-server,instance-type=${inst}" --tail=-1 2>/dev/null | grep -m1 -E 'socket.receive.buffer.bytes = ' | awk '{print $NF}')
  log "$inst round$r 재기동 노드 $node2 (같은 노드: $([ "$node" = "$node2" ] && echo yes || echo NO)) socket.receive.buffer.bytes=$sbset"
  if [ "$node" = "$node2" ]; then
    client "$inst" "$safe" "$dir" autobuf 1 "send.buffer.bytes=-1 receive.buffer.bytes=-1" "$node" "$zone" "${pid##*/}" "-1(log:$sbset)"
    client "$inst" "$safe" "$dir" autobuf 2 "send.buffer.bytes=-1 receive.buffer.bytes=-1" "$node" "$zone" "${pid##*/}" "-1(log:$sbset)"
  fi
  kubectl delete deployment,service -n "$NS" "kafka-server-${safe}" --wait=true >/dev/null 2>&1
  kubectl delete pvc -n "$NS" "kafka-data-${safe}" --wait=false >/dev/null 2>&1
  echo "$node $node2" > "$dir/.nodes"
}

chain(){ local inst=$1 r dir
  for r in $ROUNDS; do
    round "$inst" "$r" || round "$inst" "$r"
    dir="$OUT/round$r/$inst"
    [ -s "$dir/.nodes" ] && "$SCRIPT_DIR/release-benchmark-nodes.sh" --nodes $(cat "$dir/.nodes")
  done
  log "$inst 끝"
}

TYPES=("$@"); [ ${#TYPES[@]} -eq 0 ] && TYPES=(c7g.xlarge m7gd.xlarge r7gd.xlarge m6in.xlarge)
kubectl apply -f "$BM/kafka-storageclass.yaml" >/dev/null 2>&1
mkdir -p "$OUT/logs"
SAMPLER_APP=kafka-diag-sampler OUT="$BASE_DIR/results/kafka-diag/sampler" INTERVAL=30 "$SCRIPT_DIR/collect-node-sampler.sh" > "$OUT/logs/sampler.log" 2>&1 & SP=$!
CP=()
for t in "${TYPES[@]}"; do chain "$t" > "$OUT/logs/$t.log" 2>&1 & CP+=($!); done
wait "${CP[@]}"
sleep 45; kill "$SP" 2>/dev/null
log "전체 끝: $(find "$OUT" -path '*/round*' -name '*-run*.log' -size +0 | wc -l) 로그"
