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
import json
import re
import statistics

import analysis
from common import HARDWARE_FILE, PRICE, RESULTS_DIR, canonical_instances, mean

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


SAT_PCT = 95  # 서버 CPU가 이보다 낮은 회차는 포화 미달(TPS가 왕복 지연이나 fsync에 묶였을 수 있음)
PING_BANDS = [(0.15, "가까움"), (0.35, "중간"), (float("inf"), "멂")]  # 본측정 단일 연결 지연 분포의 무리(~0.08 / ~0.25 / ~0.45ms~)


def _band(ping):
    return next(name for lim, name in PING_BANDS if ping < lim)


def placement(runs_by_inst):
    """포화 점검 + 같은 프로세서 안 호스트 배치 효과. runs_by_inst: {inst: [parse_log 결과, ...]}."""
    sat = {}
    for k in TAGS:
        cpus = [(n, r[f"{k}_server_cpu"]) for n, rs in runs_by_inst.items() for r in rs if r.get(f"{k}_server_cpu") is not None]
        if not cpus:
            continue
        low = sorted({n for n, c in cpus if c < SAT_PCT})
        low_pings = [r["ping_ms"] for rs in runs_by_inst.values() for r in rs
                     if r.get(f"{k}_server_cpu") is not None and r[f"{k}_server_cpu"] < SAT_PCT and r.get("ping_ms") is not None]
        sat[k] = {"min": min(c for _, c in cpus), "median": statistics.median(c for _, c in cpus),
                  "below": sum(c < SAT_PCT for _, c in cpus), "n": len(cpus), "low_instances": low,
                  "low_ping_min": min(low_pings) if low_pings else None}
    hw = json.loads(HARDWARE_FILE.read_text())["instances"] if HARDWARE_FILE.exists() else {}
    procs = {}
    for n, rs in runs_by_inst.items():
        proc = hw.get(n, {}).get("processor")
        pings = [r["ping_ms"] for r in rs if r.get("ping_ms") is not None]
        tps = [r["rw_tps"] for r in rs if r.get("rw_tps") is not None]
        cpu = [r["rw_server_cpu"] for r in rs if r.get("rw_server_cpu") is not None]
        if proc and pings and tps:
            ping = statistics.median(pings)
            procs.setdefault(proc, []).append({"name": n, "tps": statistics.median(tps), "ping_ms": round(ping, 3),
                                               "band": _band(ping), "server_cpu": statistics.median(cpu) if cpu else None})
    groups = []
    for proc, ms in procs.items():
        if len(ms) < 2:
            continue
        ms.sort(key=lambda m: -m["tps"])
        by_band = {}
        for m in ms:
            by_band.setdefault(m["band"], []).append(m["tps"])
        meds = {b: statistics.median(v) for b, v in by_band.items()}
        groups.append({"processor": proc, "members": ms, "spread": ms[0]["tps"] / ms[-1]["tps"] - 1,
                       "band_medians": meds,
                       # 같은 프로세서 안에서 가까운 배치 무리 ÷ 먼 배치 무리(둘 다 있을 때만)
                       "near_over_far": (meds[min(meds, key=[b for _, b in PING_BANDS].index)] /
                                         meds[max(meds, key=[b for _, b in PING_BANDS].index)] - 1) if len(meds) > 1 else None})
    groups.sort(key=lambda g: -g["spread"])
    return {"sat_pct": SAT_PCT, "saturation": sat, "groups": groups,
            "bands": [{"lt": lim if lim != float("inf") else None, "name": n} for lim, n in PING_BANDS]}


# Graviton3 진단(2026-12-12, scripts/postgres-g3-diag.sh): 본측정 c7g/c6g가 1.04배뿐인 원인을 좁힌다.
# 테스트마다 한 경로씩 뺀다 — 원격(본측정 조건) → 서버 안 유닉스 소켓(네트워크 없음) → 왕복·문맥 전환이 거의 없는 서버 연산.
G3_TESTS = [("SELECT", "원격 읽기 전용 · 64"), ("ASYNC", "원격 TPC-B 비동기 · 64"),
            ("LOCAL_S64", "서버 안 읽기 전용 · 64"), ("LOCAL_S4", "서버 안 읽기 전용 · 4"),
            ("LOCAL_ASYNC64", "서버 안 TPC-B 비동기 · 64"),
            ("SEQSCAN", "순차 스캔 집계 · 4 세션"), ("PLPGSQL", "PL/pgSQL 루프 · 4 세션")]
