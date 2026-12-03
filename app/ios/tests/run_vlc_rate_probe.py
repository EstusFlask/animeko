"""Run the rate sequence on an iOS Simulator with the app's pinned VLCKit."""

import argparse
from bisect import bisect_left
import hashlib
import http.server
import json
import os
import platform
import plistlib
import re
import shutil
import subprocess
import threading
import time
import urllib.request
import zipfile
from pathlib import Path


TESTS = Path(__file__).resolve().parent
BUNDLE_ID = "org.animeko.vlc-rate-probe"


class RangeFixture(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        self.serve_fixture(send_body=True)

    def do_HEAD(self):
        self.serve_fixture(send_body=False)

    def serve_fixture(self, send_body):
        data = self.server.fixture
        requested_range = self.headers.get("Range")
        if requested_range:
            match = re.fullmatch(r"bytes=(\d+)-(\d*)", requested_range)
            start = int(match[1]) if match else len(data)
            end = min(int(match[2]), len(data) - 1) if match and match[2] else len(data) - 1
            if start > end:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{len(data)}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
        else:
            start, end = 0, len(data) - 1
            self.send_response(200)
        self.send_header("Content-Type", "video/x-matroska")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end + 1 - start))
        self.send_header("Connection", "close")
        self.close_connection = True
        self.end_headers()
        if send_body:
            try:
                self.wfile.write(data[start:end + 1])
            except (BrokenPipeError, ConnectionResetError):
                pass


def run(*args, capture=False):
    result = subprocess.run([str(arg) for arg in args], check=True, text=True, capture_output=capture)
    return result.stdout.strip() if capture else None


def framework_for_simulator(work):
    source = json.loads((TESTS.parent / "podspecs/VLCKit.podspec.json").read_text())["source"]
    supplied_archive = os.environ.get("VLC_PROBE_ARCHIVE")
    archive = Path(supplied_archive) if supplied_archive else work / "VLCKit.zip"
    download = archive
    if not supplied_archive and not archive.exists():
        download = archive.with_suffix(".part")
        with urllib.request.urlopen(source["http"], timeout=120) as response, download.open("wb") as out:
            shutil.copyfileobj(response, out)
    if not supplied_archive:
        with download.open("rb") as file:
            if hashlib.file_digest(file, "sha256").hexdigest() != source["sha256"]:
                raise RuntimeError(f"VLCKit checksum mismatch: {download}")
    if download != archive:
        download.replace(archive)
    with zipfile.ZipFile(archive) as package:
        metadata = next(name for name in package.namelist() if name.endswith("VLCKit.xcframework/Info.plist"))
        prefix = Path(metadata).parent
        library = next(
            info for info in plistlib.loads(package.read(metadata))["AvailableLibraries"]
            if info["SupportedPlatform"] == "ios"
            and info.get("SupportedPlatformVariant") == "simulator"
            and platform.machine() in info["SupportedArchitectures"]
        )
        directory = prefix / library["LibraryIdentifier"]
    framework = work / directory / library["LibraryPath"]
    if not (framework / "VLCKit").is_file():
        run("unzip", "-oq", archive, f"{directory.as_posix()}/*", "-d", work)
    return framework


