"""MySQL OLTP(sysbench) 원시 로그 파서 (2026-12 신규) — PostgreSQL(pgbench, parsers/postgres.py)과 같은 설계.

원격 토폴로지: 서버(MySQL 8.4 LTS)는 대상 인스턴스 단독, sysbench 클라이언트는 benchmark-client(c6in.2xlarge).
sysbench 10 테이블 × 100만 행(≈2.3GB — C 8GiB의 버퍼 풀 50%에도 들어감), 64 스레드·uniform·prepared, 측정 3종 각 60s:
  select : oltp_point_select(기본키 조회 1건/트랜잭션 — pgbench -S 대응)
  rw     : oltp_read_write(읽기 14 + 쓰기 4 질의/트랜잭션), innodb_flush_log_at_trx_commit=2 — 커밋이 redo fsync를 기다리지 않음(기본 지표)
  rw_sync: oltp_read_write, innodb_flush_log_at_trx_commit=1 — 커밋마다 redo fsync, EBS gp3 지연이 상한에 섞인다
템플릿 benchmarks/mysql/mysql-{server,benchmark}-remote.yaml, 원시 로그 results/mysql-remote/<inst>/run<N>.log.
키 이름은 postgres와 같게 둬서(select_tps / rw_tps / rw_sync_tps / *_server_cpu / ping_ms) 포화·배치 점검 placement()를 그대로 쓴다.
"""
import re
import statistics

import analysis
from common import PRICE, RESULTS_DIR, canonical_instances, mean
from parsers.postgres import placement

TAGS = {"select": "SELECT", "rw": "ASYNC", "rw_sync": "SYNC"}
CPU_KEYS = {"user_ms": "MS_PER_TX_USER", "sys_ms": "MS_PER_TX_SYS", "irq_ms": "MS_PER_TX_IRQ", "ctxt": "CTXT_PER_TX"}


def _num(text, key):
    m = re.search(rf"^{key}: ([\d.]+)\s*$", text, re.M)
    return float(m.group(1)) if m else None


def parse_log(path):
    t = path.read_text(errors="replace")
    if "Benchmark Complete" not in t:
        return None
    out = {"init_sec": _num(t, "INIT_SEC"), "db_size_mb": _num(t, "DB_SIZE_MB"), "ping_ms": _num(t, "PING_LAT_MS")}
    for k, tag in TAGS.items():
        out[f"{k}_tps"] = _num(t, f"{tag}_TPS")
        out[f"{k}_qps"] = _num(t, f"{tag}_QPS")
        out[f"{k}_lat_ms"] = _num(t, f"{tag}_LAT_MS")
        out[f"{k}_p95_ms"] = _num(t, f"{tag}_LAT_P95_MS")
        out[f"{k}_errors"] = _num(t, f"{tag}_ERRORS")
        out[f"{k}_client_cpu"] = _num(t, f"{tag}_CLIENT_CPU_PCT")
        out[f"{k}_server_cpu"] = _num(t, f"{tag}_SERVER_CPU_PCT")
        for ck, suffix in CPU_KEYS.items():
            out[f"{k}_{ck}"] = _num(t, f"{tag}_{suffix}")
    return out


def build():
    base = RESULTS_DIR / "mysql-remote"
    instances, raw = {}, {}
    rep = {"rw_tps": {}, "select_tps": {}, "rw_sync_tps": {}}  # 첫 키 = 기본 지표(headline.analysis_key)
    for name in canonical_instances():
        d = base / name
        if not d.is_dir():
            continue
        runs = {}
        for lp in sorted(d.glob("run*.log")):
            r = parse_log(lp)
            if not r:
                continue
            raw.setdefault(name, []).append(r)
            for k, v in r.items():
                if v is not None:
                    runs.setdefault(k, []).append(v)
        if not runs.get("rw_tps"):
            continue
        instances[name] = {k: mean(v) for k, v in runs.items()}
        instances[name]["rw_tps_all"] = [round(v, 1) for v in runs["rw_tps"]]
        if runs.get("rw_server_cpu"):
            instances[name]["rw_server_cpu_min"] = min(runs["rw_server_cpu"])
        # 서버 CPU 중 커널(시스템 호출·문맥 전환)+인터럽트 비중 — PostgreSQL Graviton3 진단과 같은 분해
        for k in TAGS:
            u, s, q = (statistics.median(runs[f"{k}_{c}"]) if runs.get(f"{k}_{c}") else None for c in ("user_ms", "sys_ms", "irq_ms"))
            if None not in (u, s, q) and u + s + q > 0:
                instances[name][f"{k}_kernel_share"] = (s + q) / (u + s + q)
        for k in rep:
            rep[k][name] = runs.get(k, [])

    specs = {
        "rw_tps": {"label": "sysbench 읽기·쓰기 (비동기 커밋)", "unit": "TPS", "direction": "max"},
        "select_tps": {"label": "sysbench 기본키 조회", "unit": "TPS", "direction": "max"},
        "rw_sync_tps": {"label": "sysbench 읽기·쓰기 (동기 커밋)", "unit": "TPS", "direction": "max"},
    }
    summaries, blocks = analysis.report(rep, specs, PRICE)
    plc = placement(raw) if raw else None
    for n, r in summaries.items():
        if n in instances:
            instances[n]["r"] = r
    errs = sum(r.get(f"{k}_errors") or 0 for rs in raw.values() for r in rs for k in TAGS)
    return {
        "benchmark": "mysql",
        "coverage": len(instances),
        "headline": {"field": "rw_tps", "direction": "max", "label": "읽기·쓰기 TPS", "unit": "TPS"},
        "notes": {
            "method": "MySQL 8.4 LTS 서버(대상 인스턴스 단독, innodb_buffer_pool_size=RAM 50%, 바이너리 로그 끔) + sysbench 1.0 클라이언트"
                      "(c6in.2xlarge, 같은 AZ). 10 테이블 × 100만 행(≈2.3GB, 전 인스턴스 버퍼 풀 안), 64 스레드·uniform·prepared, 회차마다 "
                      "30s 워밍업 후 기본키 조회 / 읽기·쓰기 비동기 커밋(flush_log_at_trx_commit=2) / 동기 커밋(=1) 각 60s. 5회 반복. "
                      "PostgreSQL 탭과 같은 원격 설계(64 클라이언트, 회차마다 단일 연결 지연·서버 CPU 기록).",
            "caveat": "프로세서 비교 기준은 비동기 커밋 읽기·쓰기다 — 기본키 조회는 트랜잭션이 짧아 빠른 인스턴스에서 클라이언트 왕복·클라이언트 처리량에 묶일 수 있고(값은 하한), 동기 커밋은 커밋마다 redo fsync를 기다린다(포화 여부는 탭의 포화 점검 절). "
                      "sysbench 트랜잭션(18 질의)과 pgbench TPC-B 트랜잭션(5 질의)은 크기가 달라 두 DB의 TPS 절댓값은 비교하지 않는다.",
        },
        "ignored_errors": errs,
        "instances": instances,
        "analysis": blocks,
        "placement": plc,
    }
