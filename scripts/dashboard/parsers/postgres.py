"""PostgreSQL OLTP(pgbench) 원시 로그 파서 (2026-12 신규).

원격 토폴로지: 서버(PostgreSQL 18.6)는 대상 인스턴스 단독, pgbench 클라이언트는 benchmark-client(c6in.2xlarge).
pgbench scale 100(≈1.5GB — C 8GiB 메모리에도 들어감), 클라이언트 64·스레드 6·prepared, 측정 3종 각 60s:
  select : -S 읽기 전용(기본키 조회)
  rw     : TPC-B 유사 쓰기, synchronous_commit=off — 커밋이 WAL fsync를 기다리지 않아 CPU 경로(기본 지표)
  rw_sync: TPC-B 유사 쓰기, synchronous_commit=on — 커밋마다 WAL fsync, EBS gp3 지연이 상한에 섞인다
템플릿 benchmarks/postgres/postgres-{server,benchmark}-remote.yaml, 원시 로그 results/postgres-remote/<inst>/run<N>.log.
32 클라이언트 1차 측정(results/postgres-remote-c32)은 클라이언트↔서버 호스트 왕복 지연이 큰 배치에서 서버 CPU가 포화되지 않아
TPS가 지연에 묶였다(2026-12 진단 results/postgres-diag{,2,3}) — 파서 미참조.
"""
import re

import analysis
from common import PRICE, RESULTS_DIR, canonical_instances, mean

TAGS = {"select": "SELECT", "rw": "ASYNC", "rw_sync": "SYNC"}


def _num(text, key):
    m = re.search(rf"^{key}: ([\d.]+)\s*$", text, re.M)
    return float(m.group(1)) if m else None


def parse_log(path):
    t = path.read_text(errors="replace")
    if "Benchmark Complete" not in t:
        return None
    out = {"init_sec": _num(t, "INIT_SEC"), "db_size_mb": _num(t, "DB_SIZE_MB")}
    for k, tag in TAGS.items():
        out[f"{k}_tps"] = _num(t, f"{tag}_TPS")
        out[f"{k}_lat_ms"] = _num(t, f"{tag}_LAT_MS")
        out[f"{k}_client_cpu"] = _num(t, f"{tag}_CLIENT_CPU_PCT")
        out[f"{k}_server_cpu"] = _num(t, f"{tag}_SERVER_CPU_PCT")
    out["ping_ms"] = _num(t, "PING_LAT_MS")
    return out


def build():
    base = RESULTS_DIR / "postgres-remote"
    instances = {}
    rep = {"rw_tps": {}, "select_tps": {}, "rw_sync_tps": {}}  # 첫 키 = 기본 지표(headline.analysis_key)
    fields = [f"{k}_{s}" for k in TAGS for s in ("tps", "lat_ms", "client_cpu", "server_cpu")] + ["ping_ms"]
    for name in canonical_instances():
        d = base / name
        if not d.is_dir():
            continue
        runs = {k: [] for k in fields + ["init_sec"]}
        for lp in sorted(d.glob("run*.log")):
            r = parse_log(lp)
            if not r:
                continue
            for k in runs:
                if r.get(k) is not None:
                    runs[k].append(r[k])
        if not runs["rw_tps"]:
            continue
        instances[name] = {k: mean(v) for k, v in runs.items() if v}
        instances[name]["rw_tps_all"] = [round(v, 1) for v in runs["rw_tps"]]
        if runs["rw_server_cpu"]:
            instances[name]["rw_server_cpu_min"] = min(runs["rw_server_cpu"])
        for k in rep:
            rep[k][name] = runs[k]

    specs = {
        "rw_tps": {"label": "pgbench TPC-B 쓰기 (비동기 커밋)", "unit": "TPS", "direction": "max"},
        "select_tps": {"label": "pgbench 읽기 전용", "unit": "TPS", "direction": "max"},
        "rw_sync_tps": {"label": "pgbench TPC-B 쓰기 (동기 커밋)", "unit": "TPS", "direction": "max"},
    }
    summaries, blocks = analysis.report(rep, specs, PRICE)
    for n, r in summaries.items():
        if n in instances:
            instances[n]["r"] = r
    return {
        "benchmark": "postgres",
        "coverage": len(instances),
        "headline": {"field": "rw_tps", "direction": "max", "label": "TPC-B TPS", "unit": "TPS"},
        "notes": {
            "method": "PostgreSQL 18.6 서버(대상 인스턴스 단독, shared_buffers=RAM 25%) + pgbench 클라이언트(c6in.2xlarge, 같은 AZ). "
                      "scale 100(≈1.5GB, 전 인스턴스 메모리 안), 64 클라이언트·6 스레드·prepared, 회차마다 30s 워밍업 후 "
                      "읽기 전용 / TPC-B 비동기 커밋 / TPC-B 동기 커밋 각 60s. 5회 반복. "
                      "64 클라이언트는 클라이언트↔서버 호스트 배치(왕복 지연 0.07~0.46ms)와 무관하게 서버 CPU를 포화시키는 최소 수준이다"
                      "(32는 먼 배치에서 서버 CPU 52~88%로 TPS가 지연에 묶였다 — 2026-12 진단).",
            "caveat": "동기 커밋(rw_sync)은 커밋마다 WAL fsync를 기다려 EBS gp3 지연(인스턴스 공통 볼륨 스펙)이 상한에 섞인다 — "
                      "CPU 비교는 비동기 커밋·읽기 전용 지표로 볼 것.",
        },
        "instances": instances,
        "analysis": blocks,
    }
