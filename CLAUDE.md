# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

EKS EC2 Node Benchmark - 다양한 EC2 인스턴스 타입(5세대~8세대, 54개)의 성능을 비교하는 Kubernetes 기반 벤치마크 프로젝트. Karpenter를 사용하여 노드를 동적 프로비저닝.

리포트는 과거 벤치마크별 독립 HTML 11개(`reports/*-report.html`)에서 통합 SPA(`site/`, 12개 탭 —
11개 벤치마크 + 종합)로 전환됨(2026-07-12). 자세한 내용은 아래 "통합 대시보드 SPA" 섹션과 설계
스펙 `docs/superpowers/specs/2026-07-08-unified-dashboard-design.md`(레이아웃/배포/데이터
파이프라인), `docs/superpowers/specs/2026-07-09-dashboard-tab-content-design.md`(탭별 콘텐츠
명세·표준 골격·shared.js 컴포넌트·데이터 스키마) 참고.

## 현재 상태 (2026-12-12)

### Curious 렌더링 (`#render`)

- `benchmarks/render/README.md`의 입력 준비와 GPU 수명 주기 참조. 타입당 단독 Job 안에서 첫 50초를 5회 반복, 5개 구간 동시 렌더와 동시 2건, 별도 직렬 진단을 측정한다.
- `CURIOUS_ROOT=/path/to/curious bash scripts/generate-render-benchmark.sh`로 CPU 7종, 인자 `g6.xlarge`로 NVIDIA L4를 실행한다. 원본 프로젝트 파일과 영상은 로컬 임시 공간과 Pod 내부에서만 사용한다.
- `python3 scripts/generate-render-report.py`가 `results/render/*/job.log`와 과거 인코딩 발췌 `video.csv`로 SPA 데이터와 독립 HTML을 함께 갱신한다.

### Kafka 베이스라인 고지연 원인 확정 + 자동 조정 재측정
- 진단 3단계: (1) `scripts/kafka-diag-pilot.sh` — 느림/빠름이 타입·AZ·클라이언트가 아니라 **브로커 호스트**를 따라가고, 지연 = producer
  버퍼 대기(record-queue-time). (2) `scripts/kafka-diag-sockbuf.sh` — 느린 호스트는 연결 RTT ~0.6ms, 빠른 호스트 ~0.2ms(12호스트, 전부
  같은 AZ), 양쪽 버퍼 -1이면 같은 노드에서 회복. (3) `scripts/kafka-diag-sockside.sh` — **브로커 수신 버퍼만** -1로 바꿔도 회복,
  클라이언트만 바꾸면 그대로. 결과 `results/kafka-diag/{sockbuf,sockside}/`, 노드 샘플러(`kafka-diag-sampler.yaml`)로 CPU·디스크·steal·
  재전송·ENA allowance 초과는 배제.
- 재측정: `SOCKET_AUTOTUNE=1 RESULTS_DIR=results/kafka-autobuf MAX_PARALLEL=8 generate-kafka-benchmark.sh`(브로커 socket.*.buffer.bytes,
  producer·consumer {send,receive}.buffer.bytes = -1) → 56개 전부 261~296MB/s로 수렴 — **단일 producer는 인스턴스 차이를 가르지 못한다**.
  고지연 목록 밖의 m5a/m5ad/m6in/m6idn/r5ad도 같은 이유로 느렸다. 파서는 `produce_mb_autobuf` 지표 추가, 종합 점수(headline.field)는
  베이스라인 대신 8-way(`r.max_produce_mb.value`). Kafka 탭에 진단 절(`envelope.diagnosis`).
- ⚠️ 브로커 설정 확인 시 `grep -m1 'socket.receive.buffer.bytes = '`는 알파벳순 설정 덤프에서 `replica.socket...`(65536)을 먼저 잡는다 →
  줄 시작 고정(`^\s+socket\.receive...`). sockbuf 로그 헤더의 `log:65536`은 이 오류(실제 -1 적용은 sockside에서 확인).

### PostgreSQL OLTP 벤치마크 (`#postgres`)
- PostgreSQL 18.6(`public.ecr.aws/docker/library/postgres:18.6-bookworm`) 서버 단독 + pgbench 클라이언트(c6in.2xlarge, 같은 AZ).
  scale 100(~1.5GB), shared_buffers 25%, 64 클라이언트·6 스레드·prepared, 30s 워밍업 → 읽기 전용 / TPC-B 비동기 커밋(기본 지표) /
  TPC-B 동기 커밋 각 60s × 5회. 실행: `SERVER_READY_TIMEOUT=600 JOB_TIMEOUT=2400 MAX_PARALLEL=10 generate-cache-remote-benchmark.sh postgres
  benchmarks/postgres/postgres-server-remote.yaml benchmarks/postgres/postgres-benchmark-remote.yaml postgres-remote-server 5`.
- **클라이언트 32 → 64로 재측정**: 32로 잰 1차(`results/postgres-remote-c32`, 파서 미참조)는 같은 프로세서끼리 TPS가 최대 1.8배 벌어졌다
  (r7i 15.7k vs c7i 8.8k). 진단(`postgres-benchmark-diag.yaml`, `results/postgres-diag{,2,3}`): 단일 연결 SELECT 1 지연이 ~0.07ms /
  ~0.46ms 두 무리로 갈리고, 먼 배치는 32 클라이언트에서 서버 CPU 52~88%(TPS가 왕복 지연에 묶임), 같은 호스트에서 64로 올리면 97~100%.
  가까운 배치는 32에서 이미 100%라 64에서 경합으로 4~14% 낮다 — 64는 어느 배치든 포화시키는 최소 수준. 회차마다 `PING_LAT_MS`와
  `<T>_SERVER_CPU_PCT`(서버 /proc/stat을 `COPY ... FROM PROGRAM`으로 읽음, trust 인증 superuser) 기록.
- ⚠️ readiness probe 기본 timeout 1초: 부하 중 CPU 포화로 pg_isready가 1초를 넘겨 **Service 엔드포인트에서 빠지고 새 연결이 거부**됐다
  (128 클라이언트 진단 전멸, 재시작 0·서버 로그 정상이라 겉보기엔 서버 다운처럼 보임). `timeoutSeconds: 10, failureThreshold: 120`으로 수정.
  부하 벤치마크 서버의 readiness probe는 항상 넉넉하게 둘 것.
- 결과(2026-12-12, 56×5 = 280회, 실패 트랜잭션 0, 지표 = TPC-B 비동기 커밋 회차 중앙값): 최고 m9g 17,148 TPS, 최저 r5a 3,724.
  Graviton ÷ Intel 가격 대비 성능 — 6세대 c 0.93·m 0.91·r 0.84, 7세대 c 0.66·m 0.78·r 0.59(Graviton3가 Graviton2와 거의 같은 TPS),
  8세대 c 0.95·m 0.94·r 1.04, Graviton5 c9g/c8i 1.13·m9g/m8i 1.28. 즉 Graviton5 전까지는 Intel 우위(다른 벤치마크와 반대 방향 — 원인 미조사. 참고: 원격 읽기 전용 트랜잭션당 커널+인터럽트 시간 c8g 0.0254ms·c7i 0.0199ms,
  반면 stress-ng 문맥 전환 처리량은 매 세대 Graviton이 높음 — c6g 1.13M/c6i 0.94M, c8g 1.89M/c8i 1.60M).
  포화 점검(`envelope.placement`, PostgreSQL 탭 '모든 인스턴스를 같은 조건에서 쟀을까요?'): 비동기 커밋 서버 CPU < 95%는 280회 중 13회
  (최저 89.6%, 전부 단일 연결 지연 ≥0.43ms 먼 배치 — c9g·c8i·r8i·c7i-flex), 동기 커밋은 84회(최저 70%) — 빠른 인스턴스에서 WAL fsync 지연이
  상한이라 동기 커밋은 프로세서 지표가 아니다. 본측정 단일 연결 지연은 ~0.08 / ~0.25 / ~0.45ms(+2b c7i-flex ~0.6) 세 무리 이상.
  **CPU가 포화돼도 같은 프로세서끼리 TPS가 최대 25% 벌어진다**(Graviton3 r7g 6,715 ~ c7gd 8,419 — 가까운 배치 무리가 10% 높았으나 같은 세션 재측정에선 c7gd/c7g 라운드별 1.05/1.05 — 절반으로 줄었지만 c7gd가 두 라운드 모두 가까운 배치라 배치와 d 변형은 미분리, Graviton2
  r6gd·Ice Lake m6in은 같은 배치 안 호스트 편차). analysis.py 같은 프로세서 검사는 C/M/R·flex 짝만 보므로 d/n 변형은 잡히지 않는다.
  GNR flex 우위(c8i-flex/c8i 1.15 등)도 flex가 가까운 배치(0.25ms), 표준이 먼 배치(0.45ms)라 배치 효과와 구분되지 않는다.
- **Graviton3 진단(2026-12-12, `scripts/postgres-g3-diag.sh` + `postgres-benchmark-g3diag.yaml`, c6g·c7g·c7gd·c8g·c6i·c7i × 라운드 A/B × 3회
  = 36회, 실패 0, `results/postgres-g3diag/`)**: 같은 세션에선 c7g/c6g 원격 TPC-B 라운드별 1.10/1.17(합쳐서 1.15), 본측정 c7gd/c6g도 1.15 —
  본측정 1.04는 두 인스턴스 모두의 호스트·세션 편차가 섞인 값(c6g는 본측정 7,339 → 재측정 ~7,000으로 내려감; m7g/m6g 1.06·r7g/r6g 0.98도 낮았다). 그래도 Redis 1.49·Valkey 1.42·Nginx 1.34보다 작은 이유: 서버 CPU의 ~53%가 커널(sys)+네트워크 인터럽트이고,
  트랜잭션당 커널 시간이 Graviton3에서 1.14배(인터럽트 1.05배)만 준다(Graviton4÷3은 1.47·1.54배). 네트워크를 뺀 서버 안 pgbench(4 클라이언트,
  유닉스 소켓)에서도 Graviton3는 사용자 영역(PostgreSQL+pgbench) 1.62배 빠른데 트랜잭션당 커널 시간은 0.98배로 줄지 않는다(커널 안 어느 부분인지 —
  문맥 전환 등 — 는 가설).
  stress-ng switch(문맥 전환) c7g/c6g도 C/M/R 모두 1.16~1.17(c8g/c7g 1.43~1.46). 커널 6.18·4KB 페이지·휴즈 페이지 off·Spectre v2 "CSV2, BHB"는
  세 Graviton 세대가 같았다. 마이크로아키텍처 원인은 미확인. 탭 'Graviton3는 왜…' 절(`envelope.g3diag`).
  템플릿 함정: Kubernetes가 command 안의 `$$`를 `$`로 줄여 PL/pgSQL `$$` 인용이 깨진다 → `$f$` 태그 사용.
- 8세대 짝 호스트 3대 재측정(2026-12-12, 6종 × 라운드 A/B/C × 5회 = 90회, 실패 0, `results/hostcheck/postgres/`): 3호스트 종합 c 0.95→**0.91**(세 라운드 모두 Intel 우위), m 0.94→**0.97(비슷)**(라운드 A만 m8i가 가까운 호스트 0.25ms에 붙어 CPU 99.7%·15,259 TPS·0.87, '비슷'이 나온 B/C는 m8i가 먼 호스트에서 CPU 93~98%로 덜 포화된 라운드 — 포화 기준이면 Intel 우위 쪽), r 1.04→1.00(모두 비슷). 같은 먼 배치(~0.45ms)에서 Graviton4는 서버 CPU 97~99.7%로 포화되지만 Intel 8세대(c8i·r8i·m8i B/C)는 86~98%에 머문다 — 64 클라이언트도 Intel을 완전히 포화시키지 못하므로 Intel 값은 하한에 가깝다(Intel 우위 방향은 유지).

### MySQL OLTP 벤치마크 (신규, `#mysql`)
- MySQL 8.4 LTS(`public.ecr.aws/docker/library/mysql:8.4`, 8.4.13) 서버 단독 + sysbench 1.0.17 클라이언트(c6in.2xlarge, 같은 AZ) — PostgreSQL과
  같은 원격 설계(64 스레드, 회차마다 `PING_LAT_MS`·서버 CPU 사용자/커널/인터럽트·문맥 전환). buffer pool = RAM 50%, `--skip-log-bin`, 10 테이블 × 100만 행
  (~2.3GB), uniform, 30s 워밍업 → 기본키 조회(point_select) / 읽기·쓰기 비동기 커밋(`innodb_flush_log_at_trx_commit=2`, 기본 지표) / 동기 커밋(=1) 각 60s × 5회.
  서버 /proc/stat은 서버 컨테이너가 0.2초마다 `/var/lib/mysql-files/stat`로 복사하고 클라이언트가 `LOAD_FILE`로 읽는다.
  실행: `SERVER_READY_TIMEOUT=600 JOB_TIMEOUT=2400 MAX_PARALLEL=10 generate-cache-remote-benchmark.sh mysql benchmarks/mysql/mysql-server-remote.yaml
  benchmarks/mysql/mysql-benchmark-remote.yaml mysql-remote-server 5`(56종 2시간 12분).
- 결과(2026-12-12, 280회, 오류 0, 지표 = 비동기 커밋 회차 중앙값): 최고 m9g 5,509 TPS, 최저 m5a 874. 서버 CPU는 비동기 커밋 280회 모두 ≥95%(최저 95.8%),
  동기 커밋도 7회만 미달(최저 90.2%) — PostgreSQL과 달리 동기 커밋도 CPU가 상한. **기본키 조회는 45회 미달(최저 62.2%, 8세대·Graviton5 등 11종, 단일 연결 지연
  ≥0.23ms)** — 질의 1건 트랜잭션이라 64 연결로도 왕복에 묶여 그 인스턴스 값은 하한(m9g 183k TPS는 클라이언트 CPU 70%라 클라이언트도 상한 후보).
- **PostgreSQL과 판정이 반대**: Graviton ÷ Intel 가격 대비 성능 6세대 c 1.03·m 1.08·r 1.02, 7세대 c 0.99·m 1.19·r 1.19, 8세대 c 1.34·m 1.40·r 1.36,
  Graviton5 c9g/c8i 1.92·m9g/m8i 2.12 — 11짝 중 9짝이 PostgreSQL과 판정이 다르고 MySQL ÷ PostgreSQL 비율은 모든 짝에서 1.11~2.00(MySQL 쪽이 Graviton에 유리).
  Graviton3 ÷ Graviton2 처리량 MySQL 1.34~1.49 vs PostgreSQL 본측정 0.98~1.06(같은 세션 진단 c7g/c6g 1.15). 6·7세대 MySQL 짝(0.99~1.19)은
  호스트 하나·판정 경계(0.85~1.15) 안이라 판정이 흔들릴 수 있다 — 확실한 차이는 8세대·Graviton5 짝.
- **Graviton3 커널 시간 교차 검증**: c7g ÷ c6g 트랜잭션당 커널 시간 단축이 MySQL 읽기·쓰기 1.33배(사용자 1.40배)인데 원격 PostgreSQL TPC-B는 1.12배(사용자 1.21배),
  서버 안 PostgreSQL(네트워크 없음) 0.98배 → 같은 네트워크 경로에서 MySQL 커널 시간은 줄어 "Graviton3 커널 네트워크 경로" 설명을 지지하지 않는다. 단 사용자 시간도
  함께 차이 나고(1.40 vs 1.21), MySQL c6g(0.10ms)·c7g(0.47ms)는 호스트 하나씩·배치가 달라 확정은 아님(프로세스 vs 스레드 모델 등 원인은 가설). 기본키 조회 트랜잭션당 문맥 전환은 같은 6종에서 MySQL 1.13~1.24회, PostgreSQL 1.09~1.11회로 비슷(MySQL 56종 전체 1.09~1.66). MySQL은 본측정, PostgreSQL은 진단 세션 값.
