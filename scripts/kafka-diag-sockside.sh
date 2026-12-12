#!/bin/bash
# Kafka 베이스라인 고지연 진단 3단계 (2026-12): 소켓 버퍼 중 어느 쪽(브로커 수신 / producer 송신)이 상한을 거는지 분리.
# 2단계(kafka-diag-sockbuf.sh)에서 느린 호스트(연결 RTT ~0.6ms)는 양쪽 버퍼를 -1(OS 자동 조정)로 바꾸자 같은 노드에서
# 빠른 호스트 수준으로 회복했다. 같은 노드에서 4조합 × 2회:
#   base(브로커 기본·클라이언트 기본) → clientbuf(클라이언트만 -1) → [브로커 -1로 재기동] → brokerbuf(브로커만 -1) → autobuf(양쪽 -1)
# 로그: results/kafka-diag/sockside/round<X>/<inst>/<variant>-run<N>.log  (BROKER_SOCKET_BUFFERS = 브로커 로그의 실제 설정값)
# 사용: scripts/kafka-diag-sockside.sh [types...]  (기본: c7g m7gd r7gd m6in)   ROUNDS="A B C"
set -uo pipefail
kubectl(){ command kubectl --context mall-apne2-mgmt "$@"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"
BM="$BASE_DIR/benchmarks/kafka"
OUT="$BASE_DIR/results/kafka-diag/sockside"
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

broker_sockbuf(){ # 브로커 로그의 실제 설정값 "recv/send"
  local l; l=$(kubectl logs -n "$NS" -l "app=kafka-server,instance-type=$1" --tail=-1 2>/dev/null)
  echo "$(grep -m1 -E '^\s+socket\.receive\.buffer\.bytes = ' <<< "$l" | awk '{print $NF}')/$(grep -m1 -E '^\s+socket\.send\.buffer\.bytes = ' <<< "$l" | awk '{print $NF}')"; }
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
  local inst=$1 r=$2 safe arch dir node node2 zone pid sb sb2
  safe=$(echo "$inst" | tr '.' '-'); arch=$(get_arch "$inst"); dir="$OUT/round$r/$inst"; mkdir -p "$dir"
  sed "s/INSTANCE_SAFE/${safe}/g" "$BM/kafka-server.yaml" | sed "s/INSTANCE_TYPE/${inst}/g" \
    | sed "s/KAFKA_VERSION/${KAFKA_VERSION}/g" | sed "s|kubernetes.io/arch: ARCH|kubernetes.io/arch: ${arch}|g" \
    | kubectl apply -f - >/dev/null 2>&1
  kubectl wait --for=condition=available "deployment/kafka-server-${safe}" -n "$NS" --timeout=900s >/dev/null 2>&1 \
    || { log "$inst round$r 브로커 기동 실패"; return 1; }
  node=$(broker_node "$inst"); read -r zone pid <<< "$(node_meta "$node")"
  log "$inst round$r 브로커 $node $zone ${pid##*/}"
  sb=$(broker_sockbuf "$inst")
  for n in 1 2; do client "$inst" "$safe" "$dir" base $n "" "$node" "$zone" "${pid##*/}" "$sb"; done
  for n in 1 2; do client "$inst" "$safe" "$dir" clientbuf $n "send.buffer.bytes=-1 receive.buffer.bytes=-1" "$node" "$zone" "${pid##*/}" "$sb"; done
  # 같은 노드에서 브로커 소켓 버퍼 자동 조정으로 재기동(Recreate) — 노드가 그대로 비어 있어 같은 노드로 돌아온다
  kubectl set env "deployment/kafka-server-${safe}" -n "$NS" KAFKA_SOCKET_RECEIVE_BUFFER_BYTES=-1 KAFKA_SOCKET_SEND_BUFFER_BYTES=-1 >/dev/null
  kubectl rollout status "deployment/kafka-server-${safe}" -n "$NS" --timeout=600s >/dev/null 2>&1
  sleep 15; node2=$(broker_node "$inst"); sb2=$(broker_sockbuf "$inst")
  log "$inst round$r 재기동 노드 $node2 (같은 노드: $([ "$node" = "$node2" ] && echo yes || echo NO)) 브로커 소켓 버퍼 $sb → $sb2"
  if [ "$node" = "$node2" ]; then
    for n in 1 2; do client "$inst" "$safe" "$dir" brokerbuf $n "" "$node" "$zone" "${pid##*/}" "$sb2"; done
    for n in 1 2; do client "$inst" "$safe" "$dir" autobuf $n "send.buffer.bytes=-1 receive.buffer.bytes=-1" "$node" "$zone" "${pid##*/}" "$sb2"; done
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
CP=()
for t in "${TYPES[@]}"; do chain "$t" > "$OUT/logs/$t.log" 2>&1 & CP+=($!); done
wait "${CP[@]}"
log "전체 끝: $(find "$OUT" -path '*/round*' -name '*-run*.log' -size +0 | wc -l) 로그"
