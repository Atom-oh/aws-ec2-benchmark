// PostgreSQL OLTP(pgbench) — 표준 리포트 골격 + 부록 차트. 수치·판정은 envelope.analysis(analysis.py)에서만 온다.
import {
  buildToc, summaryCards, topNBar, metricTabChart, familyChart, genImprovement, priceSection, resultTable, fmt,
} from '../shared.js';
import { standardReport, scenario } from '../report.js';

const METRICS = [
  { field: 'rw_tps', label: 'TPC-B 쓰기 (비동기 커밋)', unit: 'TPS', direction: 'max', icon: '✍️' },
  { field: 'select_tps', label: '읽기 전용', unit: 'TPS', direction: 'max', icon: '🔎' },
  { field: 'rw_sync_tps', label: 'TPC-B 쓰기 (동기 커밋)', unit: 'TPS', direction: 'max', icon: '💾' },
];

export async function render(root, { rows, envelope }) {
  const handles = [];
  const A = envelope.analysis || {};
  handles.push(standardReport(root.querySelector('[data-slot="report"]'), rows, A.rw_tps, {
    unit: 'TPS',
    scenarios: [
      scenario(A.select_tps, '읽기 전용, 8세대 C', 'c8g.xlarge', 'c8i.xlarge'),
      scenario(A.select_tps, '읽기 전용, Graviton5 vs Intel 8세대 C', 'c9g.xlarge', 'c8i.xlarge'),
      scenario(A.rw_sync_tps, '동기 커밋(EBS fsync 포함), 8세대 C', 'c8g.xlarge', 'c8i.xlarge'),
      scenario(A.rw_sync_tps, '동기 커밋(EBS fsync 포함), 8세대 M', 'm8g.xlarge', 'm8i.xlarge'),
    ].filter(Boolean),
  }));

  const have = rows.filter((r) => r.rw_tps != null);
  const top = (f) => [...have].filter((r) => r[f] != null).sort((a, b) => b[f] - a[f])[0];
  const eff = have.filter((r) => r.price).map((r) => ({ ...r, __eff: r.rw_tps / r.price })).sort((a, b) => b.__eff - a.__eff)[0];
  if (have.length) {
    handles.push(summaryCards(root.querySelector('[data-slot="summary-cards"]'), [
      { label: 'TPC-B 쓰기 최고', value: top('rw_tps').name, detail: `${fmt(top('rw_tps').rw_tps)} TPS` },
      { label: '읽기 전용 최고', value: top('select_tps').name, detail: `${fmt(top('select_tps').select_tps)} TPS` },
      { label: '가격 대비 최고', value: eff.name, detail: `${fmt(eff.__eff)} TPS per $/hr` },
    ]));
  }
  handles.push(topNBar(root.querySelector('[data-slot="top20"]'), rows, { metrics: METRICS, n: 20 }));
  handles.push(metricTabChart(root.querySelector('[data-slot="arch-gen"]'), rows, METRICS));
  handles.push(familyChart(root.querySelector('[data-slot="family"]'), rows, { field: 'rw_tps', unit: 'TPS' }));
  handles.push(genImprovement(root.querySelector('[data-slot="improvement"]'), rows, { field: 'rw_tps' }));
  handles.push(priceSection(root.querySelector('[data-slot="price"]'), rows, { mainMetric: METRICS[0], gridMetrics: METRICS }));
  handles.push(resultTable(root.querySelector('[data-slot="table"]'), rows, [
    { field: 'name', label: '인스턴스', fmt: (v) => `<strong>${v}</strong>` },
    { field: 'arch', label: '아키텍처', fmt: (v) => `<span class="badge badge-${v}">${v.toUpperCase()}</span>` },
    { field: 'gen', label: '세대', fmt: (v) => `${v}세대` },
    { field: 'rw_tps', label: 'TPC-B 비동기 (TPS)', fmt },
    { field: 'select_tps', label: '읽기 전용 (TPS)', fmt },
    { field: 'rw_sync_tps', label: 'TPC-B 동기 (TPS)', fmt },
    { field: 'rw_lat_ms', label: '비동기 지연 (ms)', fmt: (v) => fmt(v, 2) },
    { field: 'rw_server_cpu', label: '서버 CPU (%)', fmt: (v) => fmt(v, 1) },
    { field: 'ping_ms', label: '왕복 지연 (ms)', fmt: (v) => fmt(v, 2) },
    { field: 'select_client_cpu', label: '클라이언트 CPU (%)', fmt: (v) => fmt(v, 1) },
    { field: 'price', label: '$/hr', fmt: (v) => (v == null ? '—' : `$${v.toFixed(3)}`) },
  ]));
  placementSection(root.querySelector('[data-slot="placement"]'), envelope.placement);
  handles.push(buildToc(root));
  return { destroy() { handles.forEach((h) => h && h.destroy && h.destroy()); } };
}

