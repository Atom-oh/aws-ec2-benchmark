#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
bash -n scripts/generate-render-benchmark.sh
bash -n benchmarks/render/start.sh
python3 -m py_compile scripts/generate-render-report.py scripts/dashboard/parsers/render.py benchmarks/render/*.py
for name in c8i.xlarge c9g.xlarge g6.xlarge; do
    manifest=$(bash scripts/generate-render-benchmark.sh --manifest "$name")
    if grep -Eq 'INSTANCE_(TYPE|SAFE)|ARCH|BATCH_ID|NODE_POOL|TAINT_KEY|RESOURCE_SPEC' <<<"$manifest"; then
        echo "leaked placeholder"; exit 1
    fi
    kubectl --context mall-apne2-mgmt apply --dry-run=client -f - <<<"$manifest"
    python3 -c '
import sys, yaml
name=sys.argv[1]
job=yaml.safe_load(sys.stdin)
spec=job["spec"]
pod=spec["template"]["spec"]
assert job["kind"]=="Job" and spec["backoffLimit"]==0
assert pod["nodeSelector"]["node.kubernetes.io/instance-type"]==name
assert pod["nodeSelector"]["kubernetes.io/arch"]==("arm64" if name=="c9g.xlarge" else "amd64")
anti=pod["affinity"]["podAntiAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"][0]
assert anti["labelSelector"]["matchExpressions"]==[dict(key="benchmark",operator="Exists")]
limits=pod["containers"][0]["resources"].get("limits",{})
assert "memory" not in limits and limits.get("nvidia.com/gpu",0)==int(name=="g6.xlarge")
assert not pod.get("hostNetwork") and not pod["automountServiceAccountToken"]
' "$name" <<<"$manifest"
done
python3 - <<'PY'
import json
import sys
import tempfile
from html.parser import HTMLParser
from pathlib import Path
import yaml
sys.path.insert(0,"scripts/dashboard")
from parsers.render import HOURLY, build
pool,plugin=yaml.safe_load_all(Path("benchmarks/render/gpu.yaml").read_text())
assert pool["spec"]["limits"]["cpu"]=="4"
assert plugin["spec"]["template"]["spec"]["nodeSelector"]["karpenter.sh/nodepool"]==pool["metadata"]["name"]
with tempfile.TemporaryDirectory() as temp:
    root=Path(temp)
    assert build(root)["coverage"]==0
    log=root/"m8i.xlarge"/"job.log"
    log.parent.mkdir()
    log.write_text("RENDER {}\nCOMPLETE\n")
    assert build(root)["coverage"]==0
    log.write_text("FAILED:encode\n")
    assert build(root)["coverage"]==0
data=build()
assert data["coverage"]==len(HOURLY), data["skipped"]
for name,m in data["instances"].items():
    assert len(m["runs"])==5
    assert abs(m["pair_rate"]*m["pair_usd"]-HOURLY[name])<1e-9
    assert abs(m["solo_rate"]*m["solo_usd"]-HOURLY[name])<1e-9
for path in ("results/render/data.json","site/data/render.json"):
    assert json.loads(Path(path).read_text())==data
html=Path("results/render/report-charts.html").read_text()
HTMLParser().feed(html)
assert html==Path("reports/render-report.html").read_text()
assert 'cdn.jsdelivr.net/npm/chart.js' in html and 'id="render-data"' in html
assert 'render-report.html' in Path("reports/index.html").read_text()
print("Validated 8 instances, 5 runs, 3 speech targets and both HTML copies")
PY
