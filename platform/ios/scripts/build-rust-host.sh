#!/bin/sh
set -eu

# Builds the pure-Rust iOS host and packages it as an unsigned IPA. Unlike
# build-host.sh, this never calls xcodebuild: it builds one Rust executable
# linked against the shared patched SDL2, then assembles HyperHLE.app and the
# IPA with package-rust-host.py.
#
# Usage: build-rust-host.sh [iphoneos|iphonesimulator] [Debug|Release]
# For compatibility, a single Debug/Release argument builds for iphoneos.
#
# The toolchain can be Xcode's command-line tools or a third-party
# Xcode-compatible environment such as iNIX (scripts/cargo-apple/env.sh). The
# Apple SDK and signing identity are still required for device installs.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
REPO=$(CDPATH= cd -- "$ROOT/../.." && pwd)

usage() {
    echo "Usage: $0 [iphoneos|iphonesimulator] [Debug|Release]" >&2
    exit 2
}

SDK=iphoneos
CONFIGURATION=Release
case "${1:-}" in
    iphoneos|iphonesimulator)
        if [ "$#" -gt 2 ]; then
            usage
        fi
        SDK=$1
        CONFIGURATION=${2:-Release}
        ;;
    "")
        ;;
    Debug|Release)
        if [ "$#" -gt 1 ]; then
            usage
        fi
        CONFIGURATION=$1
        ;;
    *)
        usage
        ;;
esac

case "$CONFIGURATION" in
    Debug|Release)
        ;;
    *)
        usage
        ;;
esac

if [ "$SDK" = iphoneos ]; then
    RUST_TARGET=aarch64-apple-ios
else
    case $(uname -m) in
        x86_64) RUST_TARGET=x86_64-apple-ios ;;
        *) RUST_TARGET=aarch64-apple-ios-sim ;;
    esac
fi

DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET:-15.0}
SDL_LIB_DIR="$REPO/build/sdl-shared-$SDK/install/lib"
SDL_DYLIB="$SDL_LIB_DIR/libSDL2-2.0.0.dylib"
APP_OUT="$REPO/build/rust-host-$SDK"
if [ "$SDK" = iphoneos ]; then
    IPA="$REPO/dist/HyperHLE-iOS-rust-unsigned.ipa"
else
    IPA="$REPO/dist/HyperHLE-iOS-rust-simulator-unsigned.ipa"
fi
CARGO_TARGET_DIR="$REPO/build/rust-ios-host"
BOOST_ROOT=${TOUCHHLE_BOOST_ROOT:-"$REPO/vendor/boost"}

# rustup installs into ~/.cargo/bin, which non-login shells often lack.
if ! command -v cargo >/dev/null 2>&1 \
    && [ -x "${CARGO_HOME:-$HOME/.cargo}/bin/cargo" ]; then
    PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
    export PATH
fi

for command in cargo cmake ninja python3 rsync patch shasum; do
    if ! command -v "$command" >/dev/null 2>&1; then
        echo "Missing required command: $command" >&2
        exit 1
    fi
done

for source in vendor/SDL/CMakeLists.txt vendor/dynarmic/CMakeLists.txt \
    vendor/openal-soft/CMakeLists.txt vendor/libxml2/CMakeLists.txt; do
    if [ ! -f "$REPO/$source" ]; then
        echo "Missing $source. Run: git submodule update --init" >&2
        exit 1
    fi
done

if [ ! -d "$BOOST_ROOT/boost" ]; then
    echo "Boost headers were not found at $BOOST_ROOT." >&2
    echo "Extract Boost into vendor/boost or set TOUCHHLE_BOOST_ROOT." >&2
    exit 1
fi
export TOUCHHLE_BOOST_ROOT="$BOOST_ROOT"

# Find the Apple SDK. xcrun works both with Xcode and with iNIX's xcrun
# stand-in; the explicit CARGO_APPLE_SDK_* fallbacks cover an environment that
# only exported iNIX's variables.
if [ -z "${SDKROOT:-}" ]; then
    if command -v xcrun >/dev/null 2>&1; then
        SDKROOT=$(xcrun --sdk "$SDK" --show-sdk-path 2>/dev/null || true)
    fi
fi
if [ -z "${SDKROOT:-}" ]; then
    case "$SDK" in
        iphoneos) SDKROOT=${CARGO_APPLE_SDK_IPHONEOS:-} ;;
        iphonesimulator) SDKROOT=${CARGO_APPLE_SDK_IPHONESIMULATOR:-} ;;
    esac
fi
if [ -z "${SDKROOT:-}" ] || [ ! -d "$SDKROOT" ]; then
    echo "No $SDK SDK found." >&2
    echo "Use Xcode, or an iNIX environment whose xcrun stand-in knows $SDK." >&2
    exit 1
fi
export SDKROOT
export IPHONEOS_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"

if [ -d /Applications/Xcode.app/Contents/Developer ] \
    && [ -z "${DEVELOPER_DIR:-}" ]; then
    DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    export DEVELOPER_DIR
fi

# Build the patched shared SDL2 on first use.
if [ ! -f "$SDL_DYLIB" ]; then
    echo "Shared SDL2 not built yet; building it for $SDK..."
    sh "$ROOT/scripts/build-sdl-shared.sh" "$SDK"
fi
if [ ! -f "$SDL_DYLIB" ]; then
    echo "Shared SDL2 build did not produce $SDL_DYLIB" >&2
    exit 1
fi

