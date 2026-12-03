#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$1"
work_dir="$(cd "$1" && pwd)"
wrapper=e596c1935260207d8e5d5c5ff91989576d2381dc
base=f7caf7922478f6cb7f1654b813d0c462d3e86f4a
first_clock_fix=f5142f2391
last_clock_fix=ac7e3410ccd88cd0445b535b825df421fcdeb446

build_dir="$(mktemp -d "$work_dir/vlckit.XXXXXX")"
cd "$build_dir"
git init VLCKit
cd VLCKit
git fetch --depth=1 https://github.com/videolan/vlckit.git "$wrapper"
git checkout --detach FETCH_HEAD

git init libvlc/vlc
git -C libvlc/vlc fetch --depth=30 https://github.com/videolan/vlc.git "$last_clock_fix"
git -C libvlc/vlc diff "$first_clock_fix^" "$last_clock_fix" > "$build_dir/clock-backport.patch"
git -C libvlc/vlc fetch --depth=1 https://github.com/videolan/vlc.git "$base"
git -C libvlc/vlc checkout --detach "$base"
git -C libvlc/vlc -c user.name=VLCKit -c user.email=ci@example.invalid am "$PWD"/libvlc/patches/*.patch
git -C libvlc/vlc apply --index "$build_dir/clock-backport.patch"
git -C libvlc/vlc -c user.name=VLCKit -c user.email=ci@example.invalid commit -m 'Backport the upstream seek and pause clock fixes'
git -C libvlc/vlc apply --index "$script_dir/vlc-rate-clock.patch"
git -C libvlc/vlc -c user.name=VLCKit -c user.email=ci@example.invalid commit -m 'Map render samples to the submitted playback rate'

# Re-anchor video when the first new-rate samples reach the audio renderer.
python3 - <<'PY'
from pathlib import Path

sources = Path("libvlc/vlc/modules/audio_output/apple")
for file, old, new in (
    ("coreaudio_common.c", "TIMING_REPORT_DELAY_TICKS VLC_TICK_FROM_MS(1000)",
                          "TIMING_REPORT_DELAY_TICKS VLC_TICK_FROM_MS(50)"),
    ("avsamplebuffer.m", "const CMTime interval = CMTimeMake(CLOCK_FREQ, CLOCK_FREQ)",
                         "const CMTime interval = CMTimeMake(CLOCK_FREQ / 20, CLOCK_FREQ)"),
):
    source = sources / file
    text = source.read_text()
    assert text.count(old) == 1, file
    source.write_text(text.replace(old, new))
PY
git -C libvlc/vlc -c user.name=VLCKit -c user.email=ci@example.invalid commit -am 'Report Apple audio timing every 50 ms'

# Match the simulator slice to the architecture of this runner.
if [ "$(uname -m)" = arm64 ]; then
    python3 - <<'PY'
from pathlib import Path

source = Path("compileAndBuildVLCKit.sh")
text = source.read_text()
old = 'if [ "$PLATFORM" = "iphonesimulator" ]; then\n                architectures="x86_64 arm64"'
assert text.count(old) == 1
text = text.replace(old, old.replace("x86_64 arm64", "arm64"))
old = '                    buildLibVLC "x86_64" $PLATFORM\n                    buildLibVLC "aarch64" $PLATFORM'
assert text.count(old) == 1
source.write_text(text.replace(old, '                    buildLibVLC "aarch64" $PLATFORM'))
PY
fi

make_prefix="$(brew --prefix make)"
export MAKE="$make_prefix/bin/gmake"
export VLC_PATH="$make_prefix/libexec/gnubin:$PATH"
export PATH="$VLC_PATH"
export GNUMAKEFLAGS=--jobserver-style=fifo
export MAKEFLAGS="-j$(sysctl -n hw.ncpu)"
export ACLOCAL_PATH="$(brew --prefix pkgconf)/share/aclocal${ACLOCAL_PATH:+:$ACLOCAL_PATH}"
./compileAndBuildVLCKit.sh -vfn
test -f build/iOS/VLCKit.xcframework/Info.plist
cp COPYING build/iOS/COPYING.txt
(
    cd build/iOS
    zip -q -r -y "$build_dir/VLCKit.zip" VLCKit.xcframework COPYING.txt
)
mv "$build_dir/VLCKit.zip" "$work_dir/VLCKit.zip"