- 같은 프로세서 안 최대 20%(Ice Lake m6in 1,547 vs 나머지 ~1,800), Sapphire Rapids c7i 2,577 vs m7i 2,182(1.18배, 둘 다 먼 배치 — 신뢰도 경고). 7세대 c/m 판정
  (0.99 vs 1.19)은 어느 Intel 호스트를 짝으로 쓰느냐에 달렸다. analysis.py는 짝 **양쪽**이 이상치일 때만 판정을 보류하므로 c7g/c7i·m7g/m7i는 보류되지 않는다.
  8세대 짝은 1.34~1.40이라 판정 경계(0.85~1.15) 밖 — 호스트 3대 재측정 대상 아님.
- 공용 렌더러: 포화·배치 점검 절을 `site/js/report.js` `placementReport()`로 옮겼고(PostgreSQL·MySQL 공용), 문장은 데이터로 갈린다(기준 미달 ≤10%면 '포화',
  아니면 PostgreSQL식 'fsync가 상한' 문장). MySQL 탭 'PostgreSQL과 같은 결론일까요?' 절은 `loadData('postgres')`로 짝·세대·CPU 구성을 나란히 그린다.
- ⚠️ 함정: (1) root는 `caching_sha2_password`라 TLS를 끈 TCP로는 인증 거부("requires secure connection") → readiness probe도 `sb`(mysql_native_password) 계정·
  127.0.0.1로. (2) sysbench Lua로 여러 줄 결과를 찍을 때 접두사는 **모든 줄**에 붙일 것(`gsub("\n", "\nQ:")`) — 첫 줄만 붙여 문맥 전환 값이 0이 됐다(스모크).
  (3) 실행기의 서버 기동 실패 정리에 PVC가 빠져 있어 다음 시도가 반쯤 초기화된 데이터 디렉터리를 재사용 → 실패 경로에서 PVC도 삭제하게 수정.
  (4) datadir은 PVC 루트가 아닌 하위 디렉터리(`lost+found`).

### 같은 클라이언트↔서버 호스트 배치 효과(일반화)
Kafka(단일 연결, 고정 창)와 pgbench(32 동기 클라이언트)는 같은 현상이다: **동시성이 서버 용량 ÷ 왕복 지연보다 작으면 결과가 CPU가 아니라
호스트 배치를 잰다**. 같은 AZ 안에서도 호스트 쌍 왕복 지연이 ~3~6배 차이 난다. Redis·Valkey io-threads 4 변형(서버 CPU가 남는 조건)도 회차
값이 두 무리(~16만/~24만)로 갈려 같은 원인으로 추정(클라이언트 노드별 지연은 미기록 — 확인하려면 클라이언트에 PING 측정 추가).
새 원격 벤치마크는 서버 CPU 사용률과 연결 왕복 지연을 회차마다 남길 것.

### 8세대 Graviton/Intel 짝 호스트 3대 재측정 (`scripts/hostcheck-8gen.sh`)
- 종합 판정표에서 c8g/c8i·m8g/m8i·r8g/r8i 가격 대비 성능이 0.85~1.15라 판정이 뒤집힐 수 있는 칸만, 같은 세션에서 라운드 A/B/C(라운드마다
  서버 노드를 지워 새 호스트) × 5회. 각 정본 실행기에 `RESULTS_DIR`(또는 `OUTNAME`/`RESULTS_SUBDIR`)만 바꿔 재사용 → `results/hostcheck/<bench>/round<X>/`
  (SpringBoot r는 `results/springboot-clock/round<X>/`). 분석 `scripts/dashboard/hostcheck.py`(envelope `hostcheck`), 종합 탭 '호스트가 바뀌면
  판정도 바뀔까요?' 절 + 판정표 셀에 '호스트 N대' 표기. SpringBoot는 기존 같은 세션 재측정(스레드 실험 호스트 포함)과 같은 표본.
- 결과(정본 → 3호스트 종합, Graviton ÷ Intel 가격 대비 성능): Redis m 1.14→1.26 · Valkey m 1.14→1.20 · Redis-io4 c 1.13→1.20 ·
  Valkey-io4 c 1.11→1.16, m **1.00(비슷)→1.14(Graviton)**, r 1.07→1.11 · Kafka 8-way c **0.99(비슷)→1.21**, m **1.03(비슷)→1.28**, r 1.08→1.17 ·
  iperf3 c 1.07→1.18(c8g·c8i 모두 12.4Gbps 버스트 상한 — 가격 비율일 뿐) · SpringBoot c 1.08→0.97(비슷), m 1.02→0.98, r **1.09(Graviton)→1.00(비슷)** · PostgreSQL c 0.95→0.91, m **0.94(Intel)→0.97(비슷)**, r 1.04→1.00.
- Kafka 8-way는 정본(2026-07) c8i 1,068 → 이번 세션 ~960, c8g 901 → ~980으로 세션 간 이동이 컸다(정본 단일 세션 판정을 그대로 믿지 말 것).
- ⚠️ **맨 `wait` 금지**: run_round의 iperf3/springboot 분기가 `... & done; wait`라 chain()이 먼저 띄운 track 무한 루프까지 기다려 라운드 A 뒤
  80분 멈췄다 → 띄운 PID만 `wait "${pids[@]}"`. 백그라운드 모니터 루프를 띄운 셸에서 맨 `wait`를 쓰지 말 것.

### 노드 해제 도구·기타 교훈
- `scripts/release-benchmark-nodes.sh <types...> | --nodes <names...>`: benchmark-server 노드풀만, DaemonSet 외 파드가 없는 노드의 nodeclaim만
  지운다(`BUSY_WAIT`, 기본 180s, 0=바로 건너뜀). 플랫폼 노드풀에도 c7g.xlarge가 있으니 노드풀 라벨 없이 지우지 말 것.
- `pkill -f '<패턴>'`/`pgrep -af`는 그 패턴을 담은 **자기 셸 명령줄도 매칭**한다(실행기 대신 자기 셸을 죽임, exit 144). PID를 확인해 `kill <pid>`.
- 실행 중인 bash 스크립트 수정 금지(2026-11-04 교훈)를 이번에도 한 번 어겼다(release-benchmark-nodes.sh, 영향 없었음) — 수정 전 `ps`로 확인.

## 이전 상태 (2026-12-07)

### 인스턴스 55→56: m9g.xlarge(Graviton5) 추가
서울 2a/2b/2c 오퍼링, 물리 4코어·3.3GHz·16GiB, $0.24056/hr(`aws pricing get-products`, 2026-12-07 조회). 라이브
`benchmark-server` NodePool에 `kubectl patch`로 추가(56개), `config/instances-4vcpu.txt`·`karpenter/nodepool-4vcpu.yaml`·
`common.py` PRICE·`config/hardware-4vcpu.json`(fetch_hardware.py 재실행) 동기화.
- **백필 완료(2026-12-07, 05:55~08:35, 실패 0)**: c9g와 같은 실행기로 sysbench CPU/메모리·stress-ng·passmark·iperf3(+UDP)·nginx·
  ES 콜드스타트/Rally·SpringBoot(wrk+콜드스타트 JVM 기본값)·Redis/Valkey(+io4, 2a)·web 5스택(2c)·ClickHouse·Kafka 3종·
  sbmem2/sbmem(2c, 24→25개) 각 5회. Geekbench만 미측정(업로드 차단). 7개 체인 병렬(체인 내 순차)로 m9g 노드 최대 ~8대.
- **클라이언트 CPU 요청 7→6**(`web-benchmark-remote.yaml`, `mem{,2}-benchmark-remote.yaml`): 2026-11-16 설치된 CloudWatch 애드온
  DaemonSet(dcgm-exporter·neuron-monitor는 GPU/Neuron 전용인데도)을 Karpenter가 합산해 7 + 1221m > c6in.2xlarge 7910m →
  2c 클라이언트 노드를 영구히 안 만듦(`no instance type has enough resources`, 파드 Pending). 클라이언트는 노드 단독 점유·limit 없음이라
  측정 조건은 같다. kafka max/ramp(6)는 들어감.
- **빈 노드가 안 지워짐**: `benchmark-server` NodePool 중단 예산이 10%(=1대)인데, 다른 세션의 sb-flex48 노드 2대가 2026-12-04부터
  삭제 중(drain 대기)으로 예산을 점유 → 측정 끝난 m9g 노드 10대가 2시간 넘게 남음. 빈 것을 확인하고 `kubectl delete nodeclaim`으로 정리했다.
  백필 후에는 빈 노드가 실제로 사라졌는지 확인할 것.
- 결과(m9g / m8i 가격 대비 성능): sysbench 2.35 · stress-ng 2.84 · web 2.02 · ES 1.80 · ClickHouse 1.78 · Redis-io4 1.76 ·
  SpringBoot 1.48 · Redis 1.36 · Valkey 1.31 · iperf3 1.30 · Nginx 1.27 · Valkey-io4 1.26 · Kafka 1.20 · sbmem2 1.15(모두 Graviton 우위),
  PassMark 0.75(Intel 우위). m9g 신뢰도 경고 0, c9g/m9g 같은 프로세서 이상치 없음.
- analysis.py: m9g/m8i 짝(`PAIR_SPECS`), m 세대 체인 m6g→m7g→m8g→m9g, 같은 프로세서 C/M `["c9g","m9g"]` 추가.
  report.js의 Graviton5 문장·짝은 `${pf}9g`로 일반화(r9g는 없어 자동 생략), 종합 판정표 Graviton5 열은 기존
  패밀리 치환으로 m 행에서 m9g/m8i를 읽는다.
  SpringBoot·web 탭 본문도 m9g 포함(web은 시나리오·세대 문장을 c/m 루프로).
- **SpringBoot M 패밀리 같은 세션 재측정(2026-12-08)**: c9g 재측정(2026-11)과 같은 방식 — m9g·m8i·m8g를 한 세션에서
  라운드 A/B/C × 5회(C2 전용, wrk -t2, `RESULTS_SUBDIR=springboot-clock/round<X> SKIP_COLDSTART=1 backfill-springboot.sh`),
  라운드마다 빈 노드클레임을 지워 새 호스트(타입당 3대) 강제. node-sampler DaemonSet 대상도 이 3개로 바꿈
  (`benchmarks/system/node-sampler.yaml`, 라이브도 patch). 결과: m9g/m8i 처리량 1.42배·가격 대비 1.53배(Graviton 우위,
  본 데이터 짝 1.48과 일관), m8g/m8i 0.98배(비슷 — c8g/c8i 0.97과 같은 양상), 4월 값 대비 드리프트 m9g +1.7%·m8i −1.9%·m8g −5.4%.
  파서 `remeasure_same_session()`이 c·m 패밀리 짝을 모두 만들고, 재측정 월은 회차 로그 `RUN_START`에서 읽는다
  (드리프트 라벨 "2026-11 재측정"/"2026-12 재측정"). 탭은 m9g 재측정 짝이 있으면 그 값으로 판정한다.
- **web 파서 완료 조건**: 정본 전부가 5회 완료된 스택만 보이던 규칙이라 신규 인스턴스를 목록에 넣으면 web 탭이 통째로
  비었다(coverage 55→0) → 어느 web 스택에도 디렉터리가 없는 인스턴스는 완료 조건에서 제외. 백필이 web 스택 하나라도
  시작되면 나머지 스택은 m9g가 끝날 때까지 다시 숨는다 — web 백필은 5개 스택을 이어서 끝낼 것.
- 서울에 c9gd·m9gd·c8gd.xlarge도 오퍼링이 있으나 목록에 없음(추가 여부 미정).

## 이전 상태 (2026-11-04)

### 인스턴스 54→55: c9g.xlarge(Graviton5) 추가
서울 2a/2b/2c 오퍼링, 물리 4코어·3.3GHz·8GiB, $0.19568/hr. 라이브 `benchmark-server` NodePool에
`kubectl patch`로 추가했고 `config/instances-4vcpu.txt`·`karpenter/nodepool-4vcpu.yaml`·`common.py` PRICE·
`GRAVITON_GEN_NUM{9:5}`도 동기화함. **기존 벤치마크의 c9g 원시 데이터는 아직 없음**(백필 예정). 새로 측정하는
벤치마크(web 등)는 정본 목록을 읽으므로 자동 포함.

### 리포트형 분석 레이어 (SpringBoot 탭 파일럿)
외부 재측정 리포트(`graviton-intel-springboot-benchmark.pdf`, 2xlarge 8종)의 분석 구조를 54개·전 벤치마크로
일반화하는 중. SpringBoot 탭이 파일럿이고, 나머지 탭은 같은 틀로 순차 전환 예정.
- `scripts/dashboard/analysis.py`: 회차 값 → 중앙값·변동계수, 기준선(c7i.xlarge) 대비 성능/가격 대비 성능 배수,
  같은 세대 Graviton/Intel 짝, AMD 짝, flex 짝, 세대 향상 체인, C/M/R, 판정(±5%), 신뢰도 경고.
  **수치는 여기서만 계산** — 탭 JS는 그리기·문장 조립만, HTML에 숫자 하드코딩 금지.
  - 판정 밴드 ±5% 근거: SpringBoot Graviton 16개 동일 설정 재측정 드리프트 |Δ| 중앙값 2.6%, 최대 12.1%.
  - 신뢰도 경고 임계값은 지표별 분포 기준(CV > max(3%, 중앙값×2) 등). 같은 프로세서 짝(flex/표준, C/M/R)이
    ±15% 넘게 벌어지면 '호스트 차이 의심'으로 표시하고 그 짝의 판정은 '재측정 필요'로 보류.
- `site/js/report.js`: analysis 블록 렌더러(핵심 결과표, 사양표, 신뢰도표, 회차 점 막대, 비율 막대+밴드,
  짝 비교표, 덤벨, 패밀리표, 가격표). shared.js의 '추가 금지' 원칙은 유지하고 리포트 렌더러는 이 파일에 둔다.
- `scripts/dashboard/fetch_hardware.py` → `config/hardware-4vcpu.json`(EC2 DescribeInstanceTypes + Pricing
  physicalProcessor, 조회일 포함). `instances.json`의 `hw` 필드로 조인. 인스턴스 추가 시 재실행.

### 리포트 골격 전 탭 확산 (2026-11-04)
- 12개 벤치마크 탭 모두 상단에 `standardReport()`(site/js/report.js)를 쓰고, 기존 차트는 "부록: 상세 차트"로 남김
  (SpringBoot만 수동 구성 파일럿). 각 파서는 `analysis.report(runs, specs, PRICE)`로 회차 요약(`instances[n].r`)과
  `analysis` 블록을 만들고, build_data가 `headline.analysis_key`(= analysis 첫 키)를 채운다. 종합 탭은 이 키만으로
  벤치마크별 Graviton ÷ Intel 판정 매트릭스를 그리며(분기 0줄), `headline.caveat`이 있으면 각주로 표시.
- 지표 옵션: `memory_sensitive`(ClickHouse/ES/Kafka — C/M/R 차이가 정상이라 같은 프로세서 C/M/R 이상치 검사 끔),
  `known_suspects`(문서화된 알려진 이상 — Kafka 베이스라인 고지연 11개가 낀 짝은 판정 보류).
- 회차 값 출처: geekbench는 로컬 로그 점수가 0(Browser 업로드 전용)이라 레거시 평균 1개(n=1, CV 산출 불가).
  passmark는 원시 로그 SUMM_CPU/CPU_SINGLETHREAD(레거시 평균과 일치 확인). stress-ng 종합 지수는 7종 bogo ops/s
  회차별 기하평균(레거시 `total`은 산식 미상이라 미사용). clickhouse는 세트별 43쿼리 hot 합계, kafka는 회차별 produce MB/s
  — 둘 다 기존 리포트 스크립트의 parse_log를 importlib로 불러 씀.
