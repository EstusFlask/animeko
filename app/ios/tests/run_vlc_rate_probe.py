"""Run the rate sequence on an iOS Simulator with the app's pinned VLCKit."""

import argparse
import hashlib
import json
import platform
import plistlib
import re
import shutil
import subprocess
import time
import urllib.request
import zipfile
from pathlib import Path


TESTS = Path(__file__).resolve().parent
BUNDLE_ID = "org.animeko.vlc-rate-probe"


def run(*args, capture=False):
    result = subprocess.run([str(arg) for arg in args], check=True, text=True, capture_output=capture)
    return result.stdout.strip() if capture else None


def framework_for_simulator(work):
    source = json.loads((TESTS.parent / "podspecs/VLCKit.podspec.json").read_text())["source"]
    archive = work / "VLCKit.zip"
    download = archive
    if not archive.exists():
        download = archive.with_suffix(".part")
        with urllib.request.urlopen(source["http"], timeout=120) as response, download.open("wb") as out:
            shutil.copyfileobj(response, out)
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


def run_probe(device, mode, output):
    data = Path(run("xcrun", "simctl", "get_app_container", device, BUNDLE_ID, "data", capture=True))
    documents = data / "Documents"
    files = ["result.json", "error.txt", "native-audio.log", "native-clock.jsonl"]
    for file in files:
        (documents / file).unlink(missing_ok=True)
    try:
        run("xcrun", "simctl", "launch", "--terminate-running-process",
            f"--stdout={output / f'{mode}-stdout.log'}", f"--stderr={output / f'{mode}-stderr.log'}",
            device, BUNDLE_ID, f"--{mode}")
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


def summarize(report):
    samples = report["samples"]
    commands = report["requests"]
    if len(commands) != 6 or len(samples) < 120:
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work_dir", type=Path)
    args = parser.parse_args()
    work = args.work_dir.resolve()
    work.mkdir(parents=True, exist_ok=True)
    output = work / "results"
    output.mkdir(exist_ok=True)
    device, boot = simulator()
    failures = []
    try:
        if boot:
            run("xcrun", "simctl", "boot", device)
        app = make_app(work, framework_for_simulator(work))
        run("xcrun", "simctl", "bootstatus", device, "-b")
        run("xcrun", "simctl", "install", device, app)
        for mode in ("vlc", "avkit"):
            try:
                summarize(run_probe(device, mode, output))
            except (RuntimeError, subprocess.CalledProcessError) as error:
                failures.append(f"{mode}: {error}")
                with (output / f"{mode}-system.log").open("w") as log:
                    try:
                        subprocess.run(["xcrun", "simctl", "spawn", device, "log", "show", "--last", "4m",
                                        "--style", "compact", "--predicate",
                                        f'process == "VlcRateProbe" OR eventMessage CONTAINS "{BUNDLE_ID}"'],
                                       stdout=log, stderr=subprocess.STDOUT, timeout=30, check=False)
                    except subprocess.TimeoutExpired:
                        print(f"Timed out reading {mode} system logs", file=log)
        vlc_log = output / "vlc-native-audio.log"
        if vlc_log.exists():
            messages = vlc_log.read_text(errors="replace")
            for event in ("underrun of ", "flushing buffers", "playing silence"):
                print(f"VLCKit warning {event.strip()!r}: {messages.count(event)}")
        if failures:
            raise RuntimeError("\n".join(failures))
    finally:
        if boot:
            subprocess.run(["xcrun", "simctl", "shutdown", device], check=False)


if __name__ == "__main__":
    main()