def make_app(work, framework):
    app = work / "VlcRateProbe.app"
    frameworks = app / "Frameworks"
    frameworks.mkdir(parents=True, exist_ok=True)
    shutil.copytree(framework, frameworks / framework.name, symlinks=True, dirs_exist_ok=True)
    (app / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleExecutable": "VlcRateProbe",
        "CFBundleName": "VLC rate probe",
        "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1",
        "CFBundlePackageType": "APPL",
        "CFBundleSupportedPlatforms": ["iPhoneSimulator"],
        "LSRequiresIPhoneOS": True,
        "MinimumOSVersion": "16.0",
        "UIDeviceFamily": [1, 2],
        "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True},
        "UIApplicationSceneManifest": {
            "UIApplicationSupportsMultipleScenes": False,
            "UISceneConfigurations": {
                "UIWindowSceneSessionRoleApplication": [{
                    "UISceneConfigurationName": "Rate Probe",
                    "UISceneDelegateClassName": "VlcRateProbeScene",
                }],
            },
        },
        "UILaunchScreen": {},
    }))
    sdk = run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path", capture=True)
    run("xcrun", "--sdk", "iphonesimulator", "swiftc", "-parse-as-library",
        "-target", f"{platform.machine()}-apple-ios16.0-simulator", "-sdk", sdk,
        "-F", frameworks, "-framework", "VLCKit", "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
        TESTS.parent / "Animeko/VlcPlaybackOptions.swift", TESTS.parent / "Animeko/VlcSeek.swift",
        TESTS / "VlcRateProbe.swift", "-o", app / "VlcRateProbe")
    run("ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i",
        "testsrc2=size=320x180:rate=24:duration=40", "-f", "lavfi", "-i",
        "sine=frequency=463:sample_rate=48000:duration=40", "-c:v", "libx264", "-g", "48",
        "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "faststart", app / "fixture.mp4")
    run("codesign", "--force", "--sign", "-", frameworks / framework.name)
    run("codesign", "--force", "--sign", "-", app)
    return app


def simulator():
    devices = json.loads(run("xcrun", "simctl", "list", "devices", "available", "-j", capture=True))["devices"]
    candidates = [
        (tuple(map(int, re.findall(r"\d+", runtime))), device)
        for runtime, entries in devices.items() if ".iOS-" in runtime
        for device in entries if device.get("isAvailable") and device["name"].startswith("iPad")
    ]
    if not candidates:
        raise RuntimeError("No available iPad simulator runtime")
    version, selected = max(candidates, key=lambda entry: (entry[0], entry[1]["state"] == "Booted"))
    print(f"{selected['name']} simulator, iPadOS {'.'.join(map(str, version))}", flush=True)
    return selected["udid"], selected["state"] != "Booted"


def run_probe(device, mode, output, uri):
    data = Path(run("xcrun", "simctl", "get_app_container", device, BUNDLE_ID, "data", capture=True))
    documents = data / "Documents"
    files = ["result.json", "error.txt", "native-audio.log", "native-clock.jsonl"]
    for file in files:
        (documents / file).unlink(missing_ok=True)
    try:
        run("xcrun", "simctl", "launch", "--terminate-running-process",
            f"--stdout={output / f'{mode}-stdout.log'}", f"--stderr={output / f'{mode}-stderr.log'}",
            device, BUNDLE_ID, f"--{mode}", *([uri] if uri else []))
        deadline = time.monotonic() + 120
        while time.monotonic() < deadline:
            if (documents / "error.txt").exists():
                raise RuntimeError((documents / "error.txt").read_text())
            if (documents / "result.json").exists():
                return json.loads((documents / "result.json").read_text())
            time.sleep(.5)
        raise RuntimeError(f"{mode} did not write results in {documents}")
    finally:
        for file in files:
            if (documents / file).exists():
                shutil.copy2(documents / file, output / f"{mode}-{file}")


def summarize(report, expected_commands):
    samples = report["samples"]
    commands = report["requests"]
    if len(commands) != expected_commands or len(samples) < 120:
        raise RuntimeError(f"Incomplete {report['player']} run")
    print(f"\n{report['player']} {report.get('vlcVersion', '')} {report.get('vlcChangeset', '')}".rstrip())
    for i, command in enumerate(commands):
        start, target = command["elapsed"], command["rate"]
        end = commands[i + 1]["elapsed"] if i + 1 < len(commands) else float("inf")
        window = [sample for sample in samples if start <= sample["elapsed"] < end]
        delay = None
        for left, right in zip(window, window[6:]):
            pace = (right["position"] - left["position"]) / (right["elapsed"] - left["elapsed"])
            if abs(pace - target) <= .22:
                delay = round((right["elapsed"] - start) * 1000)
                break
        print(f"  t={start:.2f}s -> {target:g}x: {delay if delay is not None else 'no stable interval'}"
              + (" ms to first 300 ms window" if delay is not None else ""))
    if report["player"] == "VLCKit":
        audio = samples[-1]
        if not audio["playedAudioBuffers"]:
            raise RuntimeError("VLCKit simulator audio output was inactive")
        print(f"  Audio buffers played={audio['playedAudioBuffers']} lost={audio['lostAudioBuffers']}")


def rendered_samples(trace, track):
    with trace.open() as events:
        for line in events:
            if not line.endswith("\n"):
                break  # The native tracer can still be writing after the app saves its report.
            entry = json.loads(line)
            event = entry["Body"]
            if event.get("mode") == "realtime" and event["id"].startswith(f"{track}/"):
                yield int(entry["Timestamp"]) / 1e9, int(event["pts"]) / 1e9, abs(int(event["drift"])) / 1e6


def check_vlc_output(report, trace, audio_log, stress=False):
    frames = []
    for frame in sorted(rendered_samples(trace, "video")):
        if not frames or frame[1] != frames[-1][1]:
            frames.append(frame)
    times = [frame[0] for frame in frames]
    commands = report["requests"]
    transitions = []
    for i, command in enumerate(commands):
        start = command["uptime"]
        end = commands[i + 1]["uptime"] if i + 1 < len(commands) else start + 2
        left = bisect_left(times, start)
        stop = bisect_left(times, end)
        for j in range(left, stop):
            k = bisect_left(times, times[j] + .25, j + 1, stop)
            if k == stop or times[k] - times[j] > .35 or k - j < 4:
                continue
            pace = (frames[k][1] - frames[j][1]) / (times[k] - times[j])
            if abs(pace - command["rate"]) <= .22:
                transitions.append(round((times[k] - start) * 1000))
                break
        else:
            transitions.append(None)
    print(f"  Rendered video, ms to first 250 ms window: {transitions}", flush=True)

    audio_times = sorted(t for t, _, _ in rendered_samples(trace, "audio"))
    clock_gaps = []
    for i, command in enumerate(commands):
        start = command["uptime"]
        end = commands[i + 1]["uptime"] if i + 1 < len(commands) else start + 2
        left = bisect_left(audio_times, start)
        right = bisect_left(audio_times, end)
        edges = [start, *audio_times[left:right], end]
        clock_gaps.append(round(1000 * max(b - a for a, b in zip(edges, edges[1:]))))
    print(f"  Longest interval without an audio clock report: {clock_gaps} ms", flush=True)
    release_gaps = []
    for i, command in enumerate(commands):
        if command["rate"] != 1:
            continue
        release = command["uptime"]
        end = min(release + 1.5, commands[i + 1]["uptime"]) if i + 1 < len(commands) else release + 1.5
        left = bisect_left(times, release)
        right = bisect_left(times, end)
        boundaries = [times[left - 1] if left else release, *times[left:right], end]
        intervals = [right - left for left, right in zip(boundaries, boundaries[1:])]
        release_gaps.append(round(max(intervals) * 1000))
    print(f"  Longest frame gap after each release: {release_gaps} ms", flush=True)
    if not stress and any(delay is None or delay > 850 for delay in transitions):
        raise RuntimeError("VLC did not render at the requested rates within 850 ms")
    if any(gap > 125 for gap in release_gaps):
        raise RuntimeError("VLC held a video frame for more than 125 ms when restoring normal speed")

    drift = sorted(frame[2] for frame in frames if frame[0] >= commands[0]["uptime"])
    p95_drift = drift[int(.95 * (len(drift) - 1))]
    print(f"  Video drift from the audio clock (p95): {p95_drift:.1f} ms", flush=True)
    if p95_drift > 100:
        raise RuntimeError("VLC video drifted from the audio clock by more than 100 ms at p95")

    log = audio_log.read_text(errors="replace")
    if 'using audio output module "avsamplebuffer"' not in log:
        raise RuntimeError("VLC did not open the AVSampleBuffer audio output")
    if "using clock source: 'audio'" not in log:
        raise RuntimeError("VLC did not use the audio clock")
    events = ("underrun of ", "flushing buffers", "playing silence")
    glitches = {event.strip(): log.count(event) for event in events if event in log}
    lost_buffers = report["samples"][-1]["lostAudioBuffers"]
    if glitches or lost_buffers:
        raise RuntimeError(f"VLC reported audio interruptions: {glitches}, lost buffers={lost_buffers}")
    if any(gap > 150 for gap in clock_gaps):
        raise RuntimeError("VLC lost timely audio clock updates during a rate request")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work_dir", type=Path)
    parser.add_argument("--transport-only", action="store_true", help="Check audio after seeking and resuming.")
    args = parser.parse_args()
    work = args.work_dir.resolve()
    work.mkdir(parents=True, exist_ok=True)
    output = work / "results"
    output.mkdir(exist_ok=True)
    device, boot = simulator()
    failures = []
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), RangeFixture)
    server_thread = None
    try:
        if boot:
            run("xcrun", "simctl", "boot", device)
        app = make_app(work, framework_for_simulator(work))
        fixture = work / "fixture.mkv"
        run("ffmpeg", "-v", "error", "-y", "-i", app / "fixture.mp4", "-c", "copy", fixture)
        server.fixture = fixture.read_bytes()
        server_thread = threading.Thread(target=server.serve_forever, daemon=True)
        server_thread.start()
        uri = f"http://127.0.0.1:{server.server_port}/Videos/fixture/stream.mkv?static=true"
        run("xcrun", "simctl", "bootstatus", device, "-b")
        run("xcrun", "simctl", "install", device, app)
        modes = ("vlc-seek", "vlc-resume")
        if not args.transport_only:
            modes += ("vlc", "vlc-stress", "avkit")
        for mode in modes:
            try:
                print(f"\nRunning {mode}", flush=True)
                report = run_probe(device, mode, output, uri if mode != "avkit" else None)
                if mode in ("vlc-seek", "vlc-resume"):
                    print(report, flush=True)
                    audio = list(rendered_samples(output / f"{mode}-native-clock.jsonl", "audio"))
                    if not any(position >= 12 for _, position, _ in audio):
                        raise RuntimeError("VLC did not report rendering audio at the seek target")
                else:
                    stress = mode == "vlc-stress"
                    summarize(report, 12 if stress else 6)
                    if mode != "avkit":
                        check_vlc_output(
                            report, output / f"{mode}-native-clock.jsonl", output / f"{mode}-native-audio.log", stress,
                        )
            except (RuntimeError, OSError, subprocess.CalledProcessError) as error:
                failures.append(f"{mode}: {error}")
                with (output / f"{mode}-system.log").open("w") as log:
                    try:
                        subprocess.run(["xcrun", "simctl", "spawn", device, "log", "show", "--last", "4m",
                                        "--style", "compact", "--predicate",
                                        f'process == "VlcRateProbe" OR eventMessage CONTAINS "{BUNDLE_ID}"'],
                                       stdout=log, stderr=subprocess.STDOUT, timeout=30, check=False)
                    except subprocess.TimeoutExpired:
                        print(f"Timed out reading {mode} system logs", file=log)
        if failures:
            raise RuntimeError("\n".join(failures))
    finally:
        if server_thread is not None:
            server.shutdown()
            server_thread.join()
        server.server_close()
        if boot:
            subprocess.run(["xcrun", "simctl", "shutdown", device], check=False)


if __name__ == "__main__":
    main()
