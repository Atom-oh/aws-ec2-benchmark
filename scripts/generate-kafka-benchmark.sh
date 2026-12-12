#!/bin/bash
# Kafka 벤치마크 실행: 인스턴스별 브로커(Deployment) 1개 배포 → 클라이언트 Job 5회 순차 실행
# (produce+consume) → 로그 수집 → 브로커 정리. 인스턴스 간에는 완전 병렬.
set -uo pipefail

# 공유 kubeconfig 환경 대비: 다른 동시 세션이 current-context를 바꿔도 영향받지 않도록 고정.
kubectl(){ command kubectl --context mall-apne2-mgmt "$@"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$SCRIPT_DIR")"
NAME="kafka"
RESULTS_DIR="${RESULTS_DIR:-$BASE_DIR/results/$NAME}"
BENCHMARK_DIR="$BASE_DIR/benchmarks/$NAME"
SERVER_TEMPLATE="$BENCHMARK_DIR/kafka-server.yaml"
CLIENT_TEMPLATE="$BENCHMARK_DIR/kafka-benchmark.yaml"
INSTANCE_FILE="$BASE_DIR/config/instances-4vcpu.txt"
NAMESPACE="benchmark"
RUNS=5
MAX_PARALLEL="${MAX_PARALLEL:-0}"   # 0 = 전 인스턴스 동시(기존 동작). 공유 워크스테이션 pids 한도 때문에 보통 10
# SOCKET_AUTOTUNE=1: 브로커 socket.{receive,send}.buffer.bytes와 producer/consumer {send,receive}.buffer.bytes를 -1(OS 자동 조정)로.
# 기본값(브로커 수신 102400, producer 송신 131072, consumer 수신 65536)은 단일 연결 처리량을 창 ÷ RTT로 묶어, 같은 AZ 안에서도
# 연결 RTT가 ~0.6ms인 호스트 쌍이면 ~200MB/s에 막힌다(2026-12 진단, results/kafka-diag/sockbuf).
SOCKET_AUTOTUNE="${SOCKET_AUTOTUNE:-0}"
JOB_TIMEOUT=1200         # produce(5M x1KB) + consume, over network — generous headroom
SCHED_WAIT=300           # server pod not Running within this → unschedulable, skip instance
KAFKA_VERSION="3.9.1"

FORCE_RERUN=false; [ "${1:-}" == "--force" ] && FORCE_RERUN=true
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log(){ echo -e "[$(date '+%H:%M:%S')] $*"; }

# arch from column 2 of the instance file (x86_64/arm64). awk, NOT a name regex (CLAUDE.md 교훈).
get_arch(){ local a; a=$(awk -v i="$1" '$1==i{print $2}' "$INSTANCE_FILE"); [ "$a" = arm64 ] && echo arm64 || echo amd64; }

if [ -n "${INSTANCES_OVERRIDE:-}" ]; then read -ra INSTANCES <<< "$INSTANCES_OVERRIDE"
else mapfile -t INSTANCES < <(grep -vE '^\s*#|^\s*$' "$INSTANCE_FILE" | awk '{print $1}'); fi
log "인스턴스 ${#INSTANCES[@]}개"

kubectl apply -f "$BENCHMARK_DIR/kafka-storageclass.yaml" >/dev/null 2>&1

# 서버 Deployment pod가 SCHED_WAIT 내 Running에 도달하면 0, 아니면 1(스케줄 불가)
wait_server_schedulable(){ local instance="$1" t p; for t in $(seq 1 $((SCHED_WAIT/5))); do
  p=$(kubectl get pods -n "$NAMESPACE" -l "app=kafka-server,instance-type=${instance}" --no-headers -o jsonpath='{.items[0].status.phase}' 2>/dev/null)
  [ "$p" = Running ] && return 0; sleep 5; done; return 1; }

# pod 조회 재시도(최대 5회) — job-name 라벨 조회가 API 순간 부하로 빈 값을 줄 때가 있어,
# 재시도 없이 바로 실패로 넘기면 "수집 완료" 로그는 찍히는데 실제로는 빈 로그가 남는 버그가 생김.
find_pod(){ local job="$1" p; for t in 1 2 3 4 5; do
  p=$(kubectl get pods -n "$NAMESPACE" -l job-name="$job" --no-headers -o custom-columns=":metadata.name" 2>/dev/null | head -1)
  [ -n "$p" ] && { echo "$p"; return 0; }; sleep 2; done; return 1; }

server_tpl(){ if [ "$SOCKET_AUTOTUNE" = 1 ]; then
  sed 's|^\( *\)export KAFKA_NUM_PARTITIONS=4|&\n\1export KAFKA_SOCKET_RECEIVE_BUFFER_BYTES=-1\n\1export KAFKA_SOCKET_SEND_BUFFER_BYTES=-1|' "$SERVER_TEMPLATE"
  else cat "$SERVER_TEMPLATE"; fi; }
client_tpl(){ if [ "$SOCKET_AUTOTUNE" = 1 ]; then
  sed 's|batch.size=131072 \\$|batch.size=131072 send.buffer.bytes=-1 receive.buffer.bytes=-1 \\|' "$CLIENT_TEMPLATE" \
    | sed 's|^\( *\)CONSUME_OUT=\$(kafka-consumer-perf-test.sh \\$|\1printf "receive.buffer.bytes=-1\\nsend.buffer.bytes=-1\\n" > /tmp/autobuf.properties\n&|' \
    | sed 's|--messages "\${RECORDS}" \\$|--messages "${RECORDS}" --consumer.config /tmp/autobuf.properties \\|'
  else cat "$CLIENT_TEMPLATE"; fi; }
broker_sockbuf(){ kubectl logs -n "$NAMESPACE" -l "app=kafka-server,instance-type=$1" --tail=-1 2>/dev/null \
  | grep -m1 -E '^\s+socket\.receive\.buffer\.bytes = ' | awk '{print $NF}'; }

run_instance(){
  local instance="$1" safe arch; safe=$(echo "$instance"|tr '.' '-'); arch=$(get_arch "$instance")
  mkdir -p "$RESULTS_DIR/$instance"

  # 이미 5회 로그 모두 있으면 서버 배포 자체를 스킵 (재개 가능)
  local done_count=0
  for RUN in $(seq 1 "$RUNS"); do [ -s "$RESULTS_DIR/$instance/run${RUN}.log" ] && done_count=$((done_count+1)); done
  if [ "$FORCE_RERUN" = false ] && [ "$done_count" -eq "$RUNS" ]; then
    log "${GREEN}스킵(완료됨)${NC}: $instance"; return
  fi

  server_tpl \
    | sed "s/INSTANCE_SAFE/${safe}/g" | sed "s/INSTANCE_TYPE/${instance}/g" \
    | sed "s/KAFKA_VERSION/${KAFKA_VERSION}/g" \
    | sed "s|kubernetes.io/arch: ARCH|kubernetes.io/arch: ${arch}|g" \
    | kubectl apply -f - >/dev/null 2>&1

  if ! wait_server_schedulable "$instance"; then
    log "${YELLOW}브로커 스케줄 불가 — skip${NC}: $instance"
    kubectl delete deployment "kafka-server-${safe}" -n "$NAMESPACE" --wait=false >/dev/null 2>&1
    kubectl delete service "kafka-server-${safe}" -n "$NAMESPACE" --wait=false >/dev/null 2>&1
    kubectl delete pvc "kafka-data-${safe}" -n "$NAMESPACE" --wait=false >/dev/null 2>&1
    return
  fi
  kubectl wait --for=condition=available "deployment/kafka-server-${safe}" -n "$NAMESPACE" --timeout=300s >/dev/null 2>&1
  local snode sbuf; snode=$(kubectl get pods -n "$NAMESPACE" -l "app=kafka-server,instance-type=${instance}" -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null)
  sbuf=$(broker_sockbuf "$instance")

  for RUN in $(seq 1 "$RUNS"); do
    local lf="$RESULTS_DIR/$instance/run${RUN}.log"
    [ "$FORCE_RERUN" = false ] && [ -s "$lf" ] && continue     # resumable: skip done runs
    local job="kafka-bench-${safe}-run${RUN}"
    client_tpl \
      | sed "s/INSTANCE_SAFE/${safe}/g" | sed "s/INSTANCE_TYPE/${instance}/g" \
      | sed "s/RUN_NUMBER/${RUN}/g"     | sed "s/KAFKA_VERSION/${KAFKA_VERSION}/g" \
      | kubectl apply -f - >/dev/null 2>&1

    if kubectl wait --for=condition=complete "job/$job" -n "$NAMESPACE" --timeout="${JOB_TIMEOUT}s" >/dev/null 2>&1; then
      local pod; pod=$(find_pod "$job")
      if [ -n "$pod" ] && { echo "SERVER_NODE: $snode"; echo "BROKER_SOCKET_RECEIVE_BUFFER: $sbuf"; kubectl logs -n "$NAMESPACE" "$pod"; } > "$lf" 2>/dev/null && grep -q PRODUCE "$lf"; then
        log "${GREEN}수집${NC}: $instance run$RUN"
      else
        log "${RED}실패(로그 수집 불가, pod=${pod:-없음})${NC}: $instance run$RUN"
      fi
    else
      log "${RED}실패/타임아웃${NC}: $instance run$RUN"
      local pod; pod=$(find_pod "$job")
      [ -n "$pod" ] && kubectl logs -n "$NAMESPACE" "$pod" > "$lf" 2>/dev/null
    fi
    kubectl delete job "$job" -n "$NAMESPACE" --wait=false >/dev/null 2>&1
  done

  kubectl delete deployment "kafka-server-${safe}" -n "$NAMESPACE" --wait=false >/dev/null 2>&1
  kubectl delete service "kafka-server-${safe}" -n "$NAMESPACE" --wait=false >/dev/null 2>&1
  kubectl delete pvc "kafka-data-${safe}" -n "$NAMESPACE" --wait=false >/dev/null 2>&1
  log "[$instance] 완료"
}

# full-parallel: launch all instances, single wait (NodePool CPU limit throttles, skip handles flex)
for instance in "${INSTANCES[@]}"; do
  if [ "$MAX_PARALLEL" -gt 0 ]; then while [ "$(jobs -rp | wc -l)" -ge "$MAX_PARALLEL" ]; do sleep 10; done; fi
  run_instance "$instance" &
done
wait
log "${GREEN}전체 완료${NC}: $(find "$RESULTS_DIR" -name 'run*.log' -size +0 | wc -l) 로그"
# python3 scripts/generate-kafka-report.py
