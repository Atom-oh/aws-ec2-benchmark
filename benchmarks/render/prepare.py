"""Assemble a private fixture outside the checkout. The source tree is read-only."""
import ast
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys

source = Path(sys.argv[1]).resolve()
dest = Path(sys.argv[2]).resolve()
episode = source / "stories/tire-snow"
for folder in ("production", "audio", "art", "story"):
    (dest / folder).mkdir(parents=True, exist_ok=True)
for file in ("render.py", "stage.py", "lines.py"):
    shutil.copyfile(episode / "production" / file, dest / "production" / file)
for file in ("studio.py", "signature.py"):
    shutil.copyfile(source / "shared/signature-3d" / file, dest / "production" / file)
for file in ("world.bin", "meshes.json", "land.geojson"):
    shutil.copyfile(episode / "art" / file, dest / "art" / file)
shutil.copyfile("/usr/share/fonts/google-noto-cjk/NotoSansCJKkr-Bold.otf", dest / "font.otf")
timeline = json.loads((episode / "production/main.json").read_text())
assert timeline["duration"] >= 50
timeline["duration"] = 50
timeline["rows"] = [r for r in timeline["rows"] if r["a"] < 50]
(dest / "production/main.json").write_text(json.dumps(timeline, ensure_ascii=False))
# lines.py reads the voices table at import. The rendered rows already contain the captions.
(dest / "story/voices.txt").touch()
for file in ("main.wav", "main-voice.wav"):
    subprocess.run(["ffmpeg", "-v", "error", "-i", episode / "audio" / file,
                    "-t", "50", "-c:a", "pcm_s24le", "-map_metadata", "-1",
                    "-fflags", "+bitexact", dest / "audio" / file], check=True)
digest = hashlib.sha256()
for path in sorted(dest.rglob("*")):
    if path.is_file():
        digest.update(path.relative_to(dest).as_posix().encode())
        digest.update(path.read_bytes())
(dest / "fixture.sha256").write_text(digest.hexdigest())
# Extract only the L2 prompt and its direction. Keep both outside the public repository.
voices = dict(line.split(" ", 1) for line in (episode / "story/voices.txt").read_text().splitlines())
tree = ast.parse((episode / "production/qwen.py").read_text())
style = next(node.value.orelse for node in tree.body if isinstance(node, ast.Assign)
             and isinstance(node.targets[0], ast.Name) and node.targets[0].id == "style")
prompt = {"text": voices["L2"], "instruct": ast.literal_eval(style)}
(dest / "sample.json").write_text(json.dumps(prompt))
for file in ("bench.py", "start.sh", "tts.py"):
    shutil.copyfile(Path(__file__).with_name(file), dest / file)
