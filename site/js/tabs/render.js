// The standalone report embeds this same renderer with the same JSON as the SPA.
export function render(root, { rows, envelope }) {
  const slot = name => root.querySelector(`[data-${name}]`);
  const number = (n, digits = 2) => n == null ? '—' : n.toLocaleString('ko-KR', {
    minimumFractionDigits: digits, maximumFractionDigits: digits
  });
  const metrics = {
    seconds: ['단독 완료 시간 (초)', 'min'], pair_s: ['동시 2건 완료 시간 (초)', 'min'],
    solo_rate: ['단독 처리량 (건/시간)', 'max'], pair_rate: ['동시 처리량 (건/시간)', 'max'],
    solo_usd: ['단독 건당 비용 (USD)', 'min'], pair_usd: ['동시 건당 비용 (USD)', 'min'],
    frame_s: ['직렬 프레임 생성 (초)', 'min'], encode_s: ['직렬 인코딩 (초)', 'min'],
    mux_s: ['단독 결합 (초)', 'min'], size_mib: ['영상 크기 (MiB)', 'min'],
    tts_seconds: ['음성 합성 (초)', 'min'], tts_rtf: ['음성 실시간 배율 (RTF)', 'min'],
    libx264: ['기존 x264 (fps)', 'max'], libx265: ['기존 x265 (fps)', 'max'],
  };
  const colors = { Graviton: '#10b981', Intel: '#3b82f6', 'NVIDIA L4': '#8853bd' };
  const charts = [];
  const sorted = (items, key) => items.filter(r => r[key] != null)
    .sort((a, b) => (a[key] - b[key]) * (metrics[key][1] === 'min' ? 1 : -1));

  function table(name, headers, data) {
    const element = document.createElement('table');
    element.className = 'report-table';
    const head = element.createTHead().insertRow();
    for (const label of headers) {
      const cell = document.createElement('th');
      cell.textContent = label;
      head.appendChild(cell);
    }
    const body = element.createTBody();
    for (const values of data) {
      const tr = body.insertRow();
      values.forEach(value => { tr.insertCell().textContent = value; });
    }
    const wrapper = document.createElement('div');
    wrapper.className = 'table-scroll';
    wrapper.tabIndex = 0;
    wrapper.appendChild(element);
    slot(name).replaceChildren(wrapper);
  }

  slot('summary').textContent = `서울 · ${rows.length}개 인스턴스 · 각 5회 중앙값 · ${envelope.generated}`;
  slot('fixture').textContent = '입력 SHA-256 ' + (envelope.fixture || '—');
  const skipped = Object.keys(envelope.skipped);
  if (skipped.length) slot('warning').textContent = '측정 미완료 · ' + skipped.join(', ');
  if (!rows.length) return { destroy() {} };

  const cpu = rows.filter(r => r.encoder === 'libx264');
  const fastest = sorted(rows, 'seconds')[0];
  const cheap = sorted(rows, 'solo_usd')[0];
  const bestCpu = sorted(cpu, 'seconds')[0];
  const picks = [['단독 최단 시간', fastest, number(fastest.seconds) + '초'],
    ['단독 최저 비용', cheap, '$' + number(cheap.solo_usd, 6)]];
  if (bestCpu) picks.push(['CPU 최단 시간', bestCpu, number(bestCpu.seconds) + '초']);
  for (const [title, row, detail] of picks) {
    const card = document.createElement('div');
    card.className = 'summary-card';
    card.innerHTML = '<h3></h3><div class="value"></div><div class="detail"></div>';
    card.querySelector('h3').textContent = title;
    card.querySelector('.value').textContent = row.name;
    card.querySelector('.detail').textContent = detail;
    slot('picks').appendChild(card);
  }
  const bestBatch = sorted(rows, 'pair_usd')[0];
  slot('insight').textContent = `단독 작업은 ${fastest.name}에서 가장 빨리 끝납니다. 두 건씩 처리할 때는 ${bestBatch.name}의 건당 비용이 $${number(bestBatch.pair_usd, 6)}로 가장 낮습니다. ` +
    (bestCpu ? `기존 libx264 설정을 유지하면 ${bestCpu.engine} ${bestCpu.name}가 가장 빠릅니다.` : '');

  const voiceRanking = sorted(cpu, 'tts_rtf');
  if (voiceRanking.length >= 2) {
    const voiceCpu = voiceRanking[0];
    slot('voice-pick').textContent = `음성 합성까지 CPU 한 대에서 처리한다면 16 GiB ${voiceCpu.name}를 권합니다. ` +
      `측정한 CPU 가운데 음성 1초당 합성 시간이 ${number(voiceCpu.tts_rtf)}초로 가장 짧았습니다.`;
  }
  const intel = rows.find(r => r.name === 'c8i.xlarge');
  const arm = rows.find(r => r.name === 'c9g.xlarge');
  const gpu = rows.find(r => r.name === 'g6.xlarge');
  if (gpu && intel) {
    slot('gpu').textContent = `L4는 c8i 대비 단독 처리량이 ${number(intel.seconds / gpu.seconds)}배이고 ` +
      `건당 비용은 ${number(gpu.solo_usd / intel.solo_usd)}배, 파일 크기는 ${number(gpu.size_mib / intel.size_mib)}배입니다. ` +
      '기존 CPU 렌더러를 GPU로 옮길 때는 NVIDIA EGL과 NVENC를 모두 활성화해야 같은 경로가 됩니다.';
  }
  if (intel && arm) {
    const ratio = arm.frame_s / intel.frame_s;
    slot('comparison').textContent = `이번 직렬 진단에서 c9g의 프레임 생성 시간은 c8i의 ${number(ratio)}배였습니다. ` +
      `반면 인코딩은 각각 ${number(arm.encode_s)}초와 ${number(intel.encode_s)}초였습니다. ` +
      '최종 인스턴스 선택에는 자막 합성과 프레임 읽기, 인코딩을 동시에 수행한 단독·동시 실측을 사용했습니다.';
  }
  const ordered = sorted(rows, 'seconds');
  table('stages', ['타입', 'EGL', '인코더', '프레임 초', '인코딩 초', '결합 초', 'MiB'],
    ordered.map(r => [r.name, r.renderer, r.encoder, number(r.frame_s), number(r.encode_s), number(r.mux_s), number(r.size_mib)]));
  table('speech', ['타입', '모델 로드 초', '합성 초', '음성 길이 초', 'RTF', '문장당 USD', '음성 1분당 USD'],
    sorted(rows, 'tts_seconds').map(r => [r.name, number(r.tts_load_s), number(r.tts_seconds),
      number(r.tts_audio_s), number(r.tts_rtf), number(r.tts_usd, 6), number(r.tts_minute_usd, 6)]));
  table('video', ['타입', '기존 x264 fps', '기존 x265 fps', '이번 직렬 인코딩 fps', '이번 영상 1건 초'],
    sorted(cpu, 'libx264').map(r => [r.name, number(r.libx264), number(r.libx265), number(1200 / r.encode_s), number(r.seconds)]));
  table('runs', ['타입', '1회 초', '2회 초', '3회 초', '4회 초', '5회 초', '단독 중앙값 초'],
    ordered.map(r => [r.name, ...r.runs.map(run => number(run.seconds)), number(r.seconds)]));
  for (const name of new Set(rows.map(r => r.engine))) slot('filter').add(new Option(name, name));
  for (const [key, [label]] of Object.entries(metrics)) slot('metric').add(new Option(label, key));

  function draw(canvas, items, datasets, stacked = false) {
    const previous = charts.findIndex(c => c.canvas === canvas);
    if (previous >= 0) charts.splice(previous, 1)[0].destroy();
    try {
      charts.push(new Chart(canvas, {
        type: 'bar',
        data: { labels: items.map(r => r.name), datasets },
        options: { indexAxis: 'y', responsive: true, maintainAspectRatio: false,
          plugins: { legend: { display: stacked } },
          scales: { x: { beginAtZero: true, stacked }, y: { stacked } } }
      }));
    } catch (error) {
      canvas.parentElement.hidden = true;
      slot('warning').textContent = '차트를 불러올 수 없습니다. 아래 표에서 비교할 수 있습니다.';
    }
  }

  function update() {
    const key = slot('metric').value;
    const filter = slot('filter').value;
    const selected = sorted(rows.filter(r => !filter || r.engine === filter), key);
    const columns = [
      [key, metrics[key][0]], ['hourly', '시간당 USD'], ['seconds', '단독 초'], ['pair_s', '2건 초'],
      ['solo_rate', '단독 건/h'], ['pair_rate', '동시 건/h'], ['gain_pct', '처리량 증감 (%)'],
      ['solo_usd', '단독 USD/건'], ['pair_usd', '동시 USD/건']
    ].filter(([field], index) => !index || field !== key);
    const digits = { hourly: 5, solo_usd: 6, pair_usd: 6, gain_pct: 1 };
    table('ranking', ['타입', ...columns.map(([, label]) => label)], selected.map(r => [
      r.name, ...columns.map(([field]) => number(r[field], digits[field]))
    ]));
    slot('empty').hidden = selected.length > 0;
    draw(slot('chart'), selected, [{ label: metrics[key][0], data: selected.map(r => r[key]),
      backgroundColor: selected.map(r => colors[r.engine]) }]);
  }
  update();
  draw(slot('stage'), ordered, [
    { label: '프레임 생성 (초)', data: ordered.map(r => r.frame_s), backgroundColor: '#3274bf' },
    { label: '인코딩 (초)', data: ordered.map(r => r.encode_s), backgroundColor: '#13a48b' },
  ], true);
  const controls = [slot('metric'), slot('filter')];
  controls.forEach(input => input.addEventListener('change', update));
  return { destroy() {
    controls.forEach(input => input.removeEventListener('change', update));
    charts.forEach(chart => chart.destroy());
  } };
}
