"""Fixed, independent CustomVoice sample. The downloaded model never enters the repo."""
import json
import os
from pathlib import Path
from time import perf_counter

import soundfile as sf
import torch
from huggingface_hub import snapshot_download
from qwen_tts import Qwen3TTSModel

revision = "0c0e3051f131929182e2c023b9537f8b1c68adfe"
path = snapshot_download("Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice", revision=revision,
                         allow_patterns=["*.safetensors", "*.json", "*.txt"], max_workers=2)
device = "cuda:0" if os.environ["TARGET"] == "g6.xlarge" else "cpu"
torch.set_num_threads(2)


def sync():
    if device.startswith("cuda"):
        torch.cuda.synchronize()


start = perf_counter()
model = Qwen3TTSModel.from_pretrained(path, device_map=device, dtype=torch.float32,
                                     attn_implementation="sdpa")
sync()
load_s = perf_counter() - start
print("MODEL", revision, device, torch.__version__, load_s, flush=True)
prompt = json.loads(Path("sample.json").read_text())
for run in range(6):
    torch.manual_seed(7)
    sync()
    start = perf_counter()
    waves, sr = model.generate_custom_voice(
        **prompt, language="Korean", speaker="Sohee",
        max_new_tokens=150, temperature=.55, non_streaming_mode=True)
    sync()
    sf.write("/tmp/sample.wav", waves[0], sr, subtype="PCM_16")
    elapsed = perf_counter() - start
    info = sf.info("/tmp/sample.wav")
    if info.duration <= 0:
        raise ValueError("empty waveform")
    if run:
        print("TTS " + json.dumps(dict(target=os.environ["TARGET"], run=run, device=device,
                                      load_s=load_s, seconds=elapsed, audio_s=info.duration,
                                      rtf=elapsed / info.duration)), flush=True)
