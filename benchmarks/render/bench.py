"""Time the actual tire-snow frame() and the production raw RGB pipe."""
from concurrent.futures import ProcessPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import perf_counter

import render

GPU = os.environ["TARGET"].startswith("g6.")
ENCODER = (["h264_nvenc", "-preset", "p4", "-rc", "vbr", "-cq", "17", "-b:v", "0"]
           if GPU else ["libx264", "-preset", "veryfast", "-threads", "2", "-crf", "17"])
CHUNKS = range(0, 1200, 240)


def init():
    render.init("main")
    renderer = render.stage.ctx.info["GL_RENDERER"]
    if ("NVIDIA" if GPU else "llvmpipe") not in renderer:
        raise RuntimeError(f"Unexpected EGL device {renderer}")


def encode(path, frames):
    args = ["ffmpeg", "-y", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb24",
            "-s", "1920x1080", "-framerate", "24", "-i", "-", "-filter_threads", "1",
            "-pix_fmt", "yuv420p", "-c:v", *ENCODER, path]
    with subprocess.Popen(args, stdin=subprocess.PIPE) as proc:
        with proc.stdin:
            for frame in frames:
                proc.stdin.write(frame)
        if proc.wait():
            raise RuntimeError(f"{ENCODER[0]} failed")


def frames(start):
    for index in range(start, start + 240):
        yield render.frame(index / 24).tobytes()


def section(start, path):
    encode(path, frames(start))
    return render.stage.ctx.info["GL_RENDERER"]


def stages(folder):
    # One 240-frame segment at a time, ~1.39 GiB. No disk or encoder in frame timing.
    init()
    frame_s = encode_s = 0
    samples = []
    for start in CHUNKS:
        begin = perf_counter()
        raw = list(frames(start))
        frame_s += perf_counter() - begin
        samples.append(hashlib.sha256(raw[120]).hexdigest()[:16])
        begin = perf_counter()
        encode(folder / f"diag-{start}.mp4", raw)
        encode_s += perf_counter() - begin
        del raw
    if len(set(samples)) != len(CHUNKS):
        raise ValueError("repeated frames across segments")
    return dict(frame_s=frame_s, encode_s=encode_s, samples=samples,
                egl=render.stage.ctx.info["GL_RENDERER"])


def movie(folder):
    folder.mkdir()
    files = [folder / f"clip-{start}.mp4" for start in CHUNKS]
    begin = perf_counter()
    with ProcessPoolExecutor(max_workers=5, initializer=init) as pool:
        devices = list(pool.map(section, CHUNKS, files))
    if len(set(devices)) != 1:
        raise RuntimeError(devices)
    playlist = folder / "list.ffconcat"
    playlist.write_text("".join(f"file {path.name}\n" for path in files))
    output = folder / "film.mp4"
    mux = perf_counter()
    subprocess.run(["ffmpeg", "-v", "error", "-f", "concat", "-safe", "0",
                    "-i", playlist, "-i", "audio/main.wav", "-c:v", "copy",
                    "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", output], check=True)
    end = perf_counter()
    return dict(wall_s=end - begin, mux_s=end - mux, egl=devices[0])


def check(output):
    streams = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-show_streams", "-of", "json", output]))["streams"]
    video = next(s for s in streams if s["codec_type"] == "video")
    audio = next(s for s in streams if s["codec_type"] == "audio")
    if (video["width"], video["height"], video["r_frame_rate"], video["nb_frames"],
        video["codec_name"], audio["codec_name"]) != (1920, 1080, "24/1", "1200", "h264", "aac"):
        raise ValueError("invalid output stream")
    return output.stat().st_size


def batch(count):
    with TemporaryDirectory() as tmp:
        folders = [Path(tmp) / str(i) for i in range(count)]
        # Independent interpreters fork their own process pools without a threaded parent.
        processes = []
        start = perf_counter()
        try:
            for folder in folders:
                processes.append(subprocess.Popen([sys.executable, __file__, "movie", folder],
                                                  stdout=subprocess.PIPE, text=True))
            results = [json.loads(proc.communicate()[0]) for proc in processes]
            elapsed = perf_counter() - start
            if any(proc.returncode for proc in processes):
                raise RuntimeError("render process failed")
        finally:
            for proc in processes:
                proc.wait()
        for folder, result in zip(folders, results):
            result["bytes"] = check(folder / "film.mp4")
        return dict(seconds=elapsed, movies=results)


if __name__ == "__main__":
    if len(sys.argv) > 1:
        print(json.dumps(movie(Path(sys.argv[2]))))
    else:
        for run in range(1, 6):
            print(f"START render {run}", flush=True)
            with TemporaryDirectory() as tmp, ProcessPoolExecutor(max_workers=1) as executor:
                diagnostic = executor.submit(stages, Path(tmp)).result()
            print("STAGES", run, diagnostic["egl"], flush=True)
            order = (1, 2) if run % 2 else (2, 1)
            runs = {n: batch(n) for n in order}
            row = dict(run=run, target=os.environ["TARGET"], encoder=ENCODER[0],
                       fixture=Path("fixture.sha256").read_text(), stages=diagnostic,
                       solo=runs[1], pair=runs[2])
            print("RENDER " + json.dumps(row), flush=True)