G3_CPU_TAGS = ["SELECT", "ASYNC", "LOCAL_S4"]  # 트랜잭션당 CPU 시간을 범주별로 비교할 테스트
G3_PAIRS = [("c7g.xlarge", "c6g.xlarge", "Graviton3 ÷ Graviton2"), ("c7gd.xlarge", "c6g.xlarge", "Graviton3(d) ÷ Graviton2"),
            ("c8g.xlarge", "c7g.xlarge", "Graviton4 ÷ Graviton3"), ("c7i.xlarge", "c6i.xlarge", "Intel 7세대 ÷ 6세대")]
SWITCH_FAMILY_PAIRS = [("{f}7g", "{f}6g"), ("{f}8g", "{f}7g"), ("{f}7i", "{f}6i")]


def _stressng_switch(name):
    """stress-ng switch(파이프 문맥 전환) bogo ops/s 회차 중앙값 — 같은 인스턴스의 커널 문맥 전환 속도."""
    v = []
    for lp in sorted((RESULTS_DIR / "stress-ng" / name).glob("run*.log")):
        m = re.search(r"\] switch\s+\d+\s+[\d.]+\s+[\d.]+\s+[\d.]+\s+([\d.]+)", lp.read_text(errors="replace"))
        if m:
            v.append(float(m.group(1)))
    return statistics.median(v) if v else None


def g3diag():
    base = RESULTS_DIR / "postgres-g3diag"
    if not base.is_dir():
        return None
    vals, rounds, facts, by_round = {}, {}, {}, {}
    for lp in sorted(base.glob("round*/*/run*.log")):
        t = lp.read_text(errors="replace")
        if "Benchmark Complete" not in t:
            continue
        n = lp.parent.name
        rnd = lp.parent.parent.name.replace("round", "")
        rounds.setdefault(n, set()).add(rnd)
        for k, v in re.findall(r"^([A-Z0-9_]+): ([\d.]+)\s*$", t, re.M):
            vals.setdefault(n, {}).setdefault(k, []).append(float(v))
            by_round.setdefault(n, {}).setdefault(rnd, {}).setdefault(k, []).append(float(v))
        for k, pat in (("kernel", r"^SRV_UNAME: (.+)$"), ("pagesize", r"^SRV_PAGESIZE: (\d+)"), ("hugepages", r"^SRV_HUGEPAGES_STATUS: (\S+)"),
                       ("spectre_v2", r"^SRV_VULN: spectre_v2:(.+)$"), ("cpu_model", r"^SRV_LSCPU: Model name:\s+(.+)$")):
            m = re.search(pat, t, re.M)
            if m:
                facts.setdefault(n, {}).setdefault(k, set()).add(m.group(1).strip())
    if not vals:
        return None
    med = lambda n, k: statistics.median(vals[n][k]) if vals.get(n, {}).get(k) else None
    inst = {}
    for n in vals:
        cpu = {}
        for tag in G3_CPU_TAGS:
            u, s, q = (med(n, f"{tag}_MS_PER_TX_{c}") for c in ("USER", "SYS", "IRQ"))
            if u is not None:
                cpu[tag] = {"user_ms": u, "sys_ms": s, "irq_ms": q, "ctxt": med(n, f"{tag}_CTXT_PER_TX"),
                            "kernel_share": (s + q) / (u + s + q)}
        inst[n] = {"runs": len(vals[n].get("SELECT_TPS", [])), "rounds": sorted(rounds[n]),
                   "ping_ms": [round(x, 3) for x in vals[n].get("PING_LAT_MS", [])],
                   "tps": {k: med(n, f"{k}_TPS") for k, _ in G3_TESTS}, "cpu": cpu, "switch_ops": _stressng_switch(n),
                   "server": {k: sorted(v) for k, v in facts.get(n, {}).items()}}
    main = RESULTS_DIR / "postgres-remote"
    def main_med(n, key):
        v = [r[key] for lp in sorted((main / n).glob("run*.log")) if (r := parse_log(lp)) and r.get(key) is not None]
        return statistics.median(v) if v else None
    pairs = []
    for a, b, label in G3_PAIRS:
        if a not in inst or b not in inst:
            continue
        A, B = inst[a], inst[b]
        ratio = {k: (A["tps"][k] / B["tps"][k]) if A["tps"][k] and B["tps"][k] else None for k, _ in G3_TESTS}
        # 속도 향상 = 이전 세대 트랜잭션당 CPU ms ÷ 새 세대(>1이면 새 세대가 덜 씀)
        speed = {tag: {c: B["cpu"][tag][c] / A["cpu"][tag][c] for c in ("user_ms", "sys_ms", "irq_ms") if A["cpu"][tag][c]}
                 for tag in G3_CPU_TAGS if tag in A["cpu"] and tag in B["cpu"]}
        mr = {k: (main_med(a, k) / main_med(b, k)) if main_med(a, k) and main_med(b, k) else None for k in ("select_tps", "rw_tps")}
        sw = A["switch_ops"] / B["switch_ops"] if A["switch_ops"] and B["switch_ops"] else None
        # 라운드(호스트)별 비율 — 합친 중앙값 하나로는 라운드 간 흔들림이 안 보인다
        per_round = {}
        for rnd in sorted(set(by_round.get(a, {})) & set(by_round.get(b, {}))):
            ra, rb = by_round[a][rnd], by_round[b][rnd]
            per_round[rnd] = {k: statistics.median(ra[f"{k}_TPS"]) / statistics.median(rb[f"{k}_TPS"])
                              for k in ("SELECT", "ASYNC") if ra.get(f"{k}_TPS") and rb.get(f"{k}_TPS")}
        pairs.append({"new": a, "old": b, "label": label, "ratio": ratio, "speedup": speed, "main_ratio": mr,
                      "switch_ratio": sw, "per_round": per_round})
    # stress-ng 문맥 전환 세대 비율을 C/M/R 패밀리마다(같은 경향인지)
    switch = []
    for na, nb in SWITCH_FAMILY_PAIRS:
        row = {"new": na.format(f=""), "old": nb.format(f="")}
        for f in "cmr":
            x, y = _stressng_switch(na.format(f=f) + ".xlarge"), _stressng_switch(nb.format(f=f) + ".xlarge")
            row[f] = x / y if x and y else None
        switch.append(row)
    return {"tests": [{"key": k, "label": l} for k, l in G3_TESTS], "cpu_tags": G3_CPU_TAGS,
            "instances": inst, "pairs": pairs, "switch": switch}


