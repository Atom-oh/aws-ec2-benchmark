"""kafka는 재파싱하지 않는다 — 기존 generate-kafka-report.py가 만든 results/kafka/data.json을
그대로 읽어 공통 봉투 필드(headline/coverage)만 추가한다. 스키마(중첩 max/ramp 등)는 절대
변경하지 않는다 — 상위 설계 §3.5 "재사용 우선" 정책.
"""
import importlib.util
import json
import re
import statistics

import analysis
from common import PRICE

from common import BASE_DIR

SRC = BASE_DIR / "results" / "kafka" / "data.json"


def _load_script(fname):
    """하이픈 이름의 리포트 스크립트(scripts/<fname>)를 모듈로 로드 — main()은 실행하지 않는다."""
    spec = importlib.util.spec_from_file_location(fname.replace("-", "_")[:-3], BASE_DIR / "scripts" / fname)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


DIAG = BASE_DIR / "results" / "kafka-diag" / "sockside"
FAR_RTT_US = 400  # 연결 RTT 최소값 분포가 ~0.2ms / ~0.6ms 두 무리로 갈린다 — 그 사이


def diagnosis():
    """베이스라인 고지연 진단(scripts/kafka-diag-sockside.sh): 같은 브로커 호스트에서 소켓 버퍼 4조합 비교.
    호스트를 연결 RTT로 가깝다/멀다로 나누고, 조합별 produce MB/s·평균 지연 중앙값을 낸다."""
    if not DIAG.is_dir():
        return None
    hosts = {}
    for lp in DIAG.glob("round*/*/*-run*.log"):
        t = lp.read_text(errors="replace")
        g = lambda k: (re.search(rf"^{k}:\s*([\d.]+)", t, re.M) or [None, None])[1]
        if not g("PRODUCE_MB_PER_SEC"):
            continue
        h = hosts.setdefault((lp.parts[-3], lp.parts[-2]), {"rtt": [], "runs": {}})
        h["rtt"].append(float(g("CONNECT_RTT_US_MIN")))
        h["runs"].setdefault(lp.name.split("-run")[0], []).append((float(g("PRODUCE_MB_PER_SEC")), float(g("PRODUCE_LAT_AVG_MS"))))
    groups = {}
    for h in hosts.values():
        key = "far" if statistics.median(h["rtt"]) > FAR_RTT_US else "near"
        g = groups.setdefault(key, {"hosts": 0, "rtt": [], "variants": {}})
        g["hosts"] += 1
        g["rtt"] += h["rtt"]
        for v, runs in h["runs"].items():
            g["variants"].setdefault(v, []).extend(runs)
    return {k: {"hosts": g["hosts"], "rtt_us": round(statistics.median(g["rtt"])),
                "variants": {v: {"mb": round(statistics.median(x[0] for x in r), 1), "lat_ms": round(statistics.median(x[1] for x in r), 1), "n": len(r)}
                             for v, r in g["variants"].items()}} for k, g in groups.items()}


def build():
    data = json.loads(SRC.read_text())
    data["benchmark"] = "kafka"
    data["coverage"] = len(data["instances"])
    # 종합 점수는 포화(8-way 무압축) 중앙값 — 베이스라인(단일 연결)은 기본 소켓 버퍼에서 브로커 호스트까지의 RTT에
    # 묶여(2026-12 진단) 인스턴스 성능이 아니라 호스트 배치를 잰다.
    data["headline"] = {
        "field": "r.max_produce_mb.value", "direction": "max",
        "label": "Produce Throughput (8-way)", "unit": "MB/s",
    }
    # 회차 값: 베이스라인(results/kafka/runN.log)과 포화 8-way 무압축(results/kafka-max/uncompressed-runN.log)의
    # produce MB/s. 파싱은 scripts/generate-kafka-report.py parse_log/parse_max_log를 그대로 불러 쓴다.
    gen = _load_script("generate-kafka-report.py")
    rep = {"max_produce_mb": {}, "produce_mb": {}, "produce_mb_autobuf": {}}  # 첫 키 = 기본 지표(headline.analysis_key)
    for name in data["instances"]:
        for lp in sorted((BASE_DIR / "results" / "kafka" / name).glob("run*.log")):
            r, failed = gen.parse_log(lp)
            if r.get("produce_mb_per_sec"):
                rep["produce_mb"].setdefault(name, []).append(r["produce_mb_per_sec"])
        # 같은 베이스라인을 소켓 버퍼 자동 조정(-1)으로 다시 잰 값(scripts/generate-kafka-benchmark.sh SOCKET_AUTOTUNE=1)
        for lp in sorted((BASE_DIR / "results" / "kafka-autobuf" / name).glob("run*.log")):
            r, failed = gen.parse_log(lp)
            if r.get("produce_mb_per_sec"):
                rep["produce_mb_autobuf"].setdefault(name, []).append(r["produce_mb_per_sec"])
        for lp in sorted((BASE_DIR / "results" / "kafka-max" / name).glob("uncompressed-run*.log")):
            r, failed = gen.parse_max_log(lp)
            if r.get("produce_mb_per_sec"):
                rep["max_produce_mb"].setdefault(name, []).append(r["produce_mb_per_sec"])
    rep = {k: v for k, v in rep.items() if v}
    summaries, data["analysis"] = analysis.report(rep, {
        "produce_mb": {"label": "Kafka produce (베이스라인, 단일 producer)", "unit": "MB/s", "direction": "max", "memory_sensitive": True,
                       "known_suspects": {"names": [f"{n}.xlarge" for n in ("c7g", "c7i", "c8i", "m7i-flex", "m7gd", "m8i", "m8i-flex", "r7gd", "r8i", "r8i-flex", "r8gd")],
                                          "reason": "베이스라인 고지연(5/5회 70~150ms) 인스턴스 — 기본 소켓 버퍼(브로커 수신 100KB)가 단일 연결을 창 ÷ RTT로 묶어, 브로커 호스트까지 RTT가 ~0.6ms인 호스트에 배치된 회차가 ~200MB/s에 막힌 것(2026-12 진단). 인스턴스 성능 차이가 아님"}},
        "produce_mb_autobuf": {"label": "Kafka produce (베이스라인, 소켓 버퍼 자동 조정)", "unit": "MB/s", "direction": "max", "memory_sensitive": True},
        "max_produce_mb": {"label": "Kafka produce (포화, 8-way 무압축)", "unit": "MB/s", "direction": "max", "memory_sensitive": True}}, PRICE)
    for _n, _r in summaries.items():
        data["instances"][_n]["r"] = _r
    data["diagnosis"] = diagnosis()
    return data
