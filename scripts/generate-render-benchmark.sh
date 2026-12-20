#!/usr/bin/env bash
set -euo pipefail
kubectl() { command kubectl --context mall-apne2-mgmt -n benchmark --request-timeout=90s "$@"; }
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
batch="b$(date -u +%Y%m%d%H%M%S)-$$"
targets=(c8i.xlarge m8i.xlarge c9g.xlarge m9g.xlarge c8g.xlarge c7i.xlarge c7g.xlarge)
force=false
if [[ ${1:-} == --force ]]; then force=true; shift; fi
instances=("${targets[@]}")
if (( $# )); then instances=("$@"); fi

manifest() {
    local instance=$1 arch pool=benchmark-server taint=benchmark resources='{}'
    if [[ $instance == g6.xlarge ]]; then
        arch=amd64
        pool=render-l4
        taint=render-l4
        resources='{limits: {nvidia.com/gpu: 1}}'
    else
        if [[ " ${targets[*]} " != *" $instance "* ]]; then
            echo "Unsupported target $instance" >&2
            return 1
        fi
        arch=$(awk -v i="$instance" '$1==i{print $2}' config/instances-4vcpu.txt)
        case "$arch" in
            x86_64) arch=amd64 ;;
            arm64) ;;
            *) echo "Unknown target $instance" >&2; return 1 ;;
        esac
    fi
    sed "s/INSTANCE_SAFE/${instance//./-}/g" benchmarks/render/render.yaml |
        sed "s/INSTANCE_TYPE/$instance/g" | sed "s/BATCH_ID/$batch/g" |
        sed "s/ARCH/$arch/g" | sed "s/NODE_POOL/$pool/g" |
        sed "s/TAINT_KEY/$taint/g" | sed "s|RESOURCE_SPEC|$resources|g"
}

if [[ ${1:-} == --manifest ]]; then manifest "$2"; exit; fi
for instance in "${instances[@]}"; do manifest "$instance" >/dev/null; done
work=$(mktemp -d)
cleanup() {
    rm -r -- "$work"
    if (( ${status:-1} != 0 )); then
        echo "Check uncollected jobs with: kubectl --context mall-apne2-mgmt -n benchmark get jobs -l render-batch=$batch" >&2
    fi
}
trap cleanup EXIT
trap 'exit 1' INT TERM
python3 benchmarks/render/prepare.py "${CURIOUS_ROOT:?set CURIOUS_ROOT}" "$work/assets"
tar czf "$work/input.tgz" -C "$work/assets" .
echo "Batch $batch"
run() {
    local instance=$1 job="render-${1//./-}-$batch" pod phase
    local dir="results/render/$1"
    mkdir -p "$dir"
    exec {lock_fd}<"$dir"
    flock -n "$lock_fd" || { echo "Already running $instance" >&2; return 1; }
    if [[ $force == false && -f $dir/job.log ]] && grep -qx COMPLETE "$dir/job.log"; then
        echo "$instance already complete"
        return
    fi
    manifest "$instance" | kubectl create -f -
    for ((i=0;i<60;i++)); do
        pod=$(kubectl get pod -l "job-name=$job" -o jsonpath='{.items[*].metadata.name}')
        if [[ -n $pod ]] && [[ $(kubectl get pod "$pod" -o jsonpath='{.status.phase}') == Running ]]; then
            break
        fi
        sleep 5
    done
    if ((i==60)); then
        kubectl delete job "$job" --wait=false --ignore-not-found
        echo "FAILED:unscheduled $instance"
        return 1
    fi
    for ((i=0;i<12;i++)); do
        if kubectl exec -i "$pod" -- bash -ec 'test -f /work/.ready || (tar xzf - -C /work && touch /work/.ready)' < "$work/input.tgz"; then
            break
        fi
        sleep 5
    done
    if ((i==12)); then
        kubectl delete job "$job" --wait=false --ignore-not-found
        echo "FAILED:upload $instance"
        return 1
    fi
    while true; do
        for ((i=0;i<5;i++)); do
            if phase=$(kubectl get pod "$pod" -o jsonpath='{.status.phase}'); then break; fi
            sleep 5
        done
        if ((i==5)); then echo "FAILED:poll $instance"; return 1; fi
        if [[ $phase == Failed || $phase == Succeeded ]]; then break; fi
        sleep 15
    done
    for ((i=0;i<5;i++)); do
        if kubectl logs "$pod" >"$work/$instance.log"; then break; fi
        sleep 5
    done
    if ((i==5)); then echo "FAILED:logs $instance"; return 1; fi
    if [[ $phase != Succeeded ]] || ! grep -qx COMPLETE "$work/$instance.log"; then
        tail -30 "$work/$instance.log" >&2
        kubectl delete job "$job" --wait=false --ignore-not-found
        echo "FAILED:$instance"
        return 1
    fi
    grep -E '^(INSTANCE:|ARCH:|Python |ffmpeg version |EGL:|MODEL |RENDER |TTS |COMPLETE$)' "$work/$instance.log" > "$dir/job.log.tmp"
    mv "$dir/job.log.tmp" "$dir/job.log"
    kubectl delete job "$job" --wait=false
    echo "Done $instance"
}
pids=()
for instance in "${instances[@]}"; do
    run "$instance" &
    pids+=("$!")
done
status=0
for pid in "${pids[@]}"; do wait "$pid" || status=1; done
exit "$status"