def build():
    base = RESULTS_DIR / "postgres-remote"
    instances = {}
    raw = {}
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
            raw.setdefault(name, []).append(r)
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
    plc = placement(raw)
    nf = [g["near_over_far"] for g in plc["groups"] if g["near_over_far"] is not None]
    for n, r in summaries.items():
        if n in instances:
            instances[n]["r"] = r
    return {
        "benchmark": "postgres",
        "coverage": len(instances),
        "headline": {"field": "rw_tps", "direction": "max", "label": "TPC-B TPS", "unit": "TPS",
                     **({"caveat": f"64 클라이언트로 서버 CPU는 거의 포화되지만 같은 프로세서끼리도 TPS가 최대 {max(g['spread'] for g in plc['groups']) * 100:.0f}% "
                                   f"벌어진다(가까운 배치 무리가 먼 배치보다 최대 {max(nf) * 100:.0f}% 높고, 같은 배치 안에서도 호스트 편차가 있다) — "
                                   f"8세대 짝은 셀 아래 '호스트 N대' 값을 볼 것."} if nf else {})},
        "notes": {
            "method": "PostgreSQL 18.6 서버(대상 인스턴스 단독, shared_buffers=RAM 25%) + pgbench 클라이언트(c6in.2xlarge, 같은 AZ). "
                      "scale 100(≈1.5GB, 전 인스턴스 메모리 안), 64 클라이언트·6 스레드·prepared, 회차마다 30s 워밍업 후 "
                      "읽기 전용 / TPC-B 비동기 커밋 / TPC-B 동기 커밋 각 60s. 5회 반복. "
                      "64 클라이언트는 클라이언트↔서버 호스트 배치(단일 연결 지연 0.07~0.6ms)와 거의 무관하게 서버 CPU를 포화시키는 수준이다"
                      "(32는 먼 배치에서 서버 CPU 52~88%로 TPS가 지연에 묶였다 — 2026-12 진단).",
            "caveat": "동기 커밋(rw_sync)은 커밋마다 WAL fsync를 기다려 EBS gp3 지연(인스턴스 공통 볼륨 스펙)이 상한에 섞인다 — "
                      "CPU 비교는 비동기 커밋·읽기 전용 지표로 볼 것.",
        },
        "instances": instances,
        "analysis": blocks,
        "placement": plc,
        "g3diag": g3diag(),
    }
