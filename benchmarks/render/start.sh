#!/bin/bash
set -euo pipefail
trap 'echo "FAILED:line $LINENO"' ERR
export DEBIAN_FRONTEND=noninteractive PYTHONPATH=/work/production
export PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_CACHE_DIR=1
apt-get -qq update
apt-get -qq install -y --no-install-recommends ffmpeg libegl1 libgl1 libegl-mesa0 libgl1-mesa-dri libsndfile1 sox ca-certificates g++ libx11-dev libgl-dev libegl-dev >/tmp/apt.log
install -D font.otf /usr/share/fonts/google-noto-cjk/NotoSansCJKkr-Bold.otf
python -m pip install -q moderngl==5.12.0 glcontext==3.0.0 numpy==2.4.6 Pillow==12.2.0 soundfile==0.13.1 shapely==2.1.2 mapbox-earcut==2.0.0
echo "INSTANCE: $TARGET"
echo "ARCH: $(uname -m)"
python -V
ffmpeg -version | head -1
if [[ $TARGET == g6.xlarge ]]; then
    nvidia-smi --query-gpu=name,driver_version --format=csv
    platform=cu128
else
    export LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe
    platform=cpu
fi
python -c 'import moderngl as gl; print("EGL:", gl.create_standalone_context(backend="egl").info["GL_RENDERER"])'
python bench.py
if [[ $TARGET == m8i.xlarge || $TARGET == m9g.xlarge || $TARGET == g6.xlarge ]]; then
    export OMP_NUM_THREADS=2 HF_HUB_DISABLE_XET=1 HF_HUB_DOWNLOAD_TIMEOUT=180
    python -m pip install -q --index-url "https://download.pytorch.org/whl/$platform" torch==2.8.0 torchaudio==2.8.0
    python -m pip install -q qwen-tts==0.1.1 transformers==4.57.3 accelerate==1.12.0 huggingface-hub==0.36.2
    python tts.py
fi
echo COMPLETE
