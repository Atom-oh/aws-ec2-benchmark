#!/bin/bash
# 같은 세션 재측정용: 다음 라운드가 새 EC2 호스트에서 돌도록 benchmark-server 노드를 비운다.
# DaemonSet 외 파드가 없는 노드의 nodeclaim만 삭제하고, 지운 노드가 사라질 때까지 기다린다.
# (benchmark-server NodePool 중단 예산을 다른 세션 노드가 잡고 있으면 빈 노드가 자동 회수되지 않는다 — CLAUDE.md)
# 사용:
#   release-benchmark-nodes.sh <instance-type> ...       그 타입의 benchmark-server 노드 전부(빈 것만), 다 사라질 때까지 대기
#   release-benchmark-nodes.sh --nodes <node-name> ...   지정 노드만(여러 벤치마크를 동시에 돌릴 때 — 남의 노드를 기다리지 않음)
# 노드풀 라벨로 한정: 같은 타입이 platform 등 다른 노드풀에도 있다(예: c7g.xlarge).
set -uo pipefail
kubectl(){ command kubectl --context mall-apne2-mgmt "$@"; }
log(){ echo "[$(date '+%H:%M:%S')] $*"; }
POOL=benchmark-server
BUSY_WAIT="${BUSY_WAIT:-180}"   # 사용 중인 노드가 비기를 기다리는 최대 초. 0 = 빈 노드만 바로 처리

release_node(){ # <node> — 빌 때까지 최대 3분 대기 후 nodeclaim 삭제. 삭제했으면 0
  local n=$1 busy=1 pool nc i
  pool=$(kubectl get node "$n" -o jsonpath='{.metadata.labels.karpenter\.sh/nodepool}' 2>/dev/null) || return 1
  [ "$pool" = "$POOL" ] || { log "$n: 노드풀 $pool — 대상 아님"; return 1; }
  for i in $(seq 0 $((BUSY_WAIT / 5))); do
    busy=$(kubectl get pods -A --field-selector spec.nodeName="$n" -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].kind}{"\n"}{end}' 2>/dev/null | grep -vc DaemonSet)
    [ "$busy" = 0 ] && break; [ "$i" -lt $((BUSY_WAIT / 5)) ] && sleep 5
  done
  [ "$busy" = 0 ] || { log "$n 아직 사용 중 — 건너뜀"; return 1; }
  nc=$(kubectl get nodeclaim -o jsonpath="{range .items[?(@.status.nodeName=='$n')]}{.metadata.name}{end}" 2>/dev/null)
  [ -n "$nc" ] || return 1
  kubectl delete nodeclaim "$nc" --wait=false >/dev/null 2>&1 && log "nodeclaim $nc($n) 삭제"
}
wait_gone(){ # <node>...
  local n i left
  for i in $(seq 1 60); do
    left=0; for n in "$@"; do kubectl get node "$n" >/dev/null 2>&1 && left=$((left+1)); done
    [ "$left" = 0 ] && return 0; sleep 10
  done
  log "노드 ${left}개가 10분 안에 안 사라짐: $*"
}

if [ "${1:-}" = "--nodes" ]; then
  shift; deleted=()
  for n in $(printf '%s\n' "$@" | sort -u); do release_node "$n" && deleted+=("$n"); done
  [ ${#deleted[@]} -gt 0 ] && wait_gone "${deleted[@]}"
  exit 0
fi
for t in "$@"; do
  sel="node.kubernetes.io/instance-type=$t,karpenter.sh/nodepool=$POOL"
  for n in $(kubectl get nodes -l "$sel" -o name 2>/dev/null | sed 's|node/||'); do release_node "$n"; done
  gone=false
  for i in $(seq 1 60); do [ -z "$(kubectl get nodes -l "$sel" -o name 2>/dev/null)" ] && { gone=true; break; }; sleep 10; done
  [ "$gone" = true ] || log "$t 노드가 10분 안에 안 사라짐"
done
