#!/usr/bin/env bash

set -euo pipefail
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
build_dir=$1
export HOMEBREW_NO_AUTO_UPDATE=1
brew install meson ninja
git clone --depth 1 --branch 1.0.0 https://github.com/mpvkit/MPVKit.git "$build_dir"
cd "$build_dir"
test "$(git rev-parse HEAD)" = 288527dffbc6d3e63cce147fc7b520c64a791603
git clone --depth 1 --branch v0.41.0 https://github.com/mpv-player/mpv.git dist/libmpv-v0.41.0
test "$(git -C dist/libmpv-v0.41.0 rev-parse HEAD)" = 41f6a645068483470267271e1d09966ca3b9f413
for patch in Sources/BuildScripts/patch/libmpv/*.patch; do
  git -C dist/libmpv-v0.41.0 apply "$PWD/$patch"
done
curl --fail --location --retry 3 \
  https://raw.githubusercontent.com/streamyfin/MPVKit/d3d341129f77a5eb5251bd8c68fd1243a0ca1c73/Sources/BuildScripts/patch/libmpv/0004-avfoundation-video-output.patch \
  -o "$PWD/vo-avfoundation.patch"
git -C dist/libmpv-v0.41.0 apply --exclude=video/out/vo.c "$PWD/vo-avfoundation.patch"
python3 - <<'PY'
from pathlib import Path
driver = Path("dist/libmpv-v0.41.0/video/out/vo_avfoundation.m")
driver.write_text("".join(line.rstrip() + "\n" for line in driver.read_text().splitlines()))
PY
git -C dist/libmpv-v0.41.0 apply --unidiff-zero "$script_dir/ios-sample-buffer-stable-composite.patch"
python3 - <<'PY'
from pathlib import Path
module = Path("dist/libmpv-v0.41.0/video/out/vo.c")
source = module.read_text()
declaration = "extern const struct vo_driver video_out_libmpv;"
drivers = "    &video_out_libmpv,"
assert source.count(declaration) == source.count(drivers) == 1
module.write_text(source.replace(declaration, "extern const struct vo_driver video_out_avfoundation;\n" + declaration)
    .replace(drivers, "#if HAVE_VO_AVFOUNDATION\n    &video_out_avfoundation,\n#endif\n" + drivers))
driver = Path("dist/libmpv-v0.41.0/video/out/vo_avfoundation.m")
driver_source = driver.read_text()
additions = {
    "    bool composite_osd;": "    bool composite_osd;\n    bool display_immediately;",
    '    {"composite-osd", OPT_BOOL(composite_osd)},':
        '    {"composite-osd", OPT_BOOL(composite_osd)},\n    {"display-immediately", OPT_BOOL(display_immediately)},',
    "        if (!timebase) {":
        "        // mpv schedules presentation, while AVKit reads the layer clock for transport controls.\n"
        "        if (!timebase || p->display_immediately) {",
}
for before, after in additions.items():
    assert driver_source.count(before) == 1
    driver_source = driver_source.replace(before, after)
driver.write_text(driver_source)
entry = Path("Sources/BuildScripts/XCFrameworkBuild/main.swift")
source = entry.read_text()
original = "try BuildFFMPEG().buildALL()"
assert source.count(original) == 1
entry.write_text(source.replace(original, "try ZipBaseBuild(library: .FFmpeg).buildALL()"))
builder = Path("Sources/BuildScripts/XCFrameworkBuild/base.swift")
source = builder.read_text()
manifest = "        try generatePackageManagerFile()\n"
assert source.count(manifest) == 1
builder.write_text(source.replace(manifest, ""))
PY
ffmpeg_dir=dist/FFmpeg-n8.1.2
mkdir -p "$ffmpeg_dir"
curl --fail --location --retry 3 \
  https://github.com/mpvkit/MPVKit/releases/download/1.0.0/FFmpeg-all.zip -o "$ffmpeg_dir/FFmpeg.zip"
printf '%s  %s\n' edf065ee784591b791afa9d6bbee9106a721966f67b00dd1946d5e1017e08daf "$ffmpeg_dir/FFmpeg.zip" | shasum -a 256 -c
unzip -q "$ffmpeg_dir/FFmpeg.zip" -d "$ffmpeg_dir"
make build platform=ios version=1.0.0