# Dynarmic needs the iOS JIT changes that the submodule lacks. Build from a
# patched copy, as build-rust.sh does.
TOUCHHLE_DYNARMIC_DIR=$(sh "$ROOT/scripts/patched-source.sh" \
    "$REPO/vendor/dynarmic" "$ROOT/patches/dynarmic-ios-jit.patch" \
    "$REPO/build/dynarmic-ios-src")
export TOUCHHLE_DYNARMIC_DIR

# CMake sub-builds (Dynarmic, OpenAL Soft, libxml2) and SDL2 use the repo's
# iOS toolchain file. Drop iNIX's target-specific CMake toolchain so the
# cmake crate picks this one; TouchHLEiOS.cmake reads iNIX's
# CC_aarch64_apple_ios and LLVM binutils directly when they are present.
unset CMAKE_TOOLCHAIN_FILE_aarch64_apple_ios 2>/dev/null || true
unset CMAKE_TOOLCHAIN_FILE_aarch64_apple_ios_sim 2>/dev/null || true
unset CMAKE_TOOLCHAIN_FILE_x86_64_apple_ios 2>/dev/null || true
export CMAKE_TOOLCHAIN_FILE="$ROOT/cmake/TouchHLEiOS.cmake"
export CMAKE_GENERATOR=Ninja
export CMAKE="$ROOT/scripts/cmake-ios.sh"
# Keep C/C++ objects built by the cmake crate consistent with the iOS
# deployment target and with fmt's consteval workaround.
CFLAGS="${CFLAGS:-} -ffile-prefix-map=$HOME=/build -fdebug-prefix-map=$HOME=/build"
CXXFLAGS="${CXXFLAGS:-} -DFMT_CONSTEVAL= -ffile-prefix-map=$HOME=/build -fdebug-prefix-map=$HOME=/build"
export CFLAGS CXXFLAGS

# Link the executable against the shared SDL2 and the system frameworks. The
# sdl2 crate already adds several frameworks on iOS; listing them again is
# harmless and matches the frameworks the Xcode host links.
HOST_LINK_ARGS="-C link-arg=-L$SDL_LIB_DIR -C link-arg=-Wl,-rpath,@executable_path/Frameworks --remap-path-prefix=$HOME=/build"
for framework in AVFoundation AudioToolbox CoreAudio CoreBluetooth CoreGraphics \
    CoreHaptics CoreMotion Foundation GameController Metal OpenGLES QuartzCore UIKit; do
    HOST_LINK_ARGS="$HOST_LINK_ARGS -C link-arg=-framework -C link-arg=$framework"
done
HOST_LINK_ARGS="$HOST_LINK_ARGS -C link-arg=-lc++ -C link-arg=-liconv"
export CARGO_TARGET_DIR
case "$RUST_TARGET" in
    aarch64-apple-ios)
        CARGO_TARGET_AARCH64_APPLE_IOS_RUSTFLAGS="$HOST_LINK_ARGS"
        export CARGO_TARGET_AARCH64_APPLE_IOS_RUSTFLAGS
        ;;
    aarch64-apple-ios-sim)
        CARGO_TARGET_AARCH64_APPLE_IOS_SIM_RUSTFLAGS="$HOST_LINK_ARGS"
        export CARGO_TARGET_AARCH64_APPLE_IOS_SIM_RUSTFLAGS
        ;;
    x86_64-apple-ios)
        CARGO_TARGET_X86_64_APPLE_IOS_RUSTFLAGS="$HOST_LINK_ARGS"
        export CARGO_TARGET_X86_64_APPLE_IOS_RUSTFLAGS
        ;;
esac

set -- build \
    --manifest-path "$ROOT/rust-host/Cargo.toml" \
    -p hyperhle-ios-host \
    --bin hyperhle-ios-host \
    --target "$RUST_TARGET"
if [ "$CONFIGURATION" = Release ]; then
    set -- "$@" --release
    PROFILE_DIR=release
else
    PROFILE_DIR=debug
fi

cargo "$@"
HOST_BIN="$CARGO_TARGET_DIR/$RUST_TARGET/$PROFILE_DIR/hyperhle-ios-host"
if [ ! -f "$HOST_BIN" ]; then
    echo "Cargo did not produce $HOST_BIN" >&2
    exit 1
fi

# Follow the repository's release tags when they exist, as build-host.sh does.
version_tag=${HYPERHLE_VERSION:-$(git -C "$REPO" describe --tags --abbrev=0 \
    --match 'v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null || true)}
if [ -n "$version_tag" ]; then
    HYPERHLE_VERSION=${version_tag#v}
    export HYPERHLE_VERSION
fi
build_number=$(git -C "$REPO" rev-list --count HEAD 2>/dev/null || true)
if [ -n "$build_number" ]; then
    HYPERHLE_BUILD_NUMBER=$build_number
    export HYPERHLE_BUILD_NUMBER
fi

python3 "$ROOT/scripts/package-rust-host.py" \
    --binary "$HOST_BIN" \
    --sdl-dylib "$SDL_DYLIB" \
    --platform "$SDK" \
    --output-dir "$APP_OUT" \
    --ipa "$IPA"

# Simulator apps run on the Apple Silicon host as arm64 processes, so macOS
# requires a valid code signature. Ad-hoc signing is enough for simctl.
if [ "$SDK" = iphonesimulator ] && command -v codesign >/dev/null 2>&1; then
    codesign --force --sign - --timestamp=none \
        "$APP_OUT/HyperHLE.app/Frameworks/libSDL2-2.0.0.dylib"
    codesign --force --sign - --timestamp=none "$APP_OUT/HyperHLE.app"
fi
