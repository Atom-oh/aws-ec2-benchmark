# Curious 영상 제작 실측

서울 mall-apne2-mgmt의 기존 benchmark 노드 클래스와 사설 서브넷을 쓴다. CPU 타입당 단독 Job 한 개에서 5회 반복한다. GPU는 g6.xlarge 한 대 전용 임시 노드풀과 device plugin을 쓴다. 2026-12-20 실행에서 사용한 tire-snow 원본은 별도 작업 디렉터리에 있다. 소스, 메시, 대본, 서체, 오디오, 출력 영상은 저장소에 게시하지 않는다.

- 제작용 production/render.py의 frame()과 Stage를 가져온다. main 0~50초, 1920×1080 RGB24 24fps 1,200장, 자막과 음성에 따른 캐릭터 동작 포함. 각 10초 구간을 5개 프로세스로 렌더하고 RGB 파이프를 통해 CPU libx264 veryfast CRF 17 threads 2, 또는 GPU h264_nvenc p4 VBR CQ 17로 인코딩한다. concat과 AAC 192k, faststart 포함. 두 코덱의 화질 동등성은 검증 대상 밖이다.
- 단독 1건과 동시 2건을 홀짝 회차마다 순서를 바꾼다. 전체 시간은 독립 Python 실행부터 최종 파일 종료까지의 벽시계 시간이다. 동시 처리량은 7200/두 건 완료 초, 건당 EC2 USD는 서울 Linux 온디맨드 시간당 요금/시간당 건수다. 설치, 부팅, 유휴, 데이터 전송과 볼륨 비용은 별도다.
- 단계 진단은 한 프로세스에서 240프레임씩 RAM에 먼저 담고 같은 데이터를 인코더에 전달한다. 5구간 합계를 보고하며 동시 파이프라인의 벽시계와 직접 더하거나 빼지 않는다. RGB 버퍼 최대 약 1.39 GiB. LP_NUM_THREADS=1, OMP·OpenBLAS=1. 노드마다 같은 기본 gp3 루트 볼륨, 메모리 상한 없음. 네트워크 다운로드는 측정 밖이다.
- 별도 음성 비교는 FP32 모델 메모리를 고려해 16 GiB m8i·m9g와 L4에서 실행한다. Qwen3-TTS 1.7B CustomVoice Sohee 한국어 L2, 시드 7, SDPA FP32, CPU 2스레드. 준비 1회 후 5회 합성 및 PCM 저장. 모델 로딩과 합성 시간은 구분한다.
- 실행 전 `CURIOUS_ROOT`를 원본 루트에 지정한다. 작업 서버에 ffmpeg, NotoSansCJKkr-Bold.otf가 있어야 한다. `bash scripts/generate-render-benchmark.sh`는 CPU 7종, `bash scripts/generate-render-benchmark.sh g6.xlarge`는 GPU 전용이다. 기존 완료 로그를 바꾸려면 대상 목록 앞에 `--force`를 지정한다. GPU를 사용할 때만 전용 풀과 플러그인을 먼저 `kubectl --context mall-apne2-mgmt create -f benchmarks/render/gpu.yaml`로 만들고 실행 후 같은 파일로 delete 한다. `python3 scripts/generate-render-report.py`로 재집계한다. 원본이 달라지면 fixture.sha256을 비교하여 기존 결과와 섞지 않는다.

## 산출물과 비교 기준

- `results/render/<instance>/job.log`에는 `RENDER`와 선택적 `TTS` JSON 레코드 및 마지막 `COMPLETE`가 있다. 원본 영상은 저장하지 않는다. 측정 시간 단위는 초다. `solo.seconds`와 `pair.seconds`는 Python 시작과 MP4 결합을 포함하며 ffprobe 검사는 제외한다.
- `results/render/video.csv`는 작업 서버의 `results/extended/20261215-full/summary.csv` 중 같은 CPU 7종의 video, libx264·libx265, fps, 5회 중앙값 14행을 발췌했다. 기존 결과는 720p 합성 패턴 150프레임, preset fast, 4스레드다.
- 서울 가격은 2026-12-20 AWS Price List API의 Linux Shared On-Demand 요율이며 소수점 5자리까지 보존한다. 모델은 Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice revision `0c0e3051f131929182e2c023b9537f8b1c68adfe`다. 작업 노드에서 Debian, PyPI, PyTorch 및 Hugging Face에 접근한다.
- `bash tests/render/validate.sh`로 CPU·GPU Job, 미완료 집계 제외, 단가 산식, 리포트 생성 결과를 검증한다. 통합 대시보드의 `#render`와 [독립 HTML](../../reports/render-report.html)은 동일한 데이터와 렌더러를 사용한다.

## 2026-12-20 측정 기록

CPU 7종과 GPU 1종 모두 공개 IP 없이 기존 사설 서브넷에서 실행했다. c7g의 첫 Job은 수집 중 Kubernetes API 시간 초과가 발생해 같은 노드에서 5회 전체를 다시 실행했다. 집계에는 재실행에서 확보한 로그만 사용했다.

GPU는 실제 EGL 장치 NVIDIA L4, 드라이버 580.196.11, 인코더 h264_nvenc, TTS CUDA 0번 장치를 확인했다. 05:46:25 UTC부터 종료 요청 05:56:25 UTC까지 10분으로, 이 구간의 EC2 비용은 약 0.165 USD다. 임시 render-l4 NodePool, render-l4-plugin DaemonSet, 관련 노드와 NodeClaim을 삭제하고 EC2 종료 상태를 확인했다. CPU 측정도 모든 Job과 이번 실행의 노드를 정리했다.
