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
  handles.push(buildToc(root));
  return { destroy() { handles.forEach((h) => h && h.destroy && h.destroy()); } };
}
