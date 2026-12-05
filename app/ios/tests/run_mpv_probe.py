"""Run the mpv probe over an authenticated HTTP endpoint with byte ranges."""

import argparse
import http.server
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import threading
import time


BUNDLE_ID = "org.animeko.mpv-playback-probe"


class Fixture(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get("X-Probe") != "mpv-range":
            self.send_error(403)
            return
        data = self.server.fixture
        start, end = 0, len(data) - 1
        value = self.headers.get("Range")
        if value:
            match = re.fullmatch(r"bytes=(\d+)-(\d*)", value)
            if not match:
                self.send_error(416)
                return
            start = int(match[1])
            end = min(end, int(match[2])) if match[2] else end
            if start > end:
                self.send_error(416)
                return
        self.send_response(206 if value else 200)
        if value:
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
        self.send_header("Content-Type", "video/x-matroska")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        self.end_headers()
        try:
            self.wfile.write(data[start:end + 1])
        except (BrokenPipeError, ConnectionResetError):
            pass


def run(*args, **kwargs):
    return subprocess.run([str(arg) for arg in args], check=True, **kwargs).stdout


def ipad():
    devices = json.loads(run("xcrun", "simctl", "list", "devices", "available", "-j", capture_output=True))
    candidates = [
        (tuple(map(int, re.findall(r"\d+", runtime))), device)
        for runtime, entries in devices["devices"].items()
        if ".iOS-" in runtime
        for device in entries
        if device["name"].startswith("iPad")
    ]
    if not candidates:
        raise RuntimeError("No iPad simulator is available")
    return max(candidates, key=lambda item: (item[0], item[1]["state"] == "Booted"))[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("fixture", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--device")
    parser.add_argument("--bundled", action="store_true")
    parser.add_argument("--audio-buffer", choices=("0.2", "0.08"), default="0.08")
    parser.add_argument("--autosync", choices=("0", "12", "30"), default="0")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    device = args.device or ipad()["udid"]
    run("xcrun", "simctl", "bootstatus", device, "-b")
    run("xcrun", "simctl", "install", device, args.app)
    documents = Path(run(
        "xcrun", "simctl", "get_app_container", device, BUNDLE_ID, "data", capture_output=True, text=True,
    ).strip()) / "Documents"
    result, failure = documents / "result.json", documents / "error.txt"
    for path in (result, failure):
        path.unlink(missing_ok=True)
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        server.fixture = args.fixture.read_bytes()
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            fixture_url = [] if args.bundled else [f"http://127.0.0.1:{server.server_port}/Videos/probe/stream.mkv?static=true"]
            run("xcrun", "simctl", "launch", "--terminate-running-process",
                f"--stdout={args.output / 'stdout.log'}", f"--stderr={args.output / 'stderr.log'}", device, BUNDLE_ID,
                *fixture_url, env={
                    **os.environ,
                    "SIMCTL_CHILD_MPV_PROBE_AUDIO_BUFFER": args.audio_buffer,
                    "SIMCTL_CHILD_MPV_PROBE_AUTOSYNC": args.autosync,
                })
            deadline = time.monotonic() + 100
            while time.monotonic() < deadline and not result.exists() and not failure.exists():
                time.sleep(.25)
            if failure.exists():
                (args.output / "error.txt").write_bytes(failure.read_bytes())
                raise RuntimeError(failure.read_text())
            if not result.exists():
                raise RuntimeError("Probe did not write a result")
            report = json.loads(result.read_text())
            if report["audioBufferSeconds"] != args.audio_buffer:
                raise RuntimeError(f"Expected {args.audio_buffer}s audio buffer, got {report['audioBufferSeconds']}s")
            if report["autosync"] != args.autosync:
                raise RuntimeError(f"Expected autosync {args.autosync}, got {report['autosync']}")
            report_path = args.output / "result.json"
            report_path.write_text(json.dumps(report, indent=2) + "\n")
            screenshot = args.output / "playback.png"
            run("xcrun", "simctl", "io", device, "screenshot", screenshot)
            pixels = run(
                "ffmpeg", "-v", "error", "-threads", "1", "-filter_threads", "1", "-i", screenshot,
                "-vf", "scale=96:72", "-frames:v", "1", "-c:v", "rawvideo", "-threads:v", "1",
                "-pix_fmt", "rgb24", "-f", "rawvideo", "-", stdout=subprocess.PIPE,
            )
            colored = [
                max(pixels[i:i+3]) - min(pixels[i:i+3]) > 40 for i in range(0, len(pixels), 3)
            ]
            colored_pixels = sum(colored)
            if colored_pixels < 1000:
                raise RuntimeError(f"Expected continuous video on screen; found {colored_pixels} colored pixels")
            with screenshot.open("rb") as png:
                png.seek(16)  # Width and height in the PNG IHDR chunk.
                width, height = struct.unpack(">II", png.read(8))
            half_picture_height = min(36, 36 * width * 9 / (height * 16))
            # Sample inside the expanded 16:9 picture, above the previous narrow picture.
            top_row = round(36 - half_picture_height * 0.8)
            top_pixels = sum(colored[y * 96 + x] for y in range(top_row, top_row + 4) for x in range(30, 66))
            right_pixels = sum(colored[y * 96 + x] for y in range(28, 44) for x in range(77, 92))
            if min(top_pixels, right_pixels) < 40:
                raise RuntimeError(f"Paused video did not fill the expanded viewport (top={top_pixels}, right={right_pixels})")
            report["coloredPixels"] = colored_pixels
            report["expandedTopPixels"] = top_pixels
            report["expandedRightPixels"] = right_pixels
            text = json.dumps(report, indent=2)
            report_path.write_text(text + "\n")
            print(text, flush=True)
        finally:
            server.shutdown()
            worker.join()


if __name__ == "__main__":
    main()