- PassMark만 c8g/c8i가 0.57배(Intel 우위): 정수 연산은 동등, 부동소수점은 c8g 우위인데 압축·암호화·AVX-512(arm64는 0점)
  항목이 x86에 유리 → 아키텍처 비교에 부적합하다고 탭·종합 각주에 명시.

### SpringBoot 원시 데이터에서 확인된 사실 (리포트에 반영)
- wrk 로그 270개 소켓/HTTP 오류 0건. wrk 대상은 `springboot-simple`의 `/`(기존 탭의 "PetClinic에 wrk"는 오기였음).
- **콜드스타트 JVM 프로파일 혼재**: 2026-01-20 수집 51개는 JVM 기본값(템플릿 `aef8bca`), 2026-07 백필 3개
  (c8gn/r8gd/m8i-flex)는 C2 전용(`6357488` 이후 템플릿) → 파서가 로그 Timestamp로 판별해 비교에서 제외.
- `results/springboot-flex/timeseries-all.csv`(10분 지속)는 2026-01 수집 = **JVM 기본값**(`9ecbf03` 시점
  server.yaml에 `-XX:-TieredCompilation` 없음). 이 조건에서 c8g/c8i 처리량 0.80배·가격 대비 성능 0.94배(Intel 우위)로,
  C2 전용 본측정(1.08배, Graviton 우위)과 판정이 뒤집힌다 — c100끼리 비교 시 c8g −11%, Intel 8세대 −4~+11%.
- `results/springboot-optimal`(커밋 `6357488`)은 Intel/AMD=Tiered 기본값, Graviton=C2 전용 → Graviton 쪽은
  '같은 설정 재측정' 드리프트 측정용으로만 사용.
- c7i.xlarge(기준선)는 회차가 두 무리(75k×3, 62k×2)로 갈리고, c7i-flex.xlarge는 c7i의 1.38배(같은 프로세서)
  → 둘 다 재측정 후보.

### c9g.xlarge 백필 + 노드 샘플러 (2026-11-04)
- 백필 실행기: `scripts/backfill-job.sh <sysbench-cpu|sysbench-memory|stress-ng|passmark|iperf3|nginx|es-coldstart> <inst>`,
  `scripts/backfill-springboot.sh <inst>`(콜드스타트는 비교군과 같은 JVM 기본값으로 실행 + `COLDSTART_PROFILE` 마커),
  캐시 4종은 `INSTANCES_OVERRIDE=<inst> generate-cache-remote-benchmark.sh ...`, ClickHouse/Kafka 3종은 기존 스크립트(완료분 skip).
  Geekbench는 로컬 점수가 0(Browser 업로드 전용)이라 백필 대상 아님.
- ClickHouse/Kafka는 `results/<x>/data.json`을 읽으므로 원시 로그 추가 후 `scripts/generate-{clickhouse,kafka}-report.py`를
  먼저 돌려야 대시보드에 반영된다. passmark/stress-ng 파서는 레거시 JSON에 없는 인스턴스를 원시 로그로 보충한다.
- **ES Rally 백필(2026-11-11)**: c9g/c8gn/r8gd/m8i-flex는 Rally(index-append) 로그가 없어 `scripts/backfill-es-rally.sh <inst>...`로
  같은 템플릿·같은 순서(인스턴스별 ES 서버 1개 → Rally 5회 순차)로 채움 → rally 55/55. 기존 `generate-elasticsearch-benchmark.sh`는
  55개 동시·context 미고정이라 백필에 쓰지 말 것. 여러 인스턴스가 공용 ConfigMap `es-config`를 동시에 apply하면 충돌하므로 백필
  스크립트는 apply를 재시도한다. ES 탭·종합 판정표에 Rally 색인 처리량(`rally_tput`)·p99(`rally_p99`) 분석 추가.
- **부하 중 클럭/CPU 샘플러**: `benchmarks/system/node-sampler.yaml`(DaemonSet, 1초 간격 cpu MHz·노드 CPU%) +
  `scripts/collect-node-sampler.sh`(→ `results/node-sampler/<type>/<node>.log`, 인스턴스 ID·AZ 헤더). **nodeAffinity로
  측정 대상 타입에만 붙인다** — 다른 세션의 장시간 측정 노드(sb-flex48/sb-traffic48)에 붙지 않게 할 것.
  Graviton은 /proc/cpuinfo에 MHz가 없어 NA(고정 클럭).
- ⚠️ **실행 중인 bash 스크립트를 수정하지 말 것**: bash는 스크립트를 실행하며 읽어 들이므로 도중에 파일을 고치면
  실행 위치가 어긋나 문법 오류로 죽는다(2026-11-04 backfill-job.sh 5개 동시 실행 중 수정 → 정리 단계에서 전부 exit 2).
- ⚠️ **kube context 고정 필수**: 2026-11-04에 다른 세션이 current-context를 `fsi-demo-cluster`로 바꿔
  context 미고정이던 generate-clickhouse-benchmark.sh가 엉뚱한 클러스터를 조회해 중단됨 → 고정 추가.
  새 실행 스크립트는 반드시 `kubectl(){ command kubectl --context mall-apne2-mgmt "$@"; }`로 시작할 것.

### Spring Boot 메모리 압박 벤치마크 (2026-11-05, `#web/springboot-memory`)
- 목적: "메모리가 꽉 차고 CPU가 남는" 운영 상황의 가성비(가설: r6g가 m8i보다 유리). 앱 `docker/springboot-memory`(이미지
  `benchmark/springboot-memory:1.2`, Spring Boot 4.1.2 + Corretto 21.0.13, 가상 스레드). 상주 캐시 + POST `/process`(본문 →
  WORK_KB 1MB 작업 객체, 캐시 1항목 교체, HOLD_MS 대기) — 커넥션 = 처리 중 요청 = 쌓인 작업 객체. `/stats`가 GC 정지·old_after_gc·inflight·CPU 보고.
- **현행 설계(2차)**: `benchmarks/springboot-memory/mem-server-remote.yaml` + `mem-benchmark-remote.yaml`, 결과 `results/sbmem-remote/`.
  힙 = **RAM × 60%**(-Xms=-Xmx), 상주 = **전 인스턴스 동일 2GB**(조건 통일 — 차이는 처리량이 쌓는 작업 객체만, 사용자 요구), 본문 8KB, **대기 10초**. 클라이언트가 /version으로 K = (힙 − 상주) ÷ 1MB를 구해
  커넥션을 K의 25/50/60/70/80/90/100/110%로 늘림(각 90s, 2단계 연속 실패 시 중단, OOM 재시작 후 복구 대기). 통과 = p99 ≤ 대기 + 1초 + 오류 0.
  실행: `INSTANCES_OVERRIDE=... SERVER_READY_TIMEOUT=600 generate-cache-remote-benchmark.sh sbmem <server> <client> sbmem-server 5 ap-northeast-2c`.
- **1차 설계 폐기 이유(재현 시 같은 실수 금지)**: (1) 힙 12GB/24GB **절대값** 고정 → R은 RAM의 39%만 써서 메모리 크기가 비교되지 않음.
  (2) 커넥션 단계 고정(2048→3072) → C(힙 5.2GB)는 GC 압박 구간을 건너뛰고 바로 OOM. (3) 대기 1초 → 초당 요청 = 처리 중 요청이라
  할당·GC가 CPU를 먼저 포화(r6g 이론치 50%에서 CPU 93%·GC 70%, 힙은 여유) = '메모리 꽉·CPU 여유'가 아님. (4) 64KB 본문은 R 최대 단계에서
  xlarge 네트워크 기준 대역폭을 넘을 수 있음. 1차 원시 데이터 `results/sbmem{12,24}-remote`, 대기 1초 파일럿 `results/sbmem-pilot-hold1s` — 파서 미참조.
- JVM: G1, AlwaysPreTouch, **ExitOnOutOfMemoryError 필수**(없으면 Tomcat 스레드만 OOM으로 죽고 JVM이 살아 다음 회차가 40분 대기 — 실제 발생).
  Tomcat max-connections는 env `SERVER_TOMCAT_MAXCONNECTIONS=30000`(R은 ~9,500 처리 중 요청).
- **동기화된 파도 금지**: wrk가 전 커넥션을 동시에 열고 대기가 고정(10초)이면 10초마다 전 요청이 한순간에 몰려 수 GB를 한꺼번에 할당
  → GC 3~5%인데 p99 꼬리 1.3초, 큰 인스턴스(R)일수록 불리(Intel R이 25% 단계부터 실패). 클라이언트 lua `delay()`로 커넥션별 첫 요청만
  0~대기 무작위 지연(지연시간 측정 미포함)해 고른 도착으로 해결. 파도 버전 원시 데이터 `results/sbmem-pilot-syncwave`(파서 미참조).
- 상주 = 힙 50% 버전 스모크(`results/sbmem-pilot-live50pct`, 파서 미참조)는 R이 상주 데이터도 2배(9.5GB)라 GC 조건이 달라 폐기 → 상주 고정 2GB로 재측정.

### Spring Boot 메모리 압박 2차 측정 — sbmem2 (2026-11-11, 탭 기본 조건)
- sbmem(위)은 C·M이 아키텍처와 무관하게 같은 OOM 벽(이론 최대 80%)에 닿아 GC 효율 차이가 최대 커넥션에 안 나왔음 →
  이미지 `springboot-memory:1.3`에 `GARBAGE_KB`(요청마다 금방 버려지는 객체, 기본 0) 추가, sbmem2는 4096(4MB).
  템플릿 `mem2-{server,benchmark}-remote.yaml`, 결과 `results/sbmem2-remote/`, 단계 25/50/60/70/75/80/84/88/92/96/100/110%,
  클라이언트 lua `done()`이 `LAT_P95_MS`/`LAT_P999_MS` 출력(wrk 기본 출력엔 p95 없음).
- 결과(24×5): C·M에서 Graviton 3세대 이상(c7g/c8g/c9g/m7g/m8g)은 80%(메모리 벽), Intel 전부와 Graviton2(c6g/m6g)는 75%에서
  서버 CPU ~86~88%로 CPU(GC) 한계. R은 전부 CPU 한계 — r7g/r8g 12,636, r8i 11,827, 나머지 10,1xx.
- 파서는 변형(`VARIANTS`: sbmem, sbmem2)별로 빌드하고 단계는 로그에서 읽는다. 24개가 모두 측정된 sbmem2가 있으면 주 변형,
  탭은 측정 조건 버튼으로 전환(analysis 키가 `<변형>_capacity`라 탭에서 키를 하드코딩하지 말 것).
- 실행기 `JOB_TIMEOUT`은 이제 env로 조정(기본 2400). sbmem2는 단계가 많고 OOM 복구 대기가 있어 한 회차가 40분을 넘을 수 있음
  (m6i run1 실제 타임아웃) → 재실행은 `JOB_TIMEOUT=3600`.
- 헤드리스 Chromium(`--single-process`)은 종료 시 작업 디렉터리에 코어 덤프(수백 MB, 희소 1.4TB)를 남긴다. `site/` 안에서
  띄우면 배포 rsync가 그 파일을 복사하다 멈춤(2026-11-06 실제 발생) → 브라우저 검증은 `site/` 밖에서, 배포 rsync는 `--exclude='core.*'`.

### 빈칸 점검·백필 (2026-11-12~14)
전 벤치마크 데이터의 인스턴스 누락·필드 null을 점검해 채움. 원인이 측정 누락이 아니라 파싱·설정 문제인 경우가 많았다:
- **iperf3 UDP**: 템플릿 Service가 TCP 5201만 열어, Service ClusterIP(172.20.x)로 접속한 회차는 UDP가 전부 실패(146/146),
  다른 주소(10.100.x)로 접속한 원래 회차만 성공(129/129) → 인스턴스마다 UDP 표본 0~5개. `benchmarks/system/iperf3-udp.yaml`
  (Service에 UDP 5201 추가, UDP 시험만)로 55개 × 5회 재측정 → `results/iperf3-udp/`(55개 전부 5/5), 파서가 UDP를 여기서 읽음.
- **ES Coldstart 검색 지표**: `backfill-job.sh`와 원래 측정의 전역 `s/ARCH/<arch>/`가 `SEARCH_*` 출력 라벨까지 `SEarm64_*`로 깨뜨림
  (52개 인스턴스 209회) → 기존 값은 대개 정상 라벨 1회차만의 평균이었다. 파서가 깨진 라벨도 읽고, 스크립트는 `\bARCH\b`로 고침.
  **템플릿 placeholder는 단어 단위로만 치환할 것.** m5a·r5n은 coldstart1.log가 0바이트라 1회차 재측정.
- **ClickHouse·Kafka c9g price/value null**: `generate-{clickhouse,kafka}-report.py`의 자체 가격표에 c9g가 없었음 →
  정본 `scripts/dashboard/common.py` PRICE로 채우게 함. 원시 로그 추가 후엔 이 두 스크립트를 먼저 돌려야 대시보드에 반영된다.
- **PassMark 세부 점수**: 레거시 JSON(Top-15, 일부 추정)이 아니라 원시 로그 `CPU_INTEGER_MATH` 등 5회 평균으로(55개 전부).
- **stress-ng 종합**: headline을 레거시 `total`(산식 미상, 신규 인스턴스 null) 대신 7종 기하평균 `r.geomean.value`로.
- PassMark·stress-ng c8gn/m8i-flex/r8gd는 측정 자체가 없어 `backfill-job.sh`로 5회 백필.
- **Geekbench 51/55 유지**: c9g·c8gn·m8i-flex·r8gd는 업로드가 `unknown error (internal code 35)`로 실패(Geekbench Browser가 이
  네트워크를 Cloudflare로 차단, HTTP 403) → 무료판은 점수를 얻을 수 없음. Pro 라이선스(`--no-upload`)가 있으면
  `scripts/backfill-geekbench.sh`로 측정 가능. 실패 로그는 결과 폴더에 넣지 않았다.
- validate.py `KNOWN_DIFFERENT_SOURCE`에 ES 검색 지표(라벨 복구로 5회 평균)와 m5a·r5n 재측정 회차를 근거와 함께 등록.
- ⚠️ 2026-11-12 06:03 다른 세션의 `~/.aws/credentials` 갱신과 겹쳐 kubectl 인증이 실패(`Unable to parse config file`)해 stress-ng
  2회가 실패 → 같은 명령 재실행으로 채움(멱등). 장시간 실행 중 인증 오류는 이 공유 파일 갱신을 먼저 의심할 것.

### ⚠️ 실행기 동시성: 공유 워크스테이션 cgroup pids 한도
이 워크스테이션의 모든 세션은 cgroup `code-server.service`의 **pids.max=8192(스레드 포함)**를 공유하며 평소에도
다른 세션이 ~7,200을 쓴다. 55개 인스턴스를 한꺼번에 병렬로 돌리면 fork가 EAGAIN으로 실패해 가짜
'서버 기동 실패/실패·타임아웃'이 나고 다른 세션까지 영향을 받는다(2026-11-04 web 본 실행에서 7980/8192 도달).
`generate-cache-remote-benchmark.sh`는 이제 `MAX_PARALLEL`(기본 10) + cgroup 사용률 `PIDS_HIGH_PCT`(기본 92%)
이상이면 투입을 멈추고, apply/wait/job wait의 즉시 실패는 재시도하며 에러를 로그에 남긴다. **다른 실행
스크립트(kafka/clickhouse 등)도 인스턴스 전체를 `&`로 동시에 띄우므로 재실행 전 같은 가드를 넣을 것.**
헤드리스 Chrome 검증도 스레드를 많이 쓰므로 `--single-process`로 띄울 것.

## 이전 상태 (2026-06-29)

