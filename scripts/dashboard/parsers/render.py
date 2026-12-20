"""Parse five complete tire-snow runs. Keep pipeline and serial timings separate."""
import csv
import json
import math
from statistics import median

from common import RESULTS_DIR, gen_family

# AWS Price List GetProducts, 2026-12-20: ap-northeast-2, Linux, shared,
# on-demand, no pre-installed software. Keep precision for per-film costs.
HOURLY = {
    "c7g.xlarge": .16320, "c7i.xlarge": .20160, "c8g.xlarge": .17952,
    "c8i.xlarge": .21168, "m8i.xlarge": .26018, "c9g.xlarge": .19568,
    "m9g.xlarge": .24056, "g6.xlarge": .98960,
}
GPU = "g6.xlarge"
SPEECH = {"m8i.xlarge", "m9g.xlarge", GPU}


def positive(value):
    if not math.isfinite(value) or value <= 0:
        raise ValueError(f"invalid measurement: {value}")
    return value


def parse(path, name):
    lines = path.read_text().splitlines()
    if not lines or lines[-1] != "COMPLETE" or any(line.startswith("FAILED:") for line in lines):
        raise ValueError("incomplete job")

    def series(prefix):
        records = [json.loads(line.split(" ", 1)[1]) for line in lines if line.startswith(prefix + " ")]
        if [r["run"] for r in records] != [1, 2, 3, 4, 5] or any(r["target"] != name for r in records):
            raise ValueError(f"invalid {prefix} sequence")
        return records

    records = series("RENDER")
    encoder = "h264_nvenc" if name == GPU else "libx264"
    egl = records[0]["stages"]["egl"]
    if ("NVIDIA" if name == GPU else "llvmpipe") not in egl:
        raise ValueError("wrong EGL device")
    if len({r["fixture"] for r in records}) != 1:
        raise ValueError("fixture mismatch")
    times = []
    for r in records:
        if r["encoder"] != encoder or r["stages"]["egl"] != egl:
            raise ValueError("unexpected encoder or renderer")
        for case, count in [("solo", 1), ("pair", 2)]:
            movies = r[case]["movies"]
            if len(movies) != count or any(m["egl"] != egl or m["bytes"] <= 0 for m in movies):
                raise ValueError("invalid movie batch")
        times.append({
            "seconds": positive(r["solo"]["seconds"]),
            "pair_s": positive(r["pair"]["seconds"]),
            "frame_s": positive(r["stages"]["frame_s"]),
            "encode_s": positive(r["stages"]["encode_s"]),
            "mux_s": positive(r["solo"]["movies"][0]["mux_s"]),
            "size_mib": positive(r["solo"]["movies"][0]["bytes"]) / 2**20,
        })
    if name in SPEECH:
        for sample, r in zip(times, series("TTS")):
            if r["device"] != ("cuda:0" if name == GPU else "cpu"):
                raise ValueError("unexpected TTS device")
            for key in ("seconds", "audio_s", "rtf", "load_s"):
                sample["tts_" + key] = positive(r[key])
    summary = {key: median(row[key] for row in times) for key in times[0]}
    price = HOURLY[name]
    summary.update(
        hourly=price, renderer=egl, encoder=encoder, runs=times,
        engine="NVIDIA L4" if name == GPU else gen_family(name)["arch"].title(),
        solo_rate=3600 / summary["seconds"], pair_rate=7200 / summary["pair_s"],
        solo_usd=price * summary["seconds"] / 3600, pair_usd=price * summary["pair_s"] / 7200,
        gain_pct=(2 * summary["seconds"] / summary["pair_s"] - 1) * 100,
        low_s=min(row["seconds"] for row in times), high_s=max(row["seconds"] for row in times),
    )
    if name in SPEECH:
        summary["tts_usd"] = price * summary["tts_seconds"] / 3600
        summary["tts_minute_usd"] = price * summary["tts_rtf"] / 60
    return records[0]["fixture"], summary


def build(root=RESULTS_DIR / "render"):
    rows, skipped = {}, {}
    fixture = None
    for name in HOURLY:
        try:
            fingerprint, summary = parse(root / name / "job.log", name)
        except (FileNotFoundError, KeyError, TypeError, ValueError, IndexError) as error:
            skipped[name] = "missing log" if isinstance(error, FileNotFoundError) else str(error)
            continue
        if fixture is not None and fixture != fingerprint:
            raise ValueError("Cannot compare different source fixtures")
        fixture = fingerprint
        rows[name] = summary
    if (root / "video.csv").exists():
        with (root / "video.csv").open() as stream:
            for row in csv.DictReader(stream):
                if row["instance"] in rows and row["metric"] == "fps" and row["runs"] == "5":
                    rows[row["instance"]][row["case"]] = positive(float(row["median"]))
    return dict(benchmark="render", generated="2026-12-20", coverage=len(rows), fixture=fixture,
                headline=dict(field="seconds", direction="min", label="50초 영상 렌더", unit="초"),
                notes=["단독 작업과 동시 2건의 총시간은 각각 독립 측정한 5회 중앙값입니다."],
                skipped=skipped, instances=rows)
