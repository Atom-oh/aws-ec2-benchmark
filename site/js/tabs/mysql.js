// MySQL OLTP(sysbench) — 표준 리포트 골격 + PostgreSQL 비교 + 포화·배치 점검 + 부록 차트.
// 수치·판정은 envelope.analysis(analysis.py)와 parsers/mysql.py에서만 온다.
import {
  buildToc, summaryCards, topNBar, metricTabChart, familyChart, genImprovement, priceSection, resultTable, fmt, loadData, get,
} from '../shared.js';
import { standardReport, scenario, placementReport } from '../report.js';

const METRICS = [
  { field: 'rw_tps', label: '읽기·쓰기 (비동기 커밋)', unit: 'TPS', direction: 'max', icon: '✍️' },
  { field: 'select_tps', label: '기본키 조회', unit: 'TPS', direction: 'max', icon: '🔎' },
  { field: 'rw_sync_tps', label: '읽기·쓰기 (동기 커밋)', unit: 'TPS', direction: 'max', icon: '💾' },
];

export async function render(root, { rows, envelope }) {
  const handles = [];
  const A = envelope.analysis || {};
  handles.push(standardReport(root.querySelector('[data-slot="report"]'), rows, A.rw_tps, {
    unit: 'TPS',
    scenarios: [
      scenario(A.select_tps, '기본키 조회, 8세대 C', 'c8g.xlarge', 'c8i.xlarge'),
      scenario(A.select_tps, '기본키 조회, Graviton5 vs Intel 8세대 C', 'c9g.xlarge', 'c8i.xlarge'),
      scenario(A.rw_sync_tps, '동기 커밋, 8세대 C', 'c8g.xlarge', 'c8i.xlarge'),
      scenario(A.rw_sync_tps, '동기 커밋, 8세대 M', 'm8g.xlarge', 'm8i.xlarge'),
    ].filter(Boolean),
  }));

  const have = rows.filter((r) => r.rw_tps != null);
  const top = (f) => [...have].filter((r) => r[f] != null).sort((a, b) => b[f] - a[f])[0];
  const eff = have.filter((r) => r.price).map((r) => ({ ...r, __eff: r.rw_tps / r.price })).sort((a, b) => b.__eff - a.__eff)[0];
  if (have.length) {
    handles.push(summaryCards(root.querySelector('[data-slot="summary-cards"]'), [
      { label: '읽기·쓰기 최고', value: top('rw_tps').name, detail: `${fmt(top('rw_tps').rw_tps)} TPS` },
      { label: '기본키 조회 최고', value: top('select_tps').name, detail: `${fmt(top('select_tps').select_tps)} TPS` },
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
    { field: 'rw_tps', label: '읽기·쓰기 비동기 (TPS)', fmt },
    { field: 'select_tps', label: '기본키 조회 (TPS)', fmt },
    { field: 'rw_sync_tps', label: '읽기·쓰기 동기 (TPS)', fmt },
    { field: 'rw_lat_ms', label: '비동기 지연 (ms)', fmt: (v) => fmt(v, 2) },
    { field: 'rw_server_cpu', label: '서버 CPU (%)', fmt: (v) => fmt(v, 1) },
    { field: 'ping_ms', label: '왕복 지연 (ms)', fmt: (v) => fmt(v, 2) },
    { field: 'select_client_cpu', label: '클라이언트 CPU (%)', fmt: (v) => fmt(v, 1) },
    { field: 'price', label: '$/hr', fmt: (v) => (v == null ? '—' : `$${v.toFixed(3)}`) },
  ]));
  let pg = null;
  try { pg = await loadData('postgres'); } catch (e) { /* PostgreSQL 데이터가 없으면 비교 절만 생략 */ }
  vsPostgres(root.querySelector('[data-slot="vs-postgres"]'), rows, A.rw_tps, pg);
  placementReport(root.querySelector('[data-slot="placement"]'), envelope.placement, {
    tagLabels: { select: '기본키 조회', rw: '읽기·쓰기 비동기 커밋', rw_sync: '읽기·쓰기 동기 커밋' },
    rwLabel: '읽기·쓰기 비동기 커밋', syncCause: 'redo 로그 fsync',
  });
  handles.push(buildToc(root));
  return { destroy() { handles.forEach((h) => h && h.destroy && h.destroy()); } };
}

const x = (v) => (v == null || !Number.isFinite(v) ? '—' : `${v.toFixed(2)}배`);
const pct = (v) => (v == null ? '—' : `${fmt(v * 100, 0)}%`);
const short = (n) => n.replace('.xlarge', '');

// PostgreSQL 탭(같은 원격 설계)과 같은 짝·같은 세대 비율·서버 CPU 구성 비교.
function vsPostgres(el, rows, A, pg) {
  if (!el) return;
  if (!A || !pg || !pg.envelope.analysis?.rw_tps) { el.closest('section')?.remove(); return; }
  const P = pg.envelope.analysis.rw_tps;
  const pgPair = (l, r) => P.pairs.find((p) => p.left === l && p.right === r);
  const pairRows = A.pairs.map((m) => {
    const p = pgPair(m.left, m.right);
    const same = p && p.verdict === m.verdict;
    return { m, p, same };
  });
  const tbl = pairRows.map(({ m, p, same }) => `<tr><td>${m.group}</td><td><strong>${short(m.left)}</strong> ÷ ${short(m.right)}</td>
    <td>${x(m.ppd)} <span class="caption">${m.verdict}</span></td><td>${p ? `${x(p.ppd)} <span class="caption">${p.verdict}</span>` : '—'}</td><td>${p ? (same ? '같음' : '<strong>다름</strong>') : '—'}</td></tr>`).join('');

  // 같은 DB 안의 세대 비율(headline 지표 회차 중앙값 기준의 r 요약값)
  const val = (rs, n, k = 'rw') => { const r = rs.find((q) => q.name === n) || {}; return get(r, `r.${k}_tps.value`) ?? r[`${k}_tps`]; };
  const GEN = [['c7g', 'c6g', 'Graviton3 ÷ Graviton2'], ['m7g', 'm6g', 'Graviton3 ÷ Graviton2'], ['r7g', 'r6g', 'Graviton3 ÷ Graviton2'],
    ['c8g', 'c7g', 'Graviton4 ÷ Graviton3'], ['c9g', 'c8g', 'Graviton5 ÷ Graviton4'], ['c7i', 'c6i', 'Intel 7세대 ÷ 6세대'], ['c8i', 'c7i', 'Intel 8세대 ÷ 7세대']];
  const genRows = GEN.map(([a, b, l]) => {
    const my = val(rows, `${a}.xlarge`) / val(rows, `${b}.xlarge`);
    const pq = val(pg.rows, `${a}.xlarge`) / val(pg.rows, `${b}.xlarge`);
    return { a, b, l, my, pq };
  });
  // PostgreSQL 같은 세션 진단 값(같은 짝이 있으면) — 본측정 1.04는 두 인스턴스의 호스트·세션 편차가 섞인 값
  const diag = (a, b) => pg.envelope.g3diag?.pairs?.find((p) => p.new === `${a}.xlarge` && p.old === `${b}.xlarge`)?.ratio?.ASYNC;
  const genTbl = genRows.map((g) => `<tr><td>${g.l}</td><td>${g.a} ÷ ${g.b}</td><td>${x(g.my)}</td><td>${x(g.pq)}${diag(g.a, g.b) ? ` <span class="caption">(같은 세션 진단 ${x(diag(g.a, g.b))})</span>` : ''}</td></tr>`).join('');

  // Graviton3 ÷ Graviton2 트랜잭션당 CPU 시간 단축(옛 ÷ 새) — MySQL 본측정 vs PostgreSQL 같은 세션 진단
  const R = (n) => rows.find((r) => r.name === n) || {};
  const G = pg.envelope.g3diag;
  const g32 = G?.pairs?.find((p) => p.new === 'c7g.xlarge' && p.old === 'c6g.xlarge');
  const OLD = 'c6g.xlarge', NEW = 'c7g.xlarge';
  const myRow = (label, k) => ({
    label, user: R(OLD)[`${k}_user_ms`] / R(NEW)[`${k}_user_ms`], sys: R(OLD)[`${k}_sys_ms`] / R(NEW)[`${k}_sys_ms`],
    irq: R(OLD)[`${k}_irq_ms`] / R(NEW)[`${k}_irq_ms`], tps: val(rows, NEW, k) / val(rows, OLD, k),
    share: [R(OLD)[`${k}_kernel_share`], R(NEW)[`${k}_kernel_share`]],
  });
  const pgRow = (label, tag) => {
    const sp = g32?.speedup?.[tag];
    if (!sp) return null;
    return { label, user: sp.user_ms, sys: sp.sys_ms, irq: sp.irq_ms, tps: g32.ratio?.[tag],
      share: [G.instances?.[OLD]?.cpu?.[tag]?.kernel_share, G.instances?.[NEW]?.cpu?.[tag]?.kernel_share] };
  };
  const cpuRows = [myRow('MySQL 기본키 조회', 'select'), myRow('MySQL 읽기·쓰기 비동기 커밋', 'rw'),
    pgRow('PostgreSQL 읽기 전용', 'SELECT'), pgRow('PostgreSQL TPC-B 비동기 커밋', 'ASYNC'), pgRow('PostgreSQL 서버 안 읽기 전용(4 클라이언트, 네트워크 없음)', 'LOCAL_S4')].filter(Boolean);
  const shr = (s) => (s && s[0] != null && s[1] != null ? `${pct(s[0])} → ${pct(s[1])}` : '—');
  const cpuTbl = cpuRows.map((c) => `<tr><td>${c.label}</td><td>${x(c.tps)}</td><td>${x(c.user)}</td><td>${x(c.sys)}</td><td>${x(c.irq)}</td><td>${shr(c.share)}</td></tr>`).join('');

  const n = pairRows.filter((r) => r.p).length, diff = pairRows.filter((r) => r.p && !r.same);
  const tilt = pairRows.filter((r) => r.p).map((r) => r.m.ppd / r.p.ppd);
  const g3my = genRows.filter((g) => g.l.startsWith('Graviton3')), g3s = (k) => g3my.map((g) => g[k]).filter(Number.isFinite);
  const rng = (v) => (v.length ? `${Math.min(...v).toFixed(2)}~${Math.max(...v).toFixed(2)}배` : '—');
  const recs = [];
  recs.push(`같은 Graviton ÷ Intel 짝 ${n}개 중 ${n - diff.length}개는 두 DB의 판정이 같고 ${diff.length}개가 다릅니다. MySQL 값 ÷ PostgreSQL 값은 ${rng(tilt)}${tilt.every((v) => v > 1) ? '로, 모든 짝에서 MySQL 쪽이 Graviton에 더 유리합니다' : '입니다'}.`);
  const d32 = diag('c7g', 'c6g');
  recs.push(`Graviton3 ÷ Graviton2(C/M/R) 처리량은 MySQL ${rng(g3s('my'))}, PostgreSQL ${rng(g3s('pq'))}입니다${d32 ? `(PostgreSQL c7g ÷ c6g는 같은 세션 진단에서 ${x(d32)} — 본측정 값에는 두 인스턴스의 호스트·세션 편차가 섞여 있습니다)` : ''}.`);
  const myRw = cpuRows.find((c) => c.label.startsWith('MySQL 읽기')), pgA = cpuRows.find((c) => c.label.startsWith('PostgreSQL TPC-B')), pgL = cpuRows.find((c) => c.label.includes('서버 안'));
  const pingOld = R(OLD).ping_ms, pingNew = R(NEW).ping_ms;
  if (myRw && pgA) recs.push(`Graviton3에서 트랜잭션당 커널 시간이 MySQL 읽기·쓰기는 ${x(myRw.sys)} 짧아졌지만 PostgreSQL TPC-B는 ${x(pgA.sys)}에 그칩니다${pgL ? `(네트워크를 거치지 않는 서버 안 PostgreSQL은 ${x(pgL.sys)})` : ''}. 같은 네트워크 경로에서 MySQL은 커널 시간이 줄었으므로 'Graviton3의 커널 네트워크 경로가 느리다'는 설명을 지지하지 않습니다. 다만 사용자 시간도 MySQL ${x(myRw.user)}, PostgreSQL ${x(pgA.user)}로 함께 차이가 나 커널만의 문제로 보기 어렵고, MySQL 값은 c6g·c7g 호스트 하나씩(단일 연결 지연 ${fmt(pingOld, 2)}ms · ${fmt(pingNew, 2)}ms)이라 배치 차이가 섞였을 수 있습니다. 원인(연결마다 프로세스를 두는 PostgreSQL과 스레드를 두는 MySQL의 차이 등)은 가설입니다.`);
  recs.push('PostgreSQL 행은 같은 세션 진단(6종, 두 라운드) 값이고 MySQL 행은 본측정(호스트 하나) 값이라 세션이 다릅니다. 처리량 비율은 같은 표본의 회차 중앙값 비율입니다.');

  el.innerHTML = `<h4>Graviton ÷ Intel 가격 대비 성능 (비동기 커밋 쓰기 지표)</h4>
  <div class="table-scroll"><table class="report-table"><thead><tr><th>세대</th><th>짝</th><th>MySQL</th><th>PostgreSQL</th><th>판정</th></tr></thead><tbody>${tbl}</tbody></table></div>
  <h4 style="margin-top:1.5rem">같은 DB 안의 세대 향상 (처리량 비율)</h4>
  <div class="table-scroll"><table class="report-table"><thead><tr><th>단계</th><th>짝</th><th>MySQL</th><th>PostgreSQL</th></tr></thead><tbody>${genTbl}</tbody></table></div>
  <h4 style="margin-top:1.5rem">Graviton3 ÷ Graviton2 (c7g ÷ c6g): 트랜잭션당 CPU 시간이 몇 배 짧아졌나</h4>
  <div class="table-scroll"><table class="report-table"><thead><tr><th>측정</th><th>처리량</th><th>사용자</th><th>커널</th><th>인터럽트</th><th>서버 CPU 중 커널+인터럽트 (c6g → c7g)</th></tr></thead><tbody>${cpuTbl}</tbody></table></div>
  <ul class="recs">${recs.map((r) => `<li>${r}</li>`).join('')}</ul>`;
}
