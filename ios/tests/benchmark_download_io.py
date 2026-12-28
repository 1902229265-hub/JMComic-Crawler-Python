"""Synthetic filesystem microbenchmark, NOT iOS network or decoding performance.

Emulates per-page task manifest writes and decoded-page publication with fixed
identical payload sizes. Includes new file-stamp restore checkpoints. No HTTP, no
real images or device system scheduling; measurements are host specific.
"""
import json
import os
import statistics
import tempfile
import time
from pathlib import Path

PAGE = bytes(range(256)) * 1024
MANIFEST_PAGES = [f"fixture/{i:05}.png" for i in range(300)]


def atomic(path, data):
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_bytes(data)
    os.replace(tmp, path)


def trial(n, optimized):
    with tempfile.TemporaryDirectory() as d:
        base = Path(d)
        work = base / "work"
        work.mkdir()
        shelf = base / "shelf"
        shelf.mkdir()
        sizes = {}
        manifest = base / "job.json"
        start = time.perf_counter()
        for i in range(n):
            atomic(work / f"{i}.raw", PAGE)
            sizes[i] = len(PAGE)
            def state():
                return json.dumps({"pages": MANIFEST_PAGES[:n], "sizes": sizes}).encode()
            atomic(manifest, state())
            if not optimized:
                atomic(manifest, state())
        for i in range(n):
            raw = work / f"{i}.raw"
            decoded = work / f"{i}.png"
            atomic(decoded, raw.read_bytes())
            data = decoded.read_bytes()
            assert data == PAGE
            if optimized:
                def stamp(path):
                    st = path.stat()
                    return [st.st_size, st.st_ino, st.st_mtime_ns]
                raw_stamp = stamp(raw)
                os.replace(decoded, shelf / str(i))
                atomic(work / f"{i}.restored.json",
                       json.dumps({"raw": raw_stamp, "decoded": stamp(shelf / str(i))}).encode())
            else:
                atomic(shelf / str(i), data)
                decoded.unlink()
        elapsed = time.perf_counter() - start
        assert all((shelf / str(i)).read_bytes() == PAGE for i in range(n))
        return elapsed


if __name__ == "__main__":
    print("Synthetic local filesystem only: 256 KiB/page, 5 paired repeats")
    for n in (30, 100, 300):
        baseline, optimized = [], []
        for repeat in range(5):
            if repeat % 2:
                optimized.append(trial(n, True))
                baseline.append(trial(n, False))
            else:
                baseline.append(trial(n, False))
                optimized.append(trial(n, True))
        a,b = statistics.median(baseline), statistics.median(optimized)
        print(f"{n} pages: baseline {a*1000:.1f} ms, candidate {b*1000:.1f} ms, change {(b/a-1)*100:+.1f}%")
