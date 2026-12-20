#!/usr/bin/env python3
"""Build the dashboard data and a portable report from the same render() function."""
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/dashboard"))
from parsers.render import build


def main():
    site = ROOT / "site"
    results = ROOT / "results/render"
    reports = ROOT / "reports"
    data = build()
    payload = json.dumps(data, ensure_ascii=False, indent=2)
    markup = (site / "tabs/render.html").read_text()
    code = (site / "js/tabs/render.js").read_text().replace("export function render(", "function render(")
    styles = (site / "css/dashboard.css").read_text()
    safe = payload.replace("<", r"\u003c")
    html = f"""<!doctype html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Curious 렌더링 · EC2 Benchmark Explorer</title>
<style>{styles}
body {{padding: 0;}}
</style>
<script src="https://cdn.jsdelivr.net/npm/chart.js@4"></script>
</head>
<body>
<main class="container">{markup}</main>
<script type="application/json" id="render-data">{safe}</script>
<script>
{code}
const envelope = JSON.parse(document.getElementById('render-data').textContent);
const rows = Object.entries(envelope.instances).map(([name, row]) => ({{name, ...row}}));
render(document.querySelector('main'), {{rows, envelope}});
</script>
</body></html>
"""
    results.mkdir(exist_ok=True)
    reports.mkdir(exist_ok=True)
    (results / "data.json").write_text(payload)
    (site / "data/render.json").write_text(payload)
    (results / "report-charts.html").write_text(html)
    (reports / "render-report.html").write_text(html)
    print(f"render: {data['coverage']} complete, skipped: {data['skipped']}")


if __name__ == "__main__":
    main()