### 인스턴스 목록 51→54 확장
`ap-northeast-2a/b/c` 서브넷이 모두 열리면서(이전 a/c만) 8세대에서 빠져 있던 3개 인스턴스를 정본 목록에
추가함(다른 세대는 이미 대응 변형이 있었음 — 5/6/7세대 전체 스윕으로 추가 누락 없음 확인):
- **c8gn.xlarge** (Graviton4, 네트워크 최적화 — c6gn 대응)
- **r8gd.xlarge** (Graviton4 + 로컬 NVMe — r6gd/r7gd 대응)
- **m8i-flex.xlarge** (Intel 8세대 flex — c8i-flex/r8i-flex 대응)

**⚠️ 라이브 NodePool과 `karpenter/nodepool-4vcpu.yaml` 드리프트 발견**: 이 파일은 실제 클러스터에서 쓰이지
않음(다른 NodePool 이름/존재하지 않는 nodeClass 참조). 실제 인스턴스 타입 제약은 라이브 `benchmark-server`
NodePool의 `requirements`에 있으며, 3개 신규 타입은 `kubectl patch nodepool benchmark-server --type=json`으로
직접 추가함(파일도 참고용으로 동기화해 둠). 향후 인스턴스 타입 추가 시 **라이브 NodePool을 직접 patch**할 것.

**백필 완료 (2026-07-02)**: sysbench CPU/Memory, Redis, Nginx, Elasticsearch Coldstart,
SpringBoot(Coldstart+wrk), iperf3, ClickHouse ClickBench — **8종 전부 신규 3개 인스턴스 원시
데이터 수집·검증 완료(54/54)**. 백필 과정에서 발견·수정한 버그 2건 (재현 시 참고):

1. **arch 정규식 버그** (ES coldstart, SpringBoot coldstart): `[[ "$1" =~ g\. ]]` 식 정규식은
   `c8gn.xlarge`/`r8gd.xlarge`처럼 "g" 뒤에 "n"/"d"가 오는 접미사를 못 잡아 **arm64를 amd64로
   오판** → nodeSelector가 `arch=amd64 AND instance-type=c8gn.xlarge`라는 불가능한 조합을 요구해
   영구 `FailedScheduling`. **AWS 용량 문제가 아니었음** — 겉보기엔 그렇게 보여서 처음엔 오진했음.
   해결: `config/instances-4vcpu.txt` 컬럼2를 `awk`로 조회(ClickHouse 스크립트와 동일 패턴), 정규식 금지.
2. **iperf3 서버 IP placeholder 미치환**: 템플릿의 `SERVER="IPERF_SERVER_IP"`는 서버 Service의
   실제 ClusterIP로 sed 치환해야 하는데 누락 → 전 테스트 "Bad file descriptor" 오류로 무효 데이터.
   해결: 서버 배포 후 `kubectl get svc ... -o jsonpath='{.spec.clusterIP}'`로 IP 획득, sed 치환.

**리포트 갱신 범위**: **ClickHouse ClickBench 리포트만 51→54 반영**(파서가 `results/`를 동적 스캔 +
`config/instances-4vcpu.txt` 조회라 재실행만으로 완료, 신규 3개 가격도 `aws pricing get-products`로
조회해 추가). **나머지 6개 리포트(sysbench/Redis/Nginx/ES/SpringBoot/iperf3)는 51개 기준 그대로** —
각 리포트가 과거에 별도 세션이 원시 로그를 수동 집계해 HTML에 JS 배열로 직접 박아넣은 방식이라
(예: sysbench의 `cpu_efficiency`/`mem_efficiency` 산출식) 정확히 재현하려면 원본 집계 로직을
역산해야 해서 리스크가 있어 보류. **원시 로그 자체는 8종 모두 54개 인스턴스분 존재**하니,
추후 이 6개 리포트를 갱신할 때는 새로 만들지 말고 각 리포트의 기존 JS 배열 스키마를 그대로 따라
54개분을 다시 계산해 넣을 것.

## 이전 상태 (2026-04-10)

### 변경사항
- **인스턴스 크기 **: 4 vCPU (xlarge)
- **Anti-affinity 적용**: 모든 템플릿에 `podAntiAffinity` 추가 - 노드 격리 보장
- **JVM Heap 60%**: Elasticsearch, SpringBoot에서 가용 메모리의 60%를 힙으로 설정
- **JVM TieredCompilation OFF**: SpringBoot 벤치마크에서 `-XX:-TieredCompilation` 필수 적용 (아래 상세 설명)

### SpringBoot Docker 이미지

벤치마크 용도에 따라 2개의 이미지가 있음:

| 이미지 | ECR 경로 | 용도 | 크기 | 특징 |
|--------|----------|------|------|------|
| **springboot-simple** | `180294183052.dkr.ecr.ap-northeast-2.amazonaws.com/benchmark/springboot-simple:latest` | wrk throughput | ~80MB | 최소한의 REST API (2개 엔드포인트) |
| **springboot-petclinic** | `180294183052.dkr.ecr.ap-northeast-2.amazonaws.com/benchmark/springboot-petclinic:latest` | **Coldstart** | ~253MB | 실제 애플리케이션 (DB, 템플릿, 다수의 빈) |

#### springboot-simple
- Spring Boot 3.2 + Java 21 기반 최소 앱
- `spring-boot-starter-web`, `spring-boot-starter-actuator` 의존성만 포함
- Cold start 2-3초로 인스턴스 간 차이가 작음
- **wrk HTTP throughput 벤치마크에 사용**