const TAG_LABEL = { select: '읽기 전용', rw: 'TPC-B 비동기 커밋', rw_sync: 'TPC-B 동기 커밋' };
const shortProc = (p) => p.replace(/^AWS | Processor$/g, '').replace(/^Intel Xeon (Scalable )?/, 'Intel ');
const pct = (v) => `${fmt(v * 100, 0)}%`;

// 포화 점검 + 같은 프로세서 안 호스트 배치 효과(parsers/postgres.py placement()).
function placementSection(el, P) {
  if (!el) return;
  if (!P || !P.groups) { el.closest('section')?.remove(); return; }
  const S = P.saturation;
  const satRows = Object.entries(S).map(([k, x]) => `<tr><td>${TAG_LABEL[k] || k}</td><td>${fmt(x.median, 1)}%</td><td>${fmt(x.min, 1)}%</td><td>${x.below} / ${x.n}</td><td>${x.low_instances.map((n) => n.replace('.xlarge', '')).join(', ') || '—'}</td></tr>`).join('');
  const bandName = (b) => b;
  const grpRows = P.groups.map((g) => `<tr><td><strong>${shortProc(g.processor)}</strong></td><td>${pct(g.spread)}</td><td>${g.near_over_far == null ? '—' : pct(g.near_over_far)}</td><td>${
    g.members.map((m) => `${m.name.replace('.xlarge', '')} ${fmt(m.tps)} <span class="caption">(${bandName(m.band)} ${fmt(m.ping_ms, 2)}ms · CPU ${fmt(m.server_cpu, 1)}%)</span>`).join('<br>')
  }</td></tr>`).join('');
  const sync = S.rw_sync, rw = S.rw;
  const nf = P.groups.filter((g) => g.near_over_far != null && g.near_over_far > 0.05).map((g) => shortProc(g.processor));
  el.innerHTML = `<h4>서버 CPU 포화 (회차별, 기준 ${P.sat_pct}%)</h4>
  <div class="table-scroll"><table class="report-table"><thead><tr><th>측정</th><th>중앙값</th><th>최저</th><th>기준 미달 회차</th><th>기준 미달 인스턴스</th></tr></thead><tbody>${satRows}</tbody></table></div>
  <h4 style="margin-top:1.5rem">같은 프로세서 안의 차이 (TPC-B 비동기 커밋, 회차 중앙값)</h4>
  <div class="table-scroll"><table class="report-table"><thead><tr><th>프로세서</th><th>최고 ÷ 최저 − 1</th><th>가까운 배치 무리 ÷ 먼 배치 무리 − 1</th><th>인스턴스 TPS (배치 · 단일 연결 지연 · 서버 CPU)</th></tr></thead><tbody>${grpRows}</tbody></table></div>
  <ul class="recs">
    <li>비동기 커밋은 ${rw.n}회 중 ${rw.below}회만 서버 CPU ${P.sat_pct}% 미만(최저 ${fmt(rw.min, 1)}%)이라, 거의 모든 인스턴스가 포화 상태에서 비교됐습니다. ${rw.low_ping_min != null ? `기준에 못 미친 회차는 모두 단일 연결 지연이 ${fmt(rw.low_ping_min, 2)}ms 이상인 먼 배치였습니다.` : ''}</li>
    <li>동기 커밋은 ${sync.n}회 중 ${sync.below}회가 기준 미달(최저 ${fmt(sync.min, 1)}%)입니다. 빠른 인스턴스일수록 CPU가 남고 커밋마다 기다리는 WAL fsync(EBS 쓰기 지연)가 상한이 되므로, 이 지표는 프로세서가 아니라 볼륨 지연을 많이 잽니다.</li>
    <li>CPU가 포화돼도 같은 프로세서끼리 TPS가 벌어집니다. ${nf.length ? `${nf.join(', ')}에서는 클라이언트와 가까운 호스트에 놓인 인스턴스가 더 높았고, ` : ''}같은 배치 안에서도 차이가 나는 프로세서가 있어 호스트 자체의 편차도 섞여 있습니다. 가격 대비 성능이 0.85~1.15인 짝의 판정은 호스트 하나로 정하기 어렵습니다 — 8세대 짝은 종합 탭에서 호스트 3대 재측정 값을 함께 보여 줍니다.</li>
  </ul>`;
}
