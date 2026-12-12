"""8세대 Graviton/Intel 짝 같은 세션·호스트 3대 재측정 분석 (scripts/hostcheck-8gen.sh, 2026-12).

라운드마다 그 벤치마크 서버가 쓴 노드를 지워 새 EC2 호스트에서 다시 쟀으므로, 라운드별 짝 비율의 흔들림이
곧 호스트 편차다. 정본(단일 세션·호스트 1대) 판정이 이 범위 안에서 유지되는지를 본다.
수치는 여기서만 계산하고 탭은 envelope["hostcheck"]만 그린다.
"""
import importlib.util
import re

import analysis
from common import BASE_DIR, PRICE, RESULTS_DIR

HC = RESULTS_DIR / "hostcheck"


def _script(fname):
    spec = importlib.util.spec_from_file_location(fname.replace("-", "_")[:-3], BASE_DIR / "scripts" / fname)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _parser(mod):
    return __import__(f"parsers.{mod}", fromlist=["parse_log"])


def _set_rps(mod):
    return lambda p: _parser(mod).parse_log(p)["set_rps"]


def _kafka_max(p):
    r, _ = _script("generate-kafka-report.py").parse_max_log(p)
    return r.get("produce_mb_per_sec")


def _springboot(p):
    t = p.read_text(errors="replace")
    th = re.search(r"^WRK_THREADS:\s*(\d+)", t, re.M)
    if th and th.group(1) != "2":
        return None  # 같은 조건(-t2)만 — parsers/springboot.py remeasure_same_session과 동일
    peaks, _, _ = _parser("springboot").peak_runs_file(p)
    return peaks[0] if peaks else None


# 대시보드 벤치마크 이름 → (라운드 폴더 루트, 로그 glob, 로그 → 기본 지표 값). 기본 지표 = 그 벤치마크의 analysis_key.
SPECS = {
    "redis": (HC / "redis", "run*.log", _set_rps("redis")),
    "valkey": (HC / "valkey", "run*.log", _set_rps("valkey")),
    "redis-io4": (HC / "redis-io4", "run*.log", _set_rps("redis_io4")),
    "valkey-io4": (HC / "valkey-io4", "run*.log", _set_rps("valkey_io4")),
    "iperf3": (HC / "iperf3", "run*.log", lambda p: _parser("iperf3").parse_log(p)["parallel_gbps"]),
    "kafka": (HC / "kafka-max", "uncompressed-run*.log", _kafka_max),
    "postgres": (HC / "postgres", "run*.log", lambda p: (_parser("postgres").parse_log(p) or {}).get("rw_tps")),
    # SpringBoot는 기존 같은 세션 재측정 폴더(c·m 패밀리 2026-11~12, r 패밀리는 이번 호스트 재측정)를 그대로 읽는다.
    "springboot": (RESULTS_DIR / "springboot-clock", "wrk*.log", _springboot),
}
PAIRS = [(f"{f}8g.xlarge", f"{f}8i.xlarge") for f in "cmr"]
MIN_RUNS = 3  # 라운드에 회차가 이보다 적으면(측정 중·실패) 그 라운드는 짝 계산에서 뺀다


# 라운드 폴더 밖의 추가 라운드: SpringBoot는 스레드 실험(-t2 회차, 또 다른 호스트)도 같은 세션 재측정에 포함
# (parsers/springboot.py remeasure_same_session과 같은 표본).
EXTRA_ROUNDS = {"springboot": {"스레드 실험": RESULTS_DIR / "springboot-threads"}}


def _collect(root, pattern, fn, extra=None):
    """{round: {inst: [값...]}}"""
    out = {}
    dirs = [(rd.name[len("round"):], rd) for rd in sorted(root.glob("round*"))] + sorted((extra or {}).items())
    for r, rd in dirs:
        if not rd.is_dir():
            continue
        for inst_dir in sorted(rd.iterdir()):
            if not inst_dir.is_dir():
                continue
            vals = [v for v in (fn(lp) for lp in sorted(inst_dir.glob(pattern))) if v]
            if vals:
                out.setdefault(r, {})[inst_dir.name] = vals
    return out


def build(name, data):
    """정본 envelope(data)의 기본 지표 판정과 라운드별 판정을 나란히 둔 블록. 재측정 데이터가 없으면 None."""
    spec = SPECS.get(name)
    key = data.get("headline", {}).get("analysis_key")
    if not spec or not key or not spec[0].is_dir():
        return None
    A = data["analysis"][key]
    direction = A["metric"].get("direction", "max")
    canon = {(q["left"], q["right"]): q for q in A["pairs"]}
    by_round = _collect(*spec, extra=EXTRA_ROUNDS.get(name))
    rounds = sorted(by_round)
    pairs = []
    for left, right in PAIRS:
        rows, pooled = [], {left: [], right: []}
        for r in rounds:
            d = by_round[r]
            if len(d.get(left, [])) < MIN_RUNS or len(d.get(right, [])) < MIN_RUNS:
                continue
            stats = {n: analysis.summarize(d[n]) for n in (left, right)}
            q = analysis.pair(stats, PRICE, left, right, direction)
            rows.append({"round": r, "ppd": q["ppd"], "perf": q["perf"], "verdict": q["verdict"],
                         "left_cv": stats[left]["cv"], "right_cv": stats[right]["cv"]})
            pooled[left] += d[left]
            pooled[right] += d[right]
        if not rows:
            continue
        pq = analysis.pair({n: analysis.summarize(v) for n, v in pooled.items()}, PRICE, left, right, direction)
        c = canon.get((left, right))
        ppds = [x["ppd"] for x in rows]
        pairs.append({
            "left": left, "right": right, "rounds": rows,
            "ppd_min": min(ppds), "ppd_max": max(ppds),
            "pooled": {"ppd": pq["ppd"], "perf": pq["perf"], "verdict": pq["verdict"], "n": len(pooled[left])},
            "canonical": {"ppd": c["ppd"], "verdict": c["verdict"]} if c else None,
            # 라운드 판정이 모두 같으면 '유지', 갈리면 '호스트에 따라 갈림'
            "round_verdicts_agree": len({x["verdict"] for x in rows}) == 1,
            "canonical_in_range": bool(c) and min(ppds) <= c["ppd"] <= max(ppds),
        })
    if not pairs:
        return None
    # 인스턴스별 호스트 편차 = 라운드 중앙값의 max/min − 1
    spread = {}
    for n in sorted({n for d in by_round.values() for n in d}):  # set 순회 순서가 빌드마다 달라 정렬
        meds = [analysis.summarize(by_round[r][n])["value"] for r in rounds if len(by_round[r].get(n, [])) >= MIN_RUNS]
        if len(meds) > 1:
            spread[n] = {"rounds": len(meds), "spread_pct": round((max(meds) / min(meds) - 1) * 100, 1)}
    return {"metric": key, "label": A["metric"]["label"], "rounds": rounds, "pairs": pairs, "host_spread": spread}
