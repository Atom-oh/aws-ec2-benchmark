// PostgreSQL OLTP(pgbench) — 표준 리포트 골격 + 부록 차트. 수치·판정은 envelope.analysis(analysis.py)에서만 온다.
import {
  buildToc, summaryCards, topNBar, metricTabChart, familyChart, genImprovement, priceSection, resultTable, fmt, loadData, get,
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
  g3Section(root.querySelector('[data-slot="g3diag"]'), envelope.g3diag, await otherGenRatios());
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
    <li>CPU가 포화돼도 같은 프로세서끼리 TPS가 벌어집니다. ${nf.length ? `${nf.join(', ')}에서는 클라이언트와 가까운 호스트에 놓인 인스턴스가 더 높았지만(배치와 인스턴스 변형·호스트가 겹쳐 있어 배치 효과만으로 보기는 어렵습니다 — 아래 Graviton3 진단의 같은 세션 재측정 참고), ` : ''}같은 배치 안에서도 차이가 나는 프로세서가 있어 호스트 자체의 편차도 섞여 있습니다. 가격 대비 성능이 0.85~1.15인 짝의 판정은 호스트 하나로 정하기 어렵습니다 — 8세대 짝은 종합 탭에서 호스트 3대 재측정 값을 함께 보여 줍니다.</li>
  </ul>`;
}

// Graviton3 진단(parsers/postgres.py g3diag()): 경로별 세대 비율 + 트랜잭션당 CPU 시간 범주별 단축 배수.
function g3Section(el, G, others) {
  if (!el) return;
  if (!G || !G.pairs || !G.pairs.length) { el.closest('section')?.remove(); return; }
  const x = (v) => (v == null ? '—' : `${v.toFixed(2)}배`);
  const short = (n) => n.replace('.xlarge', '');
  const runs = Object.values(G.instances).map((i) => i.runs);
  const head = G.tests.map((t) => `<th>${t.label}</th>`).join('');
  const ratioRows = G.pairs.map((p) => `<tr><td><strong>${p.label}</strong><br><span class="caption">${short(p.new)} ÷ ${short(p.old)}</span></td>${
    G.tests.map((t) => `<td>${x(p.ratio[t.key])}</td>`).join('')}<td>${x(p.main_ratio.rw_tps)}</td></tr>`).join('');
  const TAGL = { SELECT: '원격 읽기 전용', ASYNC: '원격 TPC-B 비동기', LOCAL_S4: '서버 안 읽기 전용 · 4' };
  const spRows = G.pairs.map((p) => `<tr><td><strong>${p.label}</strong></td>${
    G.cpu_tags.map((tg) => { const s = p.speedup[tg]; return s ? `<td>${x(s.user_ms)}</td><td>${x(s.sys_ms)}</td><td>${tg.startsWith('LOCAL') ? '—' : x(s.irq_ms)}</td>` : '<td>—</td><td>—</td><td>—</td>'; }).join('')
  }<td>${x(p.switch_ratio)}</td></tr>`).join('');
  const g32 = G.pairs.find((p) => p.new === 'c7g.xlarge');
  const g43 = G.pairs.find((p) => p.new === 'c8g.xlarge');
  const c7g = G.instances['c7g.xlarge'], c6g = G.instances['c6g.xlarge'], c7gd = G.instances['c7gd.xlarge'];
  const share = c6g && c6g.cpu.SELECT ? c6g.cpu.SELECT.kernel_share : null;
  const sw = G.switch.find((s) => s.new === '7g'), sw8 = G.switch.find((s) => s.new === '8g');
  const fam = (s) => (s ? [s.c, s.m, s.r].filter((v) => v != null) : []);
  const swRange = fam(sw), sw8Range = fam(sw8);
  const rng = (v) => (v.length ? `${Math.min(...v).toFixed(2)}~${Math.max(...v).toFixed(2)}배` : '—');
  const recs = [];
  const rr = (p, k) => Object.entries(p.per_round || {}).map(([r, v]) => `${r} ${x(v[k])}`).join(' · ');
  if (g32) recs.push(`같은 세션에서 다시 재면 Graviton3 ÷ Graviton2(원격 TPC-B)는 라운드별 ${rr(g32, 'ASYNC')}(합쳐서 ${x(g32.ratio.ASYNC)})로, 본측정의 ${x(g32.main_ratio.rw_tps)}보다 큽니다. 본측정에서도 c7gd ÷ c6g는 ${x(G.pairs.find((p) => p.new === 'c7gd.xlarge')?.main_ratio.rw_tps)}였으므로, 본측정 값에는 두 인스턴스 모두의 호스트·세션 편차가 섞여 있습니다.`);
  if (g32 && g43 && share != null) recs.push(`그래도 Graviton3의 향상 폭은 아래 다른 네트워크 서버 벤치마크보다 작습니다. 원격 읽기 전용에서 서버 CPU의 ${pct(share)}가 커널(시스템 호출·문맥 전환)과 네트워크 인터럽트에 쓰이는데, 트랜잭션당 커널 시간은 Graviton3에서 ${x(g32.speedup.SELECT?.sys_ms)}(인터럽트 ${x(g32.speedup.SELECT?.irq_ms)}) 줄어드는 데 그칩니다. Graviton4 ÷ Graviton3에서는 ${x(g43.speedup.SELECT?.sys_ms)} 줄어듭니다.`);
  if (g32 && g32.speedup.LOCAL_S4) recs.push(`네트워크를 뺀 서버 안 읽기 전용(4 클라이언트, 유닉스 소켓)에서 Graviton3는 사용자 영역(PostgreSQL과 같은 서버에서 도는 pgbench) 시간을 ${x(g32.speedup.LOCAL_S4.user_ms)} 줄이지만, 트랜잭션당 커널 시간은 ${x(g32.speedup.LOCAL_S4.sys_ms)}로 줄지 않습니다. 질의마다 시스템 호출·소켓 처리·백엔드 프로세스 깨우기가 따르는 구조라 이 커널 시간이 향상 폭을 묶습니다 — 커널 안에서 정확히 어느 부분(문맥 전환 등)이 안 빨라지는지는 가설입니다.`);
  if (swRange.length) recs.push(`stress-ng의 문맥 전환(switch) 처리량도 Graviton3 ÷ Graviton2는 C/M/R 모두 ${rng(swRange)}로, Graviton4 ÷ Graviton3(${rng(sw8Range)})보다 작습니다.${others.length ? ` 반면 소수 프로세스가 epoll로 여러 연결을 처리해 연결마다 프로세스를 깨우지 않는 Redis·Valkey·Nginx는 c7g ÷ c6g가 ${others.map((o) => `${o.name} ${x(o.ratio)}`).join(' · ')}였습니다(본측정 headline 지표).` : ''}`);
  const pr = (v) => `${fmt(Math.min(...v), 2)}~${fmt(Math.max(...v), 2)}ms`;
  const g3d = G.pairs.find((p) => p.new === 'c7gd.xlarge');
  const dRounds = g3d && g32 ? Object.keys(g3d.per_round || {}).filter((r) => g32.per_round?.[r]).map((r) => `${r} ${x(g3d.per_round[r].ASYNC / g32.per_round[r].ASYNC)}`).join(' · ') : '';
  if (c7g && c7gd && g32 && g3d) recs.push(`같은 Graviton3인 c7g(단일 연결 지연 ${pr(c7g.ping_ms)})와 c7gd(${pr(c7gd.ping_ms)})의 원격 TPC-B 비율 c7gd ÷ c7g는 이번 재측정에서 라운드별 ${dRounds}로, 본측정의 ${x(g3d.main_ratio.rw_tps / g32.main_ratio.rw_tps)}에서 절반쯤으로 줄었습니다. 다만 두 라운드 모두 c7gd가 가까운 배치였으므로 배치와 d 변형의 효과는 여전히 나뉘지 않습니다. c6g는 라운드마다 지연이 달랐지만(${pr(c6g.ping_ms)}) TPS는 거의 같았습니다.`);
  const gv = ['c6g.xlarge', 'c7g.xlarge', 'c7gd.xlarge', 'c8g.xlarge'].map((n) => G.instances[n]?.server).filter(Boolean);
  const same = (k) => gv.length > 1 && new Set(gv.map((s) => (s[k] || []).join('|'))).size === 1 ? (gv[0][k] || []).join(', ') : null;
  const facts = [['kernel', '커널'], ['pagesize', '페이지 크기(바이트)'], ['hugepages', '휴즈 페이지'], ['spectre_v2', 'Spectre v2 완화']]
    .map(([k, l]) => (same(k) ? `${l} ${same(k)}` : null)).filter(Boolean);
  const c8g = G.instances['c8g.xlarge'], c7i = G.instances['c7i.xlarge'];
  const kms = (i) => (i && i.cpu.SELECT ? i.cpu.SELECT.sys_ms + i.cpu.SELECT.irq_ms : null);
  if (c8g && c7i) recs.push(`이 진단은 Graviton 세대 사이의 향상 폭을 다룹니다. 본측정에서 Graviton5 전까지 Intel이 앞서는 방향의 원인은 따로 조사하지 않았습니다(참고: 원격 읽기 전용의 트랜잭션당 커널+인터럽트 시간 c8g ${fmt(kms(c8g), 4)}ms · c7i ${fmt(kms(c7i), 4)}ms).`);
  recs.push(`Graviton3의 커널 시간이 줄지 않는 마이크로아키텍처 차원의 원인은 이 측정으로 확인하지 않았습니다.${facts.length ? ` 서버 설정은 Graviton 세 세대가 같았습니다(${facts.join(' · ')}).` : ''}`);
  el.innerHTML = `<p class="caption">인스턴스당 ${Math.min(...runs) === Math.max(...runs) ? Math.min(...runs) : `${Math.min(...runs)}~${Math.max(...runs)}`}회(라운드 ${[...new Set(Object.values(G.instances).flatMap((i) => i.rounds))].join('/')} — 라운드마다 새 호스트), 회차 중앙값.</p>
  <h4>경로를 하나씩 뺐을 때 세대 비율 (TPS)</h4>
  <div class="table-scroll"><table class="report-table"><thead><tr><th>짝</th>${head}<th>본측정 원격 TPC-B</th></tr></thead><tbody>${ratioRows}</tbody></table></div>
  <h4 style="margin-top:1.5rem">트랜잭션당 서버 CPU 시간이 줄어든 배수 (이전 세대 ÷ 새 세대)</h4>
  <div class="table-scroll"><table class="report-table"><thead><tr><th rowspan="2">짝</th>${G.cpu_tags.map((tg) => `<th colspan="3">${TAGL[tg] || tg}</th>`).join('')}<th rowspan="2">stress-ng 문맥 전환</th></tr>
  <tr>${G.cpu_tags.map(() => '<th>사용자</th><th>커널</th><th>인터럽트</th>').join('')}</tr></thead><tbody>${spRows}</tbody></table></div>
  <ul class="recs">${recs.map((r) => `<li>${r}</li>`).join('')}</ul>`;
}

// 같은 세대 비교 대조군: 다른 네트워크 서버 벤치마크의 c7g ÷ c6g(본측정 headline 지표, direction 반영)
async function otherGenRatios() {
  const out = [];
  for (const [id, name] of [['redis', 'Redis'], ['valkey', 'Valkey'], ['nginx', 'Nginx']]) {
    try {
      const { rows, envelope } = await loadData(id);
      const h = envelope.headline; const v = (n) => get(rows.find((r) => r.name === n) || {}, h.field);
      const a = v('c7g.xlarge'), b = v('c6g.xlarge');
      if (a && b) out.push({ name, ratio: h.direction === 'min' ? b / a : a / b });
    } catch (e) { /* 대조군은 없어도 절은 그린다 */ }
  }
  return out;
}