#### springboot-petclinic (Coldstart 측정용)
- [Spring PetClinic](https://github.com/spring-projects/spring-petclinic) 프로젝트 기반
- H2 인메모리 DB, Thymeleaf 템플릿 엔진, 다수의 엔티티/서비스/컨트롤러
- Cold start 5-8초로 인스턴스 간 성능 차이가 명확
- **Coldstart 벤치마크에 사용** - 인스턴스 성능 비교에 적합

#### Dockerfile 위치
```
docker/springboot-simple/Dockerfile      # minimal REST API
docker/springboot-petclinic/Dockerfile   # full PetClinic app
```

#### Multi-arch 지원
두 이미지 모두 `amd64` (Intel/AMD) 및 `arm64` (Graviton) 아키텍처 지원


### 벤치마크 상태 (60% heap, 5회 반복)
원시데이터=실제 로그 파일 수(54개 정본 목록 기준). 리포트=`reports/*.html`에 반영된 인스턴스 수
(원시데이터 확보와 리포트 반영은 별개 — 위 "리포트 갱신 범위" 참고).
| 벤치마크 | 원시데이터 | 리포트 | 반복 | 템플릿 | 결과 위치 |
|----------|------|------|------|--------|-----------|
| Curious 렌더링 | 8개 Job 로그 | 8종 | 5회 | render/render.yaml | results/render |
| sysbench CPU | 54/54 | 51/54 | 5회 | `benchmarks/system/sysbench-cpu.yaml` | `results/sysbench-cpu/<instance>/` |
| sysbench Memory | 54/54 | 51/54 | 5회 | `benchmarks/system/sysbench-memory.yaml` | `results/sysbench-memory/<instance>/` |
| Redis (2026-01, 폐기) | 54/54 | — | 5회 | `benchmarks/redis/redis-server.yaml` 등(localhost) | `results/redis-old-8.4/<instance>/run<N>.log` |
| Redis (원격, AZ고정) | **54/54** | **54/54** | 5회 | `benchmarks/redis/redis-server-remote.yaml` + `redis-benchmark-remote.yaml` | `results/redis-remote/<instance>/run<N>.log` |
| Redis io-threads 4 | **54/54** | **54/54** | 5회 | `benchmarks/redis-io4/redis-io4-server-remote.yaml` | `results/redis-io4-remote/<instance>/run<N>.log` |
| Valkey (원격, AZ고정) | **54/54** | **54/54** | 5회 | `benchmarks/valkey/valkey-server-remote.yaml` + `valkey-benchmark-remote.yaml` | `results/valkey-remote/<instance>/run<N>.log` |
| Valkey io-threads 4 | **54/54** | **54/54** | 5회 | `benchmarks/valkey-io4/valkey-io4-server-remote.yaml` | `results/valkey-io4-remote/<instance>/run<N>.log` |
| Nginx (wrk) | 54/54 | 51/54 | 5회 | `benchmarks/nginx/nginx-*.yaml` | `results/nginx/<instance>/run<N>.log` |
| ES Coldstart | 54/54 | 51/54 | 5회 | `benchmarks/elasticsearch/elasticsearch-coldstart.yaml` | `results/elasticsearch/<instance>/run<N>.log` |
| SpringBoot Coldstart | 54/54 | 51/54 | 5회 | `benchmarks/springboot/springboot-coldstart.yaml` | `results/springboot/<instance>/coldstart<N>.log` |
| SpringBoot wrk | 54/54 | 51/54 | 5회 | `benchmarks/springboot/springboot-benchmark.yaml` | `results/springboot/<instance>/wrk<N>.log` |
| iperf3 Network | 54/54 | 51/54 | 5회 | `benchmarks/system/iperf3-network.yaml` | `results/iperf3/<instance>/run<N>.log` |
| ClickHouse ClickBench | 54/54 | **54/54** | 5세트 | `benchmarks/clickhouse/clickhouse-clickbench.yaml` | `results/clickhouse/<instance>/set<N>.log` |
| Kafka (베이스라인) | 54/54 | **54/54** | 5회 | `benchmarks/kafka/kafka-server.yaml` + `kafka-benchmark.yaml` | `results/kafka/<instance>/run<N>.log` |
| Kafka (포화, 8-way+압축) | 54/54 | **54/54** | 5회×3코덱 | `kafka-server.yaml` + `kafka-benchmark-max.yaml` | `results/kafka-max/<instance>/<codec>-run<N>.log` |
| Kafka (램프업, Phase 3) | 54/54 | **54/54** | 1회(8단계) | `kafka-server.yaml` + `kafka-benchmark-ramp.yaml` | `results/kafka-ramp/<instance>/run1.log` |
| Kafka 베이스라인 (소켓 버퍼 자동 조정) | 56/56 | 56/56 | 5회 | `SOCKET_AUTOTUNE=1 generate-kafka-benchmark.sh` | `results/kafka-autobuf/<instance>/run<N>.log` |
| PostgreSQL OLTP (pgbench) | 56/56 | 56/56 | 5회 | `benchmarks/postgres/postgres-{server,benchmark}-remote.yaml` | `results/postgres-remote/<instance>/run<N>.log` |
| MySQL OLTP (sysbench) | 56/56 | 56/56 | 5회 | `benchmarks/mysql/mysql-{server,benchmark}-remote.yaml` | `results/mysql-remote/<instance>/run<N>.log` |
| PostgreSQL Graviton3 진단 | 6종 | 탭 절 | 2라운드×3회 | `postgres-benchmark-g3diag.yaml` | `results/postgres-g3diag/round<X>/<instance>/run<N>.log` |

### 알려진 결과 문제
- ~~**c7i-flex.xlarge 프로비저닝 불가**~~: mall-apne2-mgmt 클러스터 서브넷이 ap-northeast-2a/2c에만 존재해 2b/2d 전용인
  c7i-flex.xlarge가 프로비저닝 불가했던 문제. SpringBoot wrk는 2026-01-20 수집 시점에 이미 51/51 정상 완료(당시
  "50/51 누락" 기록은 오기). ClickHouse ClickBench는 실제로 누락 상태였다가 **2026-06-29 ap-northeast-2b 서브넷
  추가로 해결**되어 51/51로 재수집 완료.
- **Nginx r8i.xlarge**: run3, run5에서 성능 저하 (80k vs 250k req/sec). 재테스트 필요.
  - 원인: 특정 노드에서 간헐적 성능 저하 (noisy neighbor 또는 CPU throttling 추정)
- ~~**Kafka 베이스라인 고지연 인스턴스 11개**~~: 원인 확정(2026-12-12) — 브로커 소켓 수신 버퍼 고정 × 호스트 배치 왕복 지연.
  `results/kafka-autobuf`(소켓 버퍼 자동 조정)로 56개 재측정, 전부 261~296MB/s로 수렴.
- ~~**Kafka 포화 r5a.xlarge lz4 run4 타임아웃**~~: 최초 전체 실행(810 Job) 중 1건 `JOB_TIMEOUT`(1200s)
  초과로 로그 미수집. 브로커 재배포 후 해당 조합만 단독 재실행해 백필 완료(15/15).

---

## SpringBoot 벤치마크 실행 가이드 (2026-01-20)

SpringBoot 벤치마크는 **Coldstart**와 **wrk** 두 가지 테스트로 구성됩니다.
두 테스트는 **독립적**이므로 병렬 실행 가능합니다.

### 결과 저장 구조
```
results/springboot/
├── c7i-flex.xlarge/
│   ├── coldstart1.log ~ coldstart5.log   # Cold Start 5회
│   └── wrk1.log ~ wrk5.log               # wrk 벤치마크 5회
├── c8g.xlarge/
│   ├── coldstart1.log ~ coldstart5.log
│   └── wrk1.log ~ wrk5.log
└── ... (51개 인스턴스)
```

### 1. Coldstart 벤치마크 (병렬 실행 + 실시간 로그 수집)

**특징**: 51개 인스턴스 × 5회 = 255개 Job을 **동시에** 실행

**⚠️ 중요: TTL 문제**
- `ttlSecondsAfterFinished: 1800` (30분)으로 설정됨
- 255개 Job을 동시 배포하면 먼저 완료된 Job은 TTL 만료로 삭제될 수 있음
- **해결책**: Job 완료 즉시 로그 수집 (배포와 수집을 동시 진행)

**권장 실행 방법 (스크립트 사용)**:
```bash
./scripts/generate-springboot-benchmark.sh coldstart
```

**수동 실행 시 (배포 + 실시간 수집 병렬)**:
```bash
# 터미널 1: Job 배포
INTEL="c5.xlarge c5a.xlarge c5d.xlarge c5n.xlarge c6i.xlarge c6id.xlarge c6in.xlarge c7i.xlarge c7i-flex.xlarge c8i.xlarge c8i-flex.xlarge m5.xlarge m5a.xlarge m5ad.xlarge m5d.xlarge m5zn.xlarge m6i.xlarge m6id.xlarge m6idn.xlarge m6in.xlarge m7i.xlarge m7i-flex.xlarge m8i.xlarge r5.xlarge r5a.xlarge r5ad.xlarge r5b.xlarge r5d.xlarge r5dn.xlarge r5n.xlarge r6i.xlarge r6id.xlarge r7i.xlarge r8i.xlarge r8i-flex.xlarge"
GRAVITON="c6g.xlarge c6gd.xlarge c6gn.xlarge c7g.xlarge c7gd.xlarge c8g.xlarge m6g.xlarge m6gd.xlarge m7g.xlarge m7gd.xlarge m8g.xlarge r6g.xlarge r6gd.xlarge r7g.xlarge r7gd.xlarge r8g.xlarge"

for RUN in 1 2 3 4 5; do
    for instance in $INTEL; do
        safe_name=$(echo "$instance" | tr '.' '-')
        cat benchmarks/springboot/springboot-coldstart.yaml | \
            sed "s/springboot-coldstart-INSTANCE_SAFE/springboot-coldstart-${safe_name}-run${RUN}/g" | \
            sed "s/INSTANCE_SAFE/${safe_name}/g" | \
            sed "s/INSTANCE_TYPE/${instance}/g" | \
            sed "s|kubernetes.io/arch: ARCH|kubernetes.io/arch: amd64|g" | \
            kubectl apply -f -
    done
    for instance in $GRAVITON; do
        safe_name=$(echo "$instance" | tr '.' '-')
        cat benchmarks/springboot/springboot-coldstart.yaml | \
            sed "s/springboot-coldstart-INSTANCE_SAFE/springboot-coldstart-${safe_name}-run${RUN}/g" | \
            sed "s/INSTANCE_SAFE/${safe_name}/g" | \
            sed "s/INSTANCE_TYPE/${instance}/g" | \
            sed "s|kubernetes.io/arch: ARCH|kubernetes.io/arch: arm64|g" | \
            kubectl apply -f -
    done
done

# 터미널 2: 실시간 로그 수집 (완료된 Job 즉시 수집)
while true; do
    for instance in $INTEL $GRAVITON; do
        safe_name=$(echo "$instance" | tr '.' '-')
        mkdir -p "results/springboot/$instance"
        for RUN in 1 2 3 4 5; do
            log_file="results/springboot/$instance/coldstart${RUN}.log"
            [ -s "$log_file" ] && continue  # 이미 수집됨

            job_name="springboot-coldstart-${safe_name}-run${RUN}"
            # Job이 완료되었는지 확인
            status=$(kubectl get job -n benchmark "$job_name" -o jsonpath='{.status.succeeded}' 2>/dev/null)
            if [ "$status" = "1" ]; then
                pod=$(kubectl get pods -n benchmark -l job-name=$job_name --no-headers -o custom-columns=":metadata.name" 2>/dev/null | head -1)
                if [ -n "$pod" ]; then
                    kubectl logs -n benchmark "$pod" > "$log_file" 2>/dev/null
                    echo "[$(date '+%H:%M:%S')] Collected: $instance run$RUN"
                fi
            fi
        done
    done

    # 수집 완료 확인
    collected=$(find results/springboot -name "coldstart*.log" -size +0 | wc -l)
    echo "[$(date '+%H:%M:%S')] Progress: $collected/255 logs collected"
    [ "$collected" -ge 255 ] && break
    sleep 30
done
```

### 2. wrk 벤치마크 (인스턴스별 순차, 인스턴스 간 병렬)

**특징**:
- 각 인스턴스 내에서는 run1 → run2 → run3 → run4 → run5 **순차 실행**
- 서로 다른 인스턴스는 **동시 실행** 가능

**실행 순서**:
1. SpringBoot 서버 51개 배포 (Deployment)
2. 각 인스턴스별로 wrk 벤치마크 5회 순차 실행
3. 로그 수집 후 서버 정리

**Step 1: 서버 배포**
```bash
# Intel 서버 배포
for instance in $INTEL; do
    safe_name=$(echo "$instance" | tr '.' '-')
    cat benchmarks/springboot/springboot-server.yaml | \
        sed "s/INSTANCE_SAFE/${safe_name}/g" | \
        sed "s/INSTANCE_TYPE/${instance}/g" | \
        sed "s|kubernetes.io/arch: ARCH|kubernetes.io/arch: amd64|g" | \
        kubectl apply -f -
done

# Graviton 서버 배포
for instance in $GRAVITON; do
    safe_name=$(echo "$instance" | tr '.' '-')
    cat benchmarks/springboot/springboot-server.yaml | \
        sed "s/INSTANCE_SAFE/${safe_name}/g" | \
        sed "s/INSTANCE_TYPE/${instance}/g" | \
        sed "s|kubernetes.io/arch: ARCH|kubernetes.io/arch: arm64|g" | \
        kubectl apply -f -
done

# 서버 Ready 대기
kubectl wait --for=condition=available deployment -l app=springboot-server -n benchmark --timeout=600s
```

**Step 2: wrk 벤치마크 실행 (인스턴스별 5회 순차)**
```bash
# 각 인스턴스를 백그라운드로 실행하여 병렬화
for instance in $INTEL $GRAVITON; do
    (
        safe_name=$(echo "$instance" | tr '.' '-')
        arch=$([[ "$instance" =~ g\. ]] && echo "arm64" || echo "amd64")
        mkdir -p "results/springboot/$instance"

        for RUN in 1 2 3 4 5; do
            job_name="springboot-wrk-${safe_name}-run${RUN}"

            # wrk Job 배포
            cat benchmarks/springboot/springboot-benchmark.yaml | \
                sed "s/INSTANCE_SAFE/${safe_name}/g" | \
                sed "s/INSTANCE_TYPE/${instance}/g" | \
                sed "s/RUN_NUMBER/${RUN}/g" | \
                sed "s|kubernetes.io/arch: ARCH|kubernetes.io/arch: ${arch}|g" | \
                kubectl apply -f -

            # 완료 대기
            kubectl wait --for=condition=complete job/$job_name -n benchmark --timeout=300s

            # 로그 수집
            pod=$(kubectl get pods -n benchmark -l job-name=$job_name --no-headers -o custom-columns=":metadata.name" | head -1)
            kubectl logs -n benchmark "$pod" > "results/springboot/$instance/wrk${RUN}.log"

            # Job 정리 (다음 run을 위해)
            kubectl delete job $job_name -n benchmark
        done

        echo "[$instance] 완료"
    ) &
done

# 모든 백그라운드 프로세스 대기
wait
echo "모든 wrk 벤치마크 완료"
```

**Step 3: 서버 정리**
```bash
kubectl delete deployment -n benchmark -l app=springboot-server
kubectl delete service -n benchmark -l app=springboot-server
```

### 3. 병렬 실행 전략 요약

| 테스트 | 병렬화 수준 | 동시 실행 수 |
|--------|-------------|--------------|
| Coldstart | 완전 병렬 | 255개 (51 × 5) |
| wrk | 인스턴스 간 병렬 | 51개 (각 인스턴스 내 5회 순차) |

### 4. 모니터링
```bash
# Job 진행 상황
watch -n 10 'echo "=== Coldstart ==="; kubectl get jobs -n benchmark -l benchmark=springboot-coldstart --no-headers | grep -c "1/1"; echo "=== wrk ==="; kubectl get jobs -n benchmark -l benchmark=springboot-wrk --no-headers | grep -c "1/1"'

# Pod 상태
kubectl get pods -n benchmark -l benchmark --sort-by=.status.startTime | tail -20
```

## 핵심 설계 원칙

### JVM Heap 60% 설정
인스턴스 타입별 메모리 차이(C=8GB, M=16GB, R=32GB)를 반영하기 위해 가용 메모리의 60%를 JVM 힙으로 설정:

**Elasticsearch:**
```bash
TOTAL_MEM_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
HEAP_MB=$((TOTAL_MEM_KB * 60 / 100 / 1024))
ES_JAVA_OPTS="-Xms${HEAP_MB}m -Xmx${HEAP_MB}m"
```

**SpringBoot:**
```yaml
env:
  - name: JAVA_OPTS
    value: "-XX:InitialRAMPercentage=50.0 -XX:MaxRAMPercentage=60.0 -XX:+UseG1GC -XX:MaxGCPauseMillis=100 -XX:-TieredCompilation -XX:ReservedCodeCacheSize=64M -XX:InitialCodeCacheSize=64M"
```

### JVM TieredCompilation OFF (필수)
SpringBoot 벤치마크에서 **`-XX:-TieredCompilation`을 반드시 적용**해야 합니다.

**적용 플래그:**
```
-XX:-TieredCompilation          # C1 JIT 건너뛰고 C2만 사용
-XX:ReservedCodeCacheSize=64M   # C2 전용 코드 캐시 크기 최적화
-XX:InitialCodeCacheSize=64M    # 초기 코드 캐시 할당
```

**이유:**
- 기본 JVM은 C1(빠른 컴파일) → C2(최적화 컴파일) 2단계 TieredCompilation 사용
- C2 컴파일러가 생성하는 네이티브 코드 품질이 아키텍처(ARM/x86)에 따라 다름
- TieredCompilation OFF로 C2만 사용하면 아키텍처별 최적 네이티브 코드를 생성하여 **공정한 비교** 가능
- wrk 벤치마크는 30초 warm-up 후 측정하므로 C2 워밍업 지연이 결과에 영향 없음

**검증 결과 (c8g vs c8i, 100 connections 평균):**
| 설정 | c8g (Graviton4) | c8i (Intel 8th) | Graviton vs Intel |
|------|----------------|----------------|-------------------|
| TieredCompilation ON (기본) | 66,933 req/s | 81,303 req/s | -17.6% |
| TieredCompilation OFF (적용) | 72,867 req/s | 75,708 req/s | -3.7% |

**⚠️ 주의: 이 플래그 없이 측정하면 JIT 컴파일 전략 차이가 인스턴스 성능 차이로 잘못 해석될 수 있음.**

### 노드 격리 (Anti-Affinity)
모든 벤치마크 Pod는 `benchmark` 레이블이 있는 다른 Pod와 같은 노드에 스케줄링되지 않음:
```yaml
affinity:
  podAntiAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      - labelSelector:
          matchExpressions:
            - key: benchmark
              operator: Exists
        topologyKey: "kubernetes.io/hostname"
```

### SpringBoot wrk Zone Affinity
SpringBoot wrk 벤치마크는 서버와 같은 Zone에 배치 + 다른 벤치마크와 노드 분리:
```yaml
affinity:
  podAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      - labelSelector:
          matchLabels:
            app: springboot-server
            instance-type: "${INSTANCE_TYPE}"
        topologyKey: "topology.kubernetes.io/zone"
  podAntiAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      - labelSelector:
          matchExpressions:
            - key: benchmark
              operator: Exists
        topologyKey: "kubernetes.io/hostname"
```
- **podAffinity**: wrk 클라이언트가 SpringBoot 서버와 같은 Zone에 스케줄링
- **podAntiAffinity**: 다른 벤치마크 Pod와 같은 노드에 스케줄링 방지

## 벤치마크 실행 방법

### 51개 인스턴스 병렬 실행
모든 인스턴스를 동시에 실행하여 벤치마크 시간 단축:

```bash
# 51개 전체 병렬 실행 예시
for instance in $INTEL_INSTANCES; do
    safe_name=$(echo "$instance" | tr '.' '-')
    sed -e "s/INSTANCE_SAFE/${safe_name}/g" \
        -e "s/INSTANCE_TYPE/${instance}/g" \
        -e "s|kubernetes.io/arch: ARCH|kubernetes.io/arch: amd64|g" \
        benchmarks/elasticsearch/elasticsearch-coldstart.yaml | kubectl apply -f -
done
```

### 1분 주기 모니터링
벤치마크 실행 중 문제 감지를 위해 1분마다 상태 확인:

```bash
while true; do
    echo "[$(date '+%H:%M:%S')] Pod Status:"
    kubectl get pods -n benchmark --no-headers | grep -E "Running|Pending|Error" | head -10

    echo "[$(date '+%H:%M:%S')] Job Status:"
    kubectl get jobs -n benchmark --no-headers | grep -v "1/1" | head -10

    sleep 60
done
```

### 결과 저장 구조
로그는 인스턴스별 폴더에 저장:
```
results/elasticsearch/<instance>/run1.log ~ run5.log
results/springboot/<instance>/cold_start1.log ~ cold_start5.log
results/springboot/<instance>/wrk1.log ~ wrk5.log
```

### 단일 인스턴스 Job 생성
```bash
# Intel (amd64)
INSTANCE="c8i.xlarge"
SAFE_NAME=$(echo $INSTANCE | tr '.' '-')
sed -e "s/\${INSTANCE_TYPE}/${INSTANCE}/g" \
    benchmarks/system/sysbench-cpu.yaml | kubectl apply -f -

# Graviton (arm64)
INSTANCE="c8g.xlarge"
SAFE_NAME=$(echo $INSTANCE | tr '.' '-')
sed -e "s/\${INSTANCE_TYPE}/${INSTANCE}/g" \
    benchmarks/system/sysbench-cpu.yaml | kubectl apply -f -

# Elasticsearch/Spring Boot (ARCH 변수 필요)
INSTANCE="c8i.xlarge"
SAFE_NAME=$(echo $INSTANCE | tr '.' '-')
sed -e "s/INSTANCE_SAFE/${SAFE_NAME}/g" \
    -e "s/INSTANCE_TYPE/${INSTANCE}/g" \
    -e "s/ARCH/amd64/g" \
    benchmarks/elasticsearch/elasticsearch-coldstart.yaml | kubectl apply -f -
```

### 로그 수집
```bash
# 단일 Pod
POD=$(kubectl get pods -n benchmark -l job-name=sysbench-cpu-c8i-xlarge --no-headers -o custom-columns=":metadata.name" | head -1)
kubectl logs -n benchmark $POD > results/sysbench/c8i.xlarge.log
```

## Key Files

```
/home/ec2-user/benchmark/
├── CLAUDE.md                           # 이 파일
├── config/
│   └── instances-4vcpu.txt             # xlarge 인스턴스 목록 (51개)
├── benchmarks/
│   ├── system/
│   │   ├── sysbench-cpu.yaml           # CPU 벤치마크
│   │   ├── sysbench-memory.yaml        # 메모리 벤치마크
│   │   ├── stress-ng.yaml              # 종합 벤치마크
│   │   ├── fio-disk.yaml               # 디스크 I/O
│   │   ├── iperf3-network.yaml         # 네트워크
│   │   ├── geekbench.yaml              # Geekbench 6
│   │   └── passmark.yaml               # Passmark
│   ├── redis/
│   │   ├── redis-server.yaml           # Redis 서버
│   │   ├── redis-benchmark.yaml        # redis-benchmark (Graviton)
│   │   └── memtier-benchmark.yaml      # memtier (Intel/AMD)
│   ├── nginx/
│   │   ├── nginx-server.yaml           # Nginx 서버
│   │   ├── nginx-benchmark.yaml        # wrk
│   │   └── wrk2-benchmark.yaml         # wrk2 (CO 보정)
│   ├── springboot/
│   │   ├── springboot-server.yaml      # Spring Boot 서버 (Deployment)
│   │   ├── springboot-benchmark.yaml   # wrk HTTP throughput 벤치마크
│   │   └── springboot-coldstart.yaml   # 앱 전체 Cold Start 시간 측정
│   └── elasticsearch/
│       └── elasticsearch-coldstart.yaml # ES Cold Start
├── karpenter/
│   └── nodepool-4vcpu.yaml             # Karpenter NodePool (xlarge)
└── results/                            # 결과 저장 (새로 수집)
```

## 인스턴스 목록 (xlarge, 4 vCPU)

### 서울 리전 (ap-northeast-2) 사용 가능 51개
```
Intel 5th: c5, c5a, c5d, c5n, m5, m5a, m5ad, m5d, m5zn, r5, r5a, r5ad, r5b, r5d, r5dn, r5n
Intel 6th: c6i, c6id, c6in, m6i, m6id, m6idn, m6in, r6i, r6id
Intel 7th: c7i, c7i-flex, m7i, m7i-flex, r7i
Intel 8th: c8i, c8i-flex, m8i, r8i, r8i-flex
Graviton2: c6g, c6gd, c6gn, m6g, m6gd, r6g, r6gd
Graviton3: c7g, c7gd, m7g, m7gd, r7g, r7gd
Graviton4: c8g, m8g, r8g
```

## 메트릭 정의

| 메트릭 | 단위 | 방향 |
|--------|------|------|
| Multi-thread events/sec | events/sec | ⬆️ higher is better |
| Single-thread events/sec | events/sec | ⬆️ higher is better |
| Redis SET ops/sec | ops/sec | ⬆️ higher is better |
| Nginx Requests/sec | req/sec | ⬆️ higher is better |
| Latency | ms | ⬇️ lower is better |
| Cold Start | ms | ⬇️ lower is better |

## 배포 전 체크리스트

### 1. Anti-affinity 설정 확인
```bash
# 모든 템플릿에 podAntiAffinity가 있고 operator: Exists인지 확인
for f in benchmarks/*/*.yaml; do
  echo "=== $(basename $f) ==="
  grep -A8 "podAntiAffinity:" "$f" | head -10 || echo "NO ANTI-AFFINITY!"
done
```

### 2. 인스턴스 목록 51개 확인
```bash
# config 파일 확인
grep -v "^#" config/instances-4vcpu.txt | grep -v "^$" | wc -l
# 예상: 51
```

### 3. NodePool 인스턴스 51개 확인
```bash
# NodePool YAML 확인
grep -E "^\s+- [cmr][5-8]" karpenter/nodepool-4vcpu.yaml | wc -l
# 예상: 51
```

### 4. Docker Hub → ECR 변경 확인
```bash
# Docker Hub 직접 사용하는 이미지가 없는지 확인
grep -rn "image:" benchmarks/ | grep -v "ecr\|public.ecr" | grep -v "#"
# 예상: 출력 없음 (모두 ECR 사용)
```

### 5. Multi-arch 이미지 확인 (arm64 & amd64)
```bash
# 이전 결과에서 Graviton 실행 성공 여부로 확인
ls results-backup-2xlarge/all/ | grep -E "c[678]g|m[678]g|r[678]g"
# Graviton 로그가 있으면 multi-arch 지원 확인됨
```

### 6. NodePool CPU Limit 확인
```bash
# 병렬 실행을 위한 충분한 limit 확인
grep -A1 "limits:" karpenter/nodepool-4vcpu.yaml | grep cpu
# 예상: cpu: 160 (40개 노드 동시 실행)
```

## 중요: 결과 수집 타이밍

### Pod 로그 수집 시점 (매우 중요!)
**Job 완료 후 즉시 로그를 수집해야 함.** `ttlSecondsAfterFinished` 설정에 따라 완료된 Pod가 자동 삭제되므로 로그 손실 위험이 있음.

```yaml
# 템플릿의 TTL 설정 (현재 2시간)
spec:
  ttlSecondsAfterFinished: 7200  # 2시간 후 자동 삭제
```

### 권장 수집 방법
```bash
# Job 완료 대기 및 즉시 수집 (30초 주기 모니터링)
while true; do
    succeeded=$(kubectl get jobs -n benchmark -l benchmark=passmark --no-headers | grep "1/1" | wc -l)
    total=$(kubectl get jobs -n benchmark -l benchmark=passmark --no-headers | wc -l)

    echo "[$(date '+%H:%M:%S')] Progress: $succeeded/$total completed"

    if [ "$succeeded" -eq "$total" ] && [ "$total" -gt 0 ]; then
        echo "All jobs completed! Collecting logs..."
        # 즉시 로그 수집 실행
        break
    fi
    sleep 30
done

# 로그 수집
for instance in $ALL_INSTANCES; do
    safe_name=$(echo "$instance" | tr '.' '-')
    job_name="passmark-${safe_name}"
    pod_name=$(kubectl get pods -n benchmark -l job-name=$job_name --no-headers -o custom-columns=":metadata.name" | head -1)

    if [ -n "$pod_name" ]; then
        mkdir -p "results/passmark/$instance"
        kubectl logs -n benchmark "$pod_name" > "results/passmark/$instance/run1.log"
    fi
done
```

### 주의사항
- **절대 Job 완료 후 방치하지 말 것** - TTL 만료 시 Pod 삭제되어 로그 손실
- 긴 벤치마크(Geekbench 등)는 별도 터미널에서 모니터링 스크립트 실행 권장
- 백그라운드 에이전트로 수집 자동화 가능: `run_in_background: true`

## YAML 템플릿 Placeholder 규칙 (매우 중요!)

각 템플릿에서 사용하는 placeholder와 sed 치환 패턴:

### Placeholder 정의
| Placeholder | 설명 | 예시 값 |
|------------|------|--------|
| `INSTANCE_SAFE` | 인스턴스 타입 (. → -) | `c8i-xlarge` |
| `${INSTANCE_TYPE}` | 인스턴스 타입 원본 | `c8i.xlarge` |
| `BATCH_ID`, `NODE_POOL`, `TAINT_KEY`, `RESOURCE_SPEC` | render 실행 ID, 풀, 허용 테인트, GPU 요청 | b20261220, render-l4, render-l4, nvidia.com/gpu=1 |
| `JOB_NAME` | Job 이름 전체 | `redis-benchmark-c8i-xlarge` |
| `ARCH` | 아키텍처 | `amd64` 또는 `arm64` |

### 올바른 sed 치환 (chained pipes 사용!)
```bash
# 여러 sed를 pipe로 연결해야 안정적으로 동작
instance="c8i.xlarge"
safe_name=$(echo "$instance" | tr '.' '-')

cat template.yaml | \
    sed "s/JOB_NAME/redis-benchmark-${safe_name}/g" | \
    sed "s/INSTANCE_SAFE/${safe_name}/g" | \
    sed "s/\${INSTANCE_TYPE}/${instance}/g" | \
    kubectl apply -f -
```

### 잘못된 sed 치환 (사용 금지!)
```bash
# 이 방식은 bash 환경에 따라 변수 확장이 실패할 수 있음
sed -e "s/JOB_NAME/job-${safe_name}/g" \
    -e "s/INSTANCE_SAFE/${safe_name}/g" \
    -e "s|\${INSTANCE_TYPE}|${instance}|g" \
    template.yaml | kubectl apply -f -
```

### 템플릿별 필요한 Placeholder
| 템플릿 | JOB_NAME | INSTANCE_SAFE | ${INSTANCE_TYPE} | ARCH |
|--------|----------|---------------|------------------|------|
| redis-server.yaml | ❌ | ✅ | ✅ | ❌ |
| redis-benchmark.yaml | ✅ | ✅ | ✅ | ❌ |
| springboot-server.yaml | ❌ | ✅ | ✅ | ❌ |
| springboot-benchmark.yaml | ❌ | ✅ | ✅ | ❌ |
| elasticsearch-coldstart.yaml | ❌ | ✅ | ✅ | ✅ |
| clickhouse-clickbench.yaml | ❌ | ✅ | ✅ | ✅ |
| kafka-server.yaml | ❌ | ✅ | ✅ | ✅ |
| kafka-benchmark.yaml | ❌ | ✅ | ✅ | ❌ (클라이언트는 benchmark-client 노드에서 amd64 고정) |

> clickhouse-clickbench.yaml 은 추가로 `RUN_NUMBER`(세트 번호)와 `CLICKHOUSE_VERSION`(=`24.8.14.39`) placeholder를 사용한다.
> kafka-server.yaml/kafka-benchmark.yaml 은 추가로 `RUN_NUMBER`(kafka-benchmark만)와 `KAFKA_VERSION`(=`3.9.1`) placeholder를 사용한다.

## 결과 저장 구조

### 다중 실행 벤치마크 (5회 반복)
```
results/nginx/<instance>/run1.log ~ run5.log
results/redis/<instance>/run1.log ~ run5.log
results/elasticsearch/<instance>/run1.log ~ run5.log
results/springboot/<instance>/cold_start1.log ~ cold_start5.log
results/springboot/<instance>/wrk1.log ~ wrk5.log
```

### 단일 실행 벤치마크
```
results/sysbench/<instance>.log
results/iperf3/<instance>.log
```

## 알려진 이슈

1. **memtier_benchmark**: x86 전용 → Graviton에서 redis-benchmark 사용
2. **Docker Hub Rate Limit**: ECR pull-through cache 사용
3. **Pod 로그 손실**: TTL 이전에 수집 필요 (위 섹션 참조)
4. **Geekbench --no-upload**: Pro 버전 전용 옵션, Free 버전에서는 결과가 자동 업로드됨
5. **Passmark arm64**: Graviton용 별도 바이너리 필요 (`pt_linux_arm64`)
6. **Nginx r8i 결과 이상**: run3, run5에서 성능 저하 - 재테스트 필요
7. **sed 변수 확장 문제**: 여러 -e 옵션 대신 chained pipes 사용 권장

## 벤치마크 상세 설명

### System 벤치마크 (CPU/Memory)

#### sysbench CPU
- **목적**: CPU 연산 성능 측정 (정수/부동소수점)
- **템플릿**: `benchmarks/system/sysbench-cpu.yaml`
- **메트릭**: events/sec (높을수록 좋음)
- **테스트 종류**:
  - Multi-thread (4 threads): 인스턴스 전체 CPU 성능
  - Single-thread: 단일 코어 성능
- **이미지**: `severalnines/sysbench:latest` (ECR pull-through)
- **특징**: 가장 기본적인 CPU 벤치마크, 인스턴스 간 비교에 적합

#### sysbench Memory
- **목적**: 메모리 대역폭/지연시간 측정
- **템플릿**: `benchmarks/system/sysbench-memory.yaml`
- **메트릭**: MiB/sec, operations/sec
- **이미지**: `severalnines/sysbench:latest`

#### iperf3 Network
- **목적**: 네트워크 대역폭 측정
- **템플릿**: `benchmarks/system/iperf3-network.yaml`
- **메트릭**: Gbits/sec
- **구성**: 서버 Pod + 클라이언트 Pod (같은 AZ 내 통신)

### Elasticsearch 벤치마크

#### ES Coldstart
- **목적**: Elasticsearch 노드 시작 시간 측정
- **템플릿**: `benchmarks/elasticsearch/elasticsearch-coldstart.yaml`
- **메트릭**: 시작 시간 (초) - 낮을수록 좋음
- **이미지**: `180294183052.dkr.ecr.ap-northeast-2.amazonaws.com/benchmark/elasticsearch:8.11.1`
- **JVM 설정**: 가용 메모리의 60%를 힙으로 설정
- **측정 방식**: "started" 로그 메시지 출력까지의 시간
- **특징**:
  - C/M/R 패밀리 간 메모리 차이 (8GB/16GB/32GB)로 인한 성능 차이 확인
  - 노드 재시작, 스케일 아웃 시나리오에 중요

### Redis / Valkey 벤치마크 (2026-07 재측정 — 원격 client→server 토폴로지, AZ 고정)

**⚠️ 2026-01(memtier, localhost 방식) 데이터는 폐기됨.** 사용자가 "Valkey가 Redis보다 느리고 Graviton이
Intel보다 느리다"는 대시보드 결과(실제 통설과 반대)를 지적해 재조사한 결과, 두 단계의 방법론 결함이
연쇄로 확인되어 전면 재측정했다.

1. **1차 결함 — Test5(1M, `--csv` 단발) CSV duration이 0.25초 단위로만 반올림**: 1M 요청이
   4~16초에 끝나는 짧은 테스트라 반올림 오차가 RPS에 수% 반영돼, 서로 다른 54개 인스턴스끼리
   완전히 같은 값으로 겹치는 양자화 노이즈가 실측 확인됨(unique 값 30개뿐). → headline 지표를
   Test1/2(SET/GET 지속 처리량, 진행률 로그의 마지막 "overall:" 값, 수천 회 샘플 누적평균이라
   노이즈 무시 가능)로 교체.
2. **2차 결함 — localhost 토폴로지(server+client 같은 파드, 4 vCPU 공유)가 io-threads 효과를
   왜곡**: "no io-threads"는 정확히 4 스레드(1 server + 3 client)로 4 vCPU와 일치하지만
   "io-threads 4"는 8 스레드(1 + 4 + 3)로 오버서브스크립션 → CPU 경합만 유발해 Valkey
   io-threads가 -26% 역효과로 나타남. → server를 대상 인스턴스에 단독 배포, client를 별도
   고네트워크 인스턴스(`benchmark-client` 노드풀, c6in.2xlarge)에서 실행하는 원격 토폴로지로
   전환(redis 8.4→8.8, valkey 8.1.8→9.1로 버전도 갱신). io-threads가 실제 네트워크 I/O를
   병렬화할 대상을 얻어 +22~30% 정상 효과로 반전됨.
3. **3차 결함(발견했으나 일반화되지 않음) — AZ(zone) 배치가 개별 인스턴스 latency를 좌우하는 것처럼
   보였음**: 원격 토폴로지 1차 재측정(zone 랜덤 배치)에서 c8g.xlarge가 Graviton4 동료(m8g/r8g)나
   c8i-flex.xlarge보다 느리게 나와 "Graviton4가 유독 느리다"는 가설이 섰으나, 5개 인스턴스만
   AZ를 `ap-northeast-2a`로 고정해 재측정하니 순위가 또 바뀜(zone 고정 자체가 원인이 아니라
   해당 5개 샘플의 우연한 상관이었음). **54개 전체를 AZ 고정 재측정한 결과, 전체 latency 분산은
   zone 고정 전후로 거의 동일했다(stdev 0.235 vs 0.238ms)** — zone은 소수 샘플에서만 우연히
   상관관계처럼 보였을 뿐, 54개 전체로는 인스턴스 성능 차이를 설명하지 못함. 다만
   **c8i-flex.xlarge가 Graviton4(c8g/m8g/r8g)보다 SET 처리량이 높다는 결과 자체는 AZ 고정
   전후 모두 재현**되어 진짜 신호로 확인됨(zone 아티팩트 아님).

**최종 방법론(4개 변형 × 54개 × 5회 반복, 총 1080개 로그)**:
- **템플릿**: `benchmarks/redis/redis-server-remote.yaml` + `redis-benchmark-remote.yaml`(no
  io-threads), `benchmarks/redis-io4/redis-io4-server-remote.yaml`(io-threads 4),
  `benchmarks/valkey/valkey-server-remote.yaml` + `valkey-benchmark-remote.yaml`,
  `benchmarks/valkey-io4/valkey-io4-server-remote.yaml`
- **AZ 고정**: 서버 `nodeSelector`에 `topology.kubernetes.io/zone: ${AZ}` 고정(클라이언트는
  기존 podAffinity로 서버 zone을 따라가므로 자동으로 같은 zone). 54개 중
  `c7i-flex.xlarge`만 `ap-northeast-2a`에 인스턴스 오퍼링이 없어 `ap-northeast-2b`로 개별
  오버라이드(`scripts/generate-cache-remote-benchmark.sh`의 `az_for()` 함수, 나머지 53개는
  전부 `2a`)
- **워크로드**: SET/GET 각 2000만 건(200 connections, no pipeline — 파이프라이닝을 쓰면 여러
  요청이 한 syscall에 배치돼 io-threads가 병렬화할 네트워크 I/O가 사라지므로 반드시 미사용),
  1M 건 `--csv` latency test(Test5/6)
- **이미지**: `benchmark/redis:8.8-alpine`, `benchmark/valkey:9.1-alpine`(Docker Hub에서
  `docker buildx imagetools create`로 ECR에 매니페스트 복사, 재빌드 없음)
- **실행**: `scripts/generate-cache-remote-benchmark.sh <name> <server-template> <client-template>
  <app-label> [runs] [az]` — 인스턴스별 서버 배포→ready 대기→client Job N회 순차→서버 정리,
  인스턴스 간 완전 병렬. `results/<name>-remote/<instance>/run<N>.log`
- **파서**: `scripts/dashboard/parsers/redis.py`/`redis_io4.py`/`valkey.py`/`valkey_io4.py`가
  각각 `results/redis-remote`/`redis-io4-remote`/`valkey-remote`/`valkey-io4-remote`를 가리킴
  (localhost 시절 원시 로그는 `results/redis-old-8.4`, `results/valkey-old-8.1.8`에 보관 —
  파서는 더 이상 참조하지 않음. `results/redis-io4`, `results/valkey-io4`는 io-threads
  오해석 문제를 처음 발견한 localhost 원시 데이터로, 재현 시 참고용 보관)
- **⚠️ 재현 시 주의 — 클러스터 부하로 인한 산발적 타임아웃**: 54개 인스턴스를 동시에 재측정할
  때 몇 개(보통 5세대 AMD나 특정 Graviton3)가 `JOB_TIMEOUT`(2400s) 안에 못 끝나거나 서버
  기동 자체가 실패하는 경우가 매 배치마다 1~5개꼴로 발생(client nodepool 순간 용량 부족
  추정). 스크립트가 이미 완료된 run은 스킵하므로 실패한 인스턴스만 골라 동일 커맨드로
  재실행하면 됨(멱등).

**최종 결과(5회 반복 평균, AZ 고정)**:
- **c8i-flex.xlarge가 Graviton4 계열(c8g/m8g/r8g, 서로 3% 이내로 수렴)보다 SET 처리량이
  8~9% 높음** — legacy(2026-01, localhost) 데이터에서는 반대였던 순위가 방법론 교정 후
  뒤집힘. Redis와 Valkey 코어 성능(둘 다 io-threads 없음) 차이는 거의 사라짐(수% 이내).
- **네트워크 jitter 이상 현상(iperf3 교차 참조, `site/data/iperf3.json`)**: 세대별 jitter
  평균이 5→6→7세대는 정상적으로 감소(0.022→0.012→0.006ms)하다가 8세대에서 재상승(0.017ms).
  8세대 내부에서도 C/M/R 패밀리별로 들쭉날쭉해(r8i.xlarge가 8세대 중 최저인 0.006ms인 반면
  c8i.xlarge/m8i.xlarge는 0.019~0.021ms) "flex 계열이 유리하다" 같은 단순 설명은 성립하지
  않음. Redis latency 재측정에서 AZ 고정 전후로 5개 샘플 순위가 계속 흔들렸던 것과 결이
  같아 노드별 개별 변동(noisy neighbor 등)에 가까운 것으로 추정 — 근본 원인 미확정.

#### Redis Server + Benchmark (2026-01, 폐기됨 — 참고용)
- **템플릿**:
  - `benchmarks/redis/redis-server.yaml`: Redis 서버
  - `benchmarks/redis/redis-benchmark.yaml`: 벤치마크 클라이언트 (Graviton)
  - `benchmarks/redis/memtier-benchmark.yaml`: 벤치마크 클라이언트 (Intel/AMD)
- **메트릭**: ops/sec (SET/GET operations per second)
- **이미지**: `redis:7-alpine` (ECR pull-through)
- **구성**:
  1. Redis 서버 배포 (각 인스턴스에 1개)
  2. 벤치마크 클라이언트 실행 (같은 노드에 배치)
- **특징**:
  - Intel/AMD: memtier_benchmark 사용 (더 정밀한 latency 측정)
  - Graviton: redis-benchmark 사용 (memtier는 x86 전용)
  - 메모리 대역폭 + CPU 성능이 결합된 실제 워크로드

### Nginx 벤치마크

#### Nginx Server + wrk
- **목적**: HTTP 서버 처리량 및 지연시간 측정
- **템플릿**:
  - `benchmarks/nginx/nginx-server.yaml`: Nginx 서버
  - `benchmarks/nginx/nginx-benchmark.yaml`: wrk 클라이언트
- **메트릭**:
  - Requests/sec (처리량)
  - Latency (avg, p99)
- **이미지**: `nginx:alpine` (ECR pull-through)
- **wrk 설정**: `-t4 -c100 -d30s` (4 threads, 100 connections, 30초)
- **구성**:
  1. Nginx 서버 배포 (각 인스턴스에 1개)
  2. wrk 클라이언트 실행 (같은 Zone, 다른 노드에 배치)
- **특징**:
  - 실제 웹 서버 워크로드 시뮬레이션
  - Zone Affinity로 네트워크 지연 최소화
  - podAntiAffinity로 서버/클라이언트 노드 분리

### SpringBoot 벤치마크

#### SpringBoot Coldstart (PetClinic)
- **목적**: Java/Spring Boot 애플리케이션 시작 시간 측정
- **템플릿**: `benchmarks/springboot/springboot-coldstart.yaml`
- **메트릭**: 시작 시간 (초) - 낮을수록 좋음
- **이미지**: `180294183052.dkr.ecr.ap-northeast-2.amazonaws.com/benchmark/springboot-petclinic:latest`
- **JVM 설정**: `-XX:InitialRAMPercentage=50.0 -XX:MaxRAMPercentage=60.0 -XX:+UseG1GC`
- **측정 방식**: "Started.*Application" 로그 메시지까지의 시간 파싱
- **특징**:
  - PetClinic 앱 사용 (실제 규모의 Spring 애플리케이션)
  - 5-8초 시작 시간으로 인스턴스 간 차이가 명확
  - JVM warm-up, class loading, Spring context 초기화 포함

#### SpringBoot wrk (Simple App)
- **목적**: Spring Boot REST API 처리량 측정
- **템플릿**:
  - `benchmarks/springboot/springboot-server.yaml`: 서버 (Deployment)
  - `benchmarks/springboot/springboot-benchmark.yaml`: wrk 클라이언트
- **메트릭**: Requests/sec, Latency
- **이미지**: `180294183052.dkr.ecr.ap-northeast-2.amazonaws.com/benchmark/springboot-simple:latest`
- **특징**:
  - 간단한 REST API로 throughput 측정에 집중
  - JVM이 warmed-up된 상태에서 테스트
  - Zone Affinity로 네트워크 지연 최소화

### ClickHouse 벤치마크

#### ClickHouse ClickBench
- **목적**: OLAP 컬럼형 DB의 대용량 스캔·집계 쿼리 성능 측정 (기존 벤치마크와 다른 분석 워크로드)
- **워크로드**: ClickHouse 공식 **ClickBench** 43쿼리 + INSERT(1천만 행) + self-JOIN
- **템플릿**:
  - `benchmarks/clickhouse/clickhouse-storageclass.yaml`: SC `gp3-clickhouse`(16000 IOPS/1000MB/s) + VolumeSnapshotClass (둘 다 클러스터에 이미 존재, 멱등 apply)
  - `benchmarks/clickhouse/clickhouse-snapshot.yaml`: 정적 VolumeSnapshot `clickhouse-hits-024`(→ snap-024). 기존 `clickhouse-hits-snap`과 이름이 달라 live apply 안전(Retain). generate 스크립트가 실행 전 자동 apply
  - `benchmarks/clickhouse/clickhouse-clickbench.yaml`: Job + PVC(스냅샷 복구)
  - `benchmarks/clickhouse/queries/{queries,insert,join}.sql`
- **데이터**: EBS 스냅샷 **snap-024c86faa00cd0448**에서 PVC 복구 (적재 단계 생략).
  ClickHouse **24.8.14.39**, `default.hits` (MergeTree), **99,997,497행 / 13.44GiB / 105컬럼**.
- **이미지**: `clickhouse/clickhouse-server:24.8.14.39` (multi-arch — Intel/Graviton 동일 스냅샷)
- **측정 방식**: 단일 컨테이너에서 server 백그라운드 기동 → 쿼리 개별 실행(per-query cold/hot 타이밍) →
  INSERT → self-JOIN → 정상 종료. 5세트 = 5 Job 실행, 각 setN.log.
- **실행/리포트**:
  - `scripts/generate-clickhouse-benchmark.sh` (ConfigMap 생성 + 배치 12개 병렬 + 수집)
  - `scripts/generate-clickhouse-report.py` (setN.log 파싱 → `report-charts.html` 데이터 주입)
  - 검증: `bash tests/clickhouse/validate.sh`
- **⚠️ 공정성 주의 (EBS 교란)**: 모든 인스턴스가 동일 gp3 스펙을 쓰지만 실제 처리량은 **per-instance EBS
  대역폭 상한**에 종속되고, 13.44GiB는 8GB(C패밀리) page cache에 안 들어가 hot 쿼리도 EBS를 읽는다.
  → hot 지연은 "memory ≥ dataset"(R패밀리 등) 인스턴스에서만 순수 page-cache-bound. Pod에 **고정 메모리
  limit 미설정**(C/M/R 메모리 차이를 비교 변수로 보존). 자세한 내용은 `docs/superpowers/specs/2026-06-25-clickhouse-clickbench-design.md` §5.

#### Kafka
- **목적**: 이벤트 스트리밍 플랫폼의 producer/consumer 처리량·지연 측정 (기존 벤치마크와 다른 네트워크 중심 워크로드)
- **워크로드**: `kafka-producer-perf-test` → `kafka-consumer-perf-test`, 레코드 500만건 × 1KB(~4.77GiB/회),
  `acks=all linger.ms=10 batch.size=131072`
- **토폴로지**: 브로커(KRaft 단일 노드, combined broker+controller)는 대상 인스턴스에 Deployment로 배포,
  perf 클라이언트는 **별도 `benchmark-client` 노드풀(c6in.2xlarge, amd64 고정)**에서 podAffinity로 같은 AZ에 배치
  (redis/nginx의 서버-클라이언트 분리 패턴과 동일)
- **템플릿**:
  - `benchmarks/kafka/kafka-server.yaml`: PVC(gp3-clickhouse, 100Gi, 빈 볼륨) + Deployment(`strategy: Recreate`
    필수 — RWO PVC 단일 replica는 기본 RollingUpdate 시 신규 pod가 볼륨을 못 붙잡아 데드락) + Service
  - `benchmarks/kafka/kafka-benchmark.yaml`: 클라이언트 Job (produce→consume→토픽 정리)
- **이미지**: Docker Hub `apache/kafka:3.9.1` 직접 참조 (multi-arch amd64/arm64 — ClickHouse와 동일하게
  ECR pull-through 없이 Docker Hub 직접 pull. `docker-hub/` ECR pull-through prefix는 Docker Hub 인증
  자격증명이 있어야 생성 가능해 이 환경에는 실제로 존재하지 않음 — CLAUDE.md의 과거 서술과 달리 라이브로 확인됨)
- **바이너리 경로 주의**: 이미지 `PATH`에 `/opt/kafka/bin`이 없음 — `kafka-*.sh` 호출 전 반드시
  `export PATH="/opt/kafka/bin:${PATH}"` 필요(스크립트에 이미 반영)
- **힙**: 브로커 힙 = RAM의 **25%**(RAM-relative), 나머지는 OS page cache에 위임 — Kafka는 힙보다
  page cache 적중률이 처리량을 좌우하므로 절대 바이트가 아닌 비율로 설정. Pod에 memory limit 미설정
- **KRaft 기동 시 주의(재현 시 참고)**: `KAFKA_LOG_DIRS`를 PVC **루트에 직접** 잡으면 신규 ext4 볼륨의
  `lost+found` 디렉터리를 Kafka가 "topic-partition 형식이 아니다"라며 기동 실패시킨다 → `log.dirs`는
  PVC 루트가 아닌 하위 디렉터리(`/var/lib/kafka/data/logs`)로 잡을 것
- **bootstrap 주소**: 런타임 IP 치환 없이 Service DNS(`kafka-server-INSTANCE_SAFE.benchmark.svc.cluster.local:9092`)
  고정 — iperf3의 ClusterIP placeholder 미치환 버그를 원천 차단하는 설계
- **실행/리포트**:
  - `scripts/generate-kafka-benchmark.sh` (인스턴스별 브로커 1개 배포 → 클라이언트 Job 5회 순차 → 수집 → 정리, 인스턴스 간 완전 병렬)
  - `scripts/generate-kafka-report.py` (runN.log 파싱 → `report-charts.html` 데이터 주입)
  - 검증: `bash tests/kafka/validate.sh`
- **⚠️ 공정성 주의 (네트워크 교란)**: produce/consume 각 ~4.8GB가 네트워크를 지나므로 인스턴스별
  네트워크 baseline/burst 대역폭이 결과에 반영됨(구세대 xlarge는 버스트 크레딧 소진 가능) — **iperf3
  리포트와 교차 참조 권장**. 디스크는 gp3 스펙 통일이나 per-instance EBS 대역폭 상한에는 여전히 종속.
- **~~알려진 이슈 — 베이스라인 일부 인스턴스 고지연~~ → 원인 확정(2026-12-12)**: c7g/c7i/c8i 등 11개(+m5a/m5ad/m6in/m6idn/r5ad)가
  5회 모두 produce 평균지연 70~150ms·~200MB/s로 낮던 것은 인스턴스가 아니라 **브로커 `socket.receive.buffer.bytes` 기본값 102400
  (OS 자동 조정 꺼짐) × 클라이언트↔브로커 호스트 왕복 지연**. 단일 연결 처리량 ≤ 창 ÷ RTT라, 같은 AZ 안에서도 연결 RTT가
  ~0.6ms인 호스트 쌍(~0.2ms 쌍과 두 무리로 갈림)에 배치되면 ~200MB/s에 막히고 producer 버퍼에 쌓여 지연이 폭증한다.
  같은 브로커 호스트에서 4조합 비교(`scripts/kafka-diag-sockside.sh`, 12호스트): 먼 호스트 8대는 브로커만 -1로 바꿔도
  198→286MB/s·136→1.8ms, 클라이언트 버퍼만 바꾸면 그대로. 자세한 경과는 맨 위 "현재 상태 (2026-12-12)".

#### Kafka Phase 2 — 포화(saturation) 시나리오
베이스라인은 싱글 producer/consumer + 무압축이라 CPU-bound가 아니라 단일 커넥션의 네트워크 RTT/배치
처리량에 상한이 걸려 대상 인스턴스 CPU를 다 못 쓰는 것으로 진단됨(위 고지연 이슈와는 별개 현상). 이를
제거하기 위해 8-way 병렬 + 토픽 레벨 압축(uncompressed/lz4/zstd, 5회×3코덱=15 run/인스턴스)을 추가 측정.
- **템플릿**: `benchmarks/kafka/kafka-benchmark-max.yaml` (브로커는 `kafka-server.yaml` 그대로 재사용)
- **압축은 토픽 설정으로 강제**(`kafka-topics.sh --config compression.type=CODEC`), **producer-props에는
  압축 설정 안 함** — producer 압축은 클라이언트(전 인스턴스 공통 c6in.2xlarge) CPU를 쓰므로 측정 목적이
  깨짐. 브로커(대상 인스턴스)가 쓰기 경로에서 재압축해야 대상 인스턴스에 실제 CPU 부하가 실림
- **payload**: `awk`로 JSON 골격 + `srand(42)` 고정시드 준랜덤 data 필드(500줄×1024B) 생성.
  단순 반복 패턴("ABAB..")은 100x+ 로 과압축되어 CPU 부하를 왜곡하므로 반드시 준랜덤 필드 필요
  (gzip 기준 실측 ratio ~1.7x로 현실적인 로그/이벤트 페이로드에 근접)
- **압축률 측정**: `kafka-log-dirs.sh --describe`로 토픽 온디스크 바이트 합산 → ratio = 원본/온디스크
- **실행**: `scripts/generate-kafka-max-benchmark.sh` (결과: `results/kafka-max/<instance>/<codec>-run<N>.log`)
- **1차 시도(gp3 1000MB/s)에서 발견한 문제 → 스토리지 상향 → 재측정**: 최초 측정(gp3-clickhouse,
  1000MB/s)에서 gen6~8 다수 인스턴스가 그 볼륨 캡 근처에 몰려 세대 "역전"(예: r7g 1038.9 > r8g 1010.3)이
  나타남 — AWS `describe-instance-types`로 R패밀리 6~8세대의 실제 EBS-optimized 한도가 **1250MB/s**임을
  확인, 우리가 그보다 낮은 1000MB/s로 스스로 캡을 걸었던 것이 원인이었음. lz4 압축 시 처리량이 오히려
  상승하는 것으로(디스크 부담 감소) EBS가 병목임을 검증.
  - **io2 전환을 시도했으나 계정 쿼터로 실패**: io2 Block Express(최대 4000MiB/s)로 전환해 64,000 IOPS로
    설정했더니, 계정 단위 "IOPS for Provisioned IOPS SSD (io2) volumes" 쿼터가 **리전 전체 100,000**이라
    (`aws service-quotas list-service-quotas --service-code ebs`로 확인) 볼륨 2개만 동시에 떠도 쿼터
    초과 — 54개 완전 병렬 실행이 53/54 스케줄 불가로 전멸. **io2는 이런 계정 단위 IOPS 쿼터가 있어
    대량 병렬 벤치마크에 근본적으로 부적합** — 재현 시 io2로 시도하지 말 것(쿼터 증량 없이는 불가).
  - **최종: gp3 절대 최대(2000MiB/s)로 상향**. gp3는 별도 IOPS 계정 쿼터가 없음(스토리지 TiB 쿼터만
    98TiB로 충분) — StorageClass `gp3-kafka`(`benchmarks/kafka/kafka-storageclass.yaml`, type=gp3,
    iops=16000, throughput=2000)로 재측정, **810/810 로그, 실패 0건**으로 완료.
- **최종 결과(gp3 2000MB/s 기준)**: 포화(uncompressed 8-way) 최고 처리량 c6in.xlarge 1122.6MB/s. **전
  54개 인스턴스 중 2000MB/s 캡의 90%(1800MB/s)에 도달한 인스턴스 0개** — 스토리지 캡이 결과에 더 이상
  영향을 주지 않음을 확인(m6in/m6idn/c6in처럼 자체 한도가 3125MB/s로 더 높은 인스턴스도 실측
  831~1123MB/s에 그쳐 캡과 무관하게 다른 요인이 병목). 세대별 평균: gen5 531 → gen6 865 → gen7 1023 →
  gen8 993MB/s — 이제 순수 하드웨어 차이 반영(gen7이 gen8보다 근소하게 높은 건 EBS 캡이 아닌 실측
  변동/특성). 최대 스케일링 배수 m8i-flex.xlarge 5.48x(베이스라인이 단일 커넥션에 그만큼 인위적으로
  제한돼 있었다는 증거). zstd는 lz4보다 압축률은 높지만(예: c5.xlarge 1.87x) 브로커 CPU 비용이 커
  produce 처리량이 하락하는 트레이드오프 확인.
- **⚠️ 방법론적 캐비어트(Phase 3에서 부분 해결)**: AWS 공식
  [performance-testing-framework-for-apache-kafka](https://github.com/aws-samples/performance-testing-framework-for-apache-kafka)는
  (1) 처리량을 점진적으로 올려 실제 포화점을 찾고, (2) 테스트 전 EC2 네트워크/EBS 버스트 크레딧을
  고갈시켜 sustained 성능을 측정하며, (3) 1시간 단위로 테스트한다. §9(포화)는 run당 수분짜리 짧은
  테스트라 burst 성능을 측정했을 가능성이 있었음 — **이 캐비어트는 아래 Phase 3(램프업)에서 (1)(2)를
  단축 적용해 부분적으로 해결**(1시간 단위는 54개×장시간이라 비용상 적용 안 함).
- **kubectl(){ command kubectl --context mall-apne2-mgmt "$@"; }` 방어 패턴 필수**: 이 환경은 공유
  kubeconfig라 무관한 다른 세션이 current-context를 바꿔놓을 수 있음(실제로 한 번 발생 — 다른 프로젝트의
  Istio mesh 테스트 세션이 context를 변경). 세 kafka 실행 스크립트 모두 `kubectl` 함수를 재정의해
  `--context mall-apne2-mgmt`를 강제하므로 ambient current-context와 무관하게 항상 올바른 클러스터를 향함.

#### Kafka Phase 3 — 램프업 · 포화점 · 지연곡선
§9(포화)는 항상 8-way 최대치로 밀어붙여 "얼마나 세게 밀면 이 정도 나온다"만 보여주고, burst 성능일
가능성도 있었음. AWS 공식 프레임워크의 핵심 방법론(점진 램프업 + 정지조건 + 버스트크레딧 고갈)을
54개 인스턴스 규모에 맞게 축소 적용해 **진짜 포화점과 처리량-지연 곡선**을 추가로 측정(1회 측정).
- **템플릿**: `benchmarks/kafka/kafka-benchmark-ramp.yaml` (브로커는 `kafka-server.yaml` 재사용)
- **흐름**: (1) 90초 무제한 8-way produce로 버스트 크레딧 고갈 → (2) 디스크 회수를 위해 토픽
  재생성 → (3) §9(uncompressed 8-way) 실측치의 20/40/60/80/100/120/140/160%를 8단계로 증가시키며
  각 20초씩 측정, 실제/목표 비율이 **99.5% 미달**하는 첫 단계를 포화점으로 판정하고 조기 종료
- **BASELINE_MB 치환 함정(재현 시 참고)**: 초기 구현에서 sed placeholder 이름을 그대로 bash 변수명/로그
  라벨로 재사용(`BASELINE_MB="BASELINE_MB"`, `echo "BASELINE_MB: ..."`) → sed가 변수명 자체까지
  치환해버려 `1067.86="1067.86"` 같은 문법 오류로 전부 깨짐. 변수명은 `BASE_MB`, 로그 라벨은
  `REF_MB:`로 분리해 해결 — **sed placeholder와 텍스트가 100% 동일한 문자열을 스크립트 다른 곳에
  재사용하지 말 것**(부분 문자열 포함도 위험: `BASELINE_MB_REF` 같은 이름도 여전히 치환됨).
- **⚠️ 디스크 폭증으로 브로커 크래시(재현 시 참고)**: 90초 무제한 고갈이 빠른 인스턴스(~1200MB/s)에서
  90초에 100GB+를 써서 원래 100Gi PVC를 채워 `No space left on device`로 브로커가
  CrashLoopBackOff에 빠짐. 램프 8단계 누적도 최대 ~140GB 가능해 합산 worst-case ≈250GB. PVC를
  **400Gi로 상향**(`kafka-server.yaml`, 세 Phase 공용) + 고갈 후 토픽 재생성으로 디스크 회수해 해결.
- **⚠️ pod 조회 레이스로 거짓 성공 로그(재현 시 참고)**: `kubectl get pods -l job-name=...`가 API
  순간 부하로 빈 값을 반환해도 `[ -n "$pod" ] && kubectl logs ...; log "수집 완료"`처럼 세미콜론으로
  연결돼 있으면 **로그 수집이 실패해도 "수집 완료"가 무조건 찍힘**(54개 중 8개에서 실제 발생, 로그
  파일은 비어있는데 스크립트는 성공으로 기록). 세 kafka 스크립트 모두 `find_pod()`(최대 5회 재시도) +
  `[ -s "$lf" ]`(실제 파일 크기 확인) 조합으로 수정 — 재시도 후에도 못 찾으면 명시적으로 실패 로그.
- **결과**: 54/54 인스턴스가 테스트 범위(baseline의 160%) 안에서 포화점에 도달. 최고 포화점
  c6in.xlarge 1302.2MB/s(§9의 8-way 최대치 1122.6MB/s보다 높음 — 램프가 §9보다 더 정밀하게 진짜
  한계를 찾아낸 것). 최저 c5a.xlarge 379.3MB/s(AMD, 예상대로 최하위).
- **실행/리포트**: `scripts/generate-kafka-ramp-benchmark.sh` (§9 uncompressed 실측치를 100% 기준점으로
  자동 조회), 결과 `results/kafka-ramp/<instance>/run1.log`, 검증 `bash tests/kafka/validate.sh`.

## 통합 대시보드 SPA (`site/`) — 탭 작성 가이드 (2026-07-12, `reports/*.html` 11개 대체)

과거의 벤치마크별 독립 HTML 리포트(`reports/*-report.html`, 벤치마크마다 f-string/JS로 전체
HTML을 새로 찍어내던 방식)는 폐기되었다. 지금은 **단일 SPA**(`site/`)가 hash 라우터로 11개
벤치마크 탭 + 종합(Overview) 탭 총 12개를 서빙한다. 설계 근거는
`docs/superpowers/specs/2026-07-08-unified-dashboard-design.md`(레이아웃/배포/데이터 파이프라인)와
`docs/superpowers/specs/2026-07-09-dashboard-tab-content-design.md`(탭별 콘텐츠 명세·표준 골격·
shared.js 컴포넌트·데이터 스키마)를 참고.

### 구조
```
site/
├── index.html          # 셸(navbar 삽입 지점 + <main id="app-main">)
├── js/app.js           # hash 라우터 — 탭은 최초 방문 시 fetch+import, 이후 DOM 재사용
├── js/shared.js        # 컴포넌트 라이브러리(아래 목록) — 추가 금지 원칙, 여기 있는 것만 재사용
├── js/tabs/<name>.js   # 탭별 render(root, {rows, envelope}) 모듈
├── tabs/<name>.html    # 탭별 정적 파셜(빈 컨테이너만, <script>/onclick 금지)
├── data/<name>.json    # scripts/dashboard/build_data.py가 생성(원시 로그 재파싱)
├── data/instances.json # 인스턴스 canonical arch/gen/family/price(build_data.py가 생성)
├── css/dashboard.css
├── CNAME, favicon.png  # docs 배포 대상(아래 "배포" 섹션 참고)
```

### 새 탭 추가 시 (11개 벤치마크 중 하나를 갱신하거나 새 벤치마크를 추가할 때)
1. `js/app.js`의 `TABS` 배열에 `{ id, name }` 1줄만 추가(navbar는 런타임에 이 배열로 자동 생성됨,
   과거 `report-nav.js`의 `REPORTS` 배열과 같은 역할).
2. `tabs/<name>.html`: 정적 서사 전부 + 빈 컨테이너(`<div data-slot="...">`)만. **`<script>`나
   `onclick` 금지** — JS는 반드시 `js/tabs/<name>.js`에만.
3. `js/tabs/<name>.js`: `export async function render(root, {rows, envelope})` 하나. `rows`는
   `loadData(name)`이 `data/<name>.json`(측정치)과 `data/instances.json`(canonical arch/gen/
   family/price)을 조인한 배열, `envelope`은 원본 JSON 전체(headline/notes/timeseries 등 사이드카
   포함). shared.js 컴포넌트를 호출해 슬롯을 채우고, 표준으로 안 되는 부분만 파일 안에서 직접
   Chart.js로 구현(레퍼런스: `site/js/tabs/sysbench.js`).
4. 탭 전환 시 이전 탭의 Chart.js 인스턴스를 정리해야 하므로, `render()`가 반환하는 객체는 항상
   `{ destroy() {...} }`를 포함해야 한다(생성한 모든 chart/리스너를 `handles` 배열에 모아 일괄
   destroy — 기존 탭 파일 전부가 이 패턴을 따름).
5. 데이터 계약: 각 `data/<name>.json`은 `{benchmark, generated, coverage, headline:{field,
   direction, label, unit}, notes, instances:{...}}` 봉투를 따른다. `headline`은 Overview 탭이
   벤치마크별 스키마 지식 없이 정규화 점수를 계산하는 유일한 근거(§ Overview 섹션 참고) — 새
   벤치마크를 추가하면 반드시 이 필드를 채울 것.

### shared.js 컴포넌트 (이것이 전부 — 추가 금지 원칙, 리포트 렌더러는 `site/js/report.js`)
`loadData(name)`, `buildToc(root)`, `summaryCards(el, cards)`, `topNBar(el, rows, opts)`,
`metricTabChart(el, rows, metrics)`, `familyChart(el, rows, metric)`, `genImprovement(el, rows,
metric)`, `priceSection(el, rows, opts)`, `resultTable(el, rows, columns, opts)`, `fmt`, `badge`,
`get(obj, path)`(dot-path), `perDollar`, `archColor(arch, alpha)`. metric 설정 표준형:
`{field, label, unit, direction:'max'|'min', fmt?}` — `field`는 dot-path 지원(예: `"wrk.rps200"`,
`"coldstart.avg_ms"`).

### Overview 탭 (`site/js/tabs/overview.js`)
11개 벤치마크를 `loadData(name)`으로 모두 병렬 로드한 뒤, 각 벤치마크의 `envelope.headline`만으로
0–100 정규화 점수를 계산한다(`direction:'min'`이면 `best/value*100`, `'max'`면 `value/best*100`).
**overview.js에는 벤치마크별 분기 코드가 0줄이어야 한다** — 필드명을 하드코딩하지 말고 항상
`get(row, headline.field)`로 조회할 것(새 벤치마크 추가 시 overview.js를 고칠 필요가 없어야
정상). 54행×11열 히트맵, 벤치마크별 위너 카드, 종합 점수 Top20/버블 차트가 모두 이 정규화 점수
하나를 재사용한다.

### 데이터 파이프라인
```
scripts/dashboard/build_data.py    # 원시 로그(results/**)를 재파싱해 site/data/*.json 생성
scripts/dashboard/validate.py      # 레거시 reports/*-report.html의 수치와 상대오차 비교(회귀 감지)
```
탭 UI를 수정하기 전에 항상 `python3 scripts/dashboard/build_data.py && python3
scripts/dashboard/validate.py`를 실행해 데이터 레이어가 green인지 확인할 것. `validate.py`의
`KNOWN_DIFFERENT_SOURCE`는 레거시 리포트가 현재 원시 로그로 재현 불가능한 필드(다른 수집
세션의 값)를 화이트리스트로 관리 — 새로 이런 불일치를 발견하면 이 패턴을 따라 근거를 남기고
추가할 것(임의로 파서를 레거시 값에 맞춰 조작하지 말 것 — Redis GET/Mixed 효율이 조작값이었던
과거 사례 참고).

## 배포 (GitHub Pages / `docs` 브랜치)

실제 서비스 주소는 `https://benchmark.aws.atomai.click/`이며, **GitHub Pages가 `docs` 브랜치의
루트에서** 서빙한다(`gh api repos/Atom-oh/aws-ec2-benchmark/pages`로 확인 가능). **2026-07-12
SPA 컷오버 이후 main과 docs의 레이아웃이 동일**하다 — `site/`가 그대로 `docs` 루트에 복사되며,
`main`/`docs` 양쪽 다 상대경로가 상위 구조에 의존하지 않으므로 예전처럼 "main 안에서 정합성만
보고 고치면 실제 배포가 깨지는" 함정 구조가 없다(레거시 `reports/` 시절의 main/docs 경로 불일치
문제는 `reports/` 삭제로 구조적으로 해소됨).

### 배포 절차 (수동, 자동화 안 되어 있음)
`docs` 브랜치는 CI로 자동 배포되지 않는다 — 사람이 직접 `git worktree add <tmp> docs`로 체크아웃해서
`site/`를 rsync로 복사·커밋·푸시해야 실제 사이트에 반영된다:
```bash
WT=/tmp/docs-deploy
git worktree add "$WT" docs
rsync -a --delete --exclude=.git site/ "$WT/"   # --exclude=.git 필수 — 없으면 worktree의 .git이
                                                  # 삭제돼 커밋/푸시가 깨짐(site/에는 .git이 원천적으로
                                                  # 없으므로 --delete가 그대로 지워버림)
cd "$WT" && git add -A && git commit -m "Deploy: ..." && git push origin docs
cd - && git worktree remove "$WT"
```
- `site/CNAME`, `site/favicon.png`가 반드시 `site/`에 실존해야 한다(둘 다 `main`에는 없던 파일로,
  과거 `docs` 브랜치 루트에만 수동으로 존재했다 — 2026-07-12에 `git show docs:CNAME`/`docs:favicon.png`로
  `site/`에 복사해 이제는 `main`에도 커밋되어 있음). 빠지면 위 `--delete`가 그대로 삭제해버린다.
- 처음 배포하거나 큰 구조 변경이 있을 때는 `--delete` 없이 1차 배포(구 파일과 병존) → 라이브
  사이트에서 전체 탭 확인 → 문제 없으면 `--delete`로 2차 배포(구 파일 정리)하는 2단계 절차를 쓴다.
- 배포를 수정했는데 실서비스에 반영이 안 됐다면, `main`에 커밋만 하고 `docs` 브랜치 push를 빼먹은
  경우가 가장 흔한 원인이다. **`main` 커밋 = 저장, `docs` 브랜치 push = 실제 배포**라는 걸 항상 기억.
