#!/usr/bin/env python3
"""Assemble HyperHLE.app and its unsigned IPA for the pure-Rust iOS host.

Only uses the Python standard library. It does not use xcodebuild, actool or
any asset-catalog compiler: icons are copied as legacy PNG files declared in
Info.plist, and the app is zipped directly into an IPA.
"""

from __future__ import annotations

import argparse
import os
import plistlib
import re
import shutil
import struct
import sys
import zipfile
import zlib
from pathlib import Path

IOS_DIR = Path(__file__).resolve().parent.parent
REPO = IOS_DIR.parent.parent

APP_NAME = "HyperHLE"
DYLIB_NAME = "libSDL2-2.0.0.dylib"

# Base names go in CFBundleIconFiles. iOS adds @2x/@3x (or no suffix for 1x).
ICON_BASE_NAMES = [
    "AppIcon20x20",
    "AppIcon29x29",
    "AppIcon40x40",
    "AppIcon60x60",
    "AppIcon76x76",
    "AppIcon83.5x83.5",
]

# Every icon variant is required, with its exact pixel size. They are
# generated from the existing 1024x1024 app icon so the repository does not
# need binary copies of every size.
ICON_VARIANTS = {
    "AppIcon20x20.png": 20,
    "AppIcon20x20@2x.png": 40,
    "AppIcon20x20@3x.png": 60,
    "AppIcon29x29.png": 29,
    "AppIcon29x29@2x.png": 58,
    "AppIcon29x29@3x.png": 87,
    "AppIcon40x40.png": 40,
    "AppIcon40x40@2x.png": 80,
    "AppIcon40x40@3x.png": 120,
    "AppIcon60x60@2x.png": 120,
    "AppIcon60x60@3x.png": 180,
    "AppIcon76x76.png": 76,
    "AppIcon76x76@2x.png": 152,
    "AppIcon83.5x83.5@2x.png": 167,
}

RESOURCE_DIRS = ("HyperHLE_dylibs", "HyperHLE_fonts")
RESOURCE_FILES = ("HyperHLE_default_options.txt", "HyperHLE_default_wallpaper.png")

MH_EXECUTE = 2
MH_DYLIB = 6
CPU_TYPE_X86_64 = 0x01000007
CPU_TYPE_ARM64 = 0x0100000C
CPU_NAMES = {CPU_TYPE_ARM64: "arm64", CPU_TYPE_X86_64: "x86_64"}


def read_xcconfig(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("//") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        # Settings with conditions, e.g. RUST_LIB_DIR[config=...], are not
        # needed here.
        if "[" in key:
            continue
        values[key] = value.strip()
    return values


def macho_info(path: Path, label: str) -> tuple[int, int]:
    """Return the Mach-O file type and CPU type of a thin 64-bit binary."""
    with path.open("rb") as file:
        header = file.read(32)
    if len(header) < 32:
        raise ValueError(f"{label} is too small to be a Mach-O file: {path}")
    magic = struct.unpack_from("<I", header, 0)[0]
    if magic != 0xFEEDFACF:
        if magic in (0xCAFEBABE, 0xBEBAFECA):
            raise ValueError(f"{label} is a fat Mach-O; expected a thin binary: {path}")
        raise ValueError(f"{label} is not a 64-bit little-endian Mach-O file: {path}")
    cputype, _cpusubtype, filetype = struct.unpack_from("<III", header, 4)
    return filetype, cputype


def png_dimensions(path: Path) -> tuple[int, int]:
    with path.open("rb") as file:
        header = file.read(24)
    if len(header) < 24 or header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
        raise ValueError(f"not a PNG file: {path}")
    return struct.unpack(">II", header[16:24])


def read_png_rgb(path: Path) -> tuple[int, int, list[bytes]]:
    """Decode an 8-bit RGB, non-interlaced PNG into unfiltered rows."""
    data = path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"not a PNG file: {path}")
    position = 8
    width = height = None
    idat = bytearray()
    while position + 12 <= len(data):
        length = struct.unpack_from(">I", data, position)[0]
        chunk_type = data[position + 4 : position + 8]
        payload = data[position + 8 : position + 8 + length]
        position += 12 + length
        if chunk_type == b"IHDR":
            (
                width,
                height,
                bit_depth,
                color_type,
                compression,
                filter_method,
                interlace,
            ) = struct.unpack(">IIBBBBB", payload)
            if (bit_depth, color_type, compression, filter_method, interlace) != (
                8,
                2,
                0,
                0,
                0,
            ):
                raise ValueError(
                    f"app icon must be an 8-bit RGB non-interlaced PNG: {path}"
                )
        elif chunk_type == b"IDAT":
            idat.extend(payload)
        elif chunk_type == b"IEND":
            break
    if width is None or height is None:
        raise ValueError(f"PNG has no IHDR chunk: {path}")

    raw = zlib.decompress(bytes(idat))
    stride = width * 3
    if len(raw) != (stride + 1) * height:
        raise ValueError(f"PNG image data has the wrong size: {path}")
    rows: list[bytes] = []
    previous = bytearray(stride)
    offset = 0
    for _ in range(height):
        filter_type = raw[offset]
        offset += 1
        row = bytearray(raw[offset : offset + stride])
        offset += stride
        if filter_type == 0:
            pass
        elif filter_type == 1:
            for i in range(3, stride):
                row[i] = (row[i] + row[i - 3]) & 0xFF
        elif filter_type == 2:
            for i in range(stride):
                row[i] = (row[i] + previous[i]) & 0xFF
        elif filter_type == 3:
            for i in range(stride):
                left = row[i - 3] if i >= 3 else 0
                row[i] = (row[i] + ((left + previous[i]) >> 1)) & 0xFF
        elif filter_type == 4:
            for i in range(stride):
                left = row[i - 3] if i >= 3 else 0
                above = previous[i]
                upper_left = previous[i - 3] if i >= 3 else 0
                estimate = left + above - upper_left
                distance_left = abs(estimate - left)
                distance_above = abs(estimate - above)
                distance_upper_left = abs(estimate - upper_left)
                if distance_left <= distance_above and distance_left <= distance_upper_left:
                    predictor = left
                elif distance_above <= distance_upper_left:
                    predictor = above
                else:
                    predictor = upper_left
                row[i] = (row[i] + predictor) & 0xFF
        else:
            raise ValueError(f"unsupported PNG filter {filter_type}: {path}")
        rows.append(bytes(row))
        previous = row
    return width, height, rows


def resize_spans(source_length: int, target_length: int) -> list[list[tuple[int, float]]]:
    """Area-average weights from source pixels to each target pixel."""
    scale = source_length / target_length
    spans: list[list[tuple[int, float]]] = []
    for target in range(target_length):
        start = target * scale
        end = (target + 1) * scale
        weights = []
        source = int(start)
        while source < end and source < source_length:
            overlap = min(end, source + 1) - max(start, source)
            if overlap > 0:
                weights.append((source, overlap))
            source += 1
        spans.append(weights)
    return spans


def resize_png_rgb(
    width: int, height: int, rows: list[bytes], size: int
) -> bytes:
    if width < size or height < size:
        raise ValueError(f"cannot upscale {width}x{height} app icon to {size}x{size}")
    x_spans = resize_spans(width, size)
    y_spans = resize_spans(height, size)
    x_scale = width / size
    y_scale = height / size

    # Horizontal pass first, keeping floating-point values for the vertical pass.
    horizontal: list[list[float]] = []
    for row in rows:
        resized_row: list[float] = []
        for weights in x_spans:
            red = green = blue = 0.0
            for source_x, weight in weights:
                index = source_x * 3
                red += row[index] * weight
                green += row[index + 1] * weight
                blue += row[index + 2] * weight
            resized_row.extend((red / x_scale, green / x_scale, blue / x_scale))
        horizontal.append(resized_row)

    pixels = bytearray(size * size * 3)
    offset = 0
    for weights in y_spans:
        for target_x in range(size):
            index = target_x * 3
            red = green = blue = 0.0
            for source_y, weight in weights:
                row = horizontal[source_y]
                red += row[index] * weight
                green += row[index + 1] * weight
                blue += row[index + 2] * weight
            for value in (red / y_scale, green / y_scale, blue / y_scale):
                pixels[offset] = max(0, min(255, int(value + 0.5)))
                offset += 1
    return bytes(pixels)


def encode_png_rgb(width: int, height: int, pixels: bytes) -> bytes:
    stride = width * 3
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        raw.extend(pixels[y * stride : (y + 1) * stride])

    def chunk(chunk_type: bytes, payload: bytes) -> bytes:
        return (
            struct.pack(">I", len(payload))
            + chunk_type
            + payload
            + struct.pack(">I", zlib.crc32(chunk_type + payload) & 0xFFFFFFFF)
        )

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", header)
        + chunk(b"IDAT", zlib.compress(bytes(raw), 9))
        + chunk(b"IEND", b"")
    )


def make_info_plist(xcconfig: dict[str, str], platform: str) -> bytes:
    variables = {
        "PRODUCT_NAME": APP_NAME,
        "EXECUTABLE_NAME": APP_NAME,
        "PRODUCT_BUNDLE_IDENTIFIER": os.environ.get("HYPERHLE_BUNDLE_ID")
        or xcconfig.get("PRODUCT_BUNDLE_IDENTIFIER", "com.klugklug.hyperhle"),
        "MARKETING_VERSION": os.environ.get("HYPERHLE_VERSION")
        or xcconfig.get("MARKETING_VERSION", "1.0.0"),
        "CURRENT_PROJECT_VERSION": os.environ.get("HYPERHLE_BUILD_NUMBER")
        or xcconfig.get("CURRENT_PROJECT_VERSION", "1"),
        "DEVELOPMENT_LANGUAGE": "en",
    }

    raw_plist = (IOS_DIR / "Config" / "Info.plist").read_text(encoding="utf-8")

    def replace_variable(match: re.Match[str]) -> str:
        name = match.group(1)
        if name not in variables:
            raise ValueError(f"unknown Xcode variable $({name}) in Config/Info.plist")
        return variables[name]

    expanded = re.sub(r"\$\(([A-Za-z0-9_]+)\)", replace_variable, raw_plist)
    if "$(" in expanded:
        raise ValueError("Config/Info.plist still has an unexpanded Xcode variable")

    info = plistlib.loads(expanded.encode("utf-8"))
    if not isinstance(info, dict):
        raise ValueError("Config/Info.plist did not expand to a dictionary")

    # Xcode normally adds these from the target's build settings.
    supported_platform = "iPhoneOS" if platform == "iphoneos" else "iPhoneSimulator"
    info["CFBundleSupportedPlatforms"] = [supported_platform]
    info["MinimumOSVersion"] = xcconfig.get("IPHONEOS_DEPLOYMENT_TARGET", "15.0")
    info["UIDeviceFamily"] = [
        int(part.strip())
        for part in xcconfig.get("TARGETED_DEVICE_FAMILY", "1,2").split(",")
        if part.strip()
    ]

    # We ship PNG files directly instead of a compiled Assets.car, so use the
    # legacy CFBundleIconFiles lookup and omit CFBundleIconName.
    primary_icon = {"CFBundleIconFiles": list(ICON_BASE_NAMES)}
    info["CFBundleIcons"] = {"CFBundlePrimaryIcon": primary_icon}
    info["CFBundleIcons~ipad"] = {
        "CFBundlePrimaryIcon": {"CFBundleIconFiles": list(ICON_BASE_NAMES)}
    }
    info.pop("CFBundleIconName", None)
    info.pop("CFBundleIconFiles", None)

    return plistlib.dumps(info, fmt=plistlib.FMT_XML, sort_keys=False)


def copy_resources(app_dir: Path) -> None:
    for name in RESOURCE_DIRS:
        source = REPO / name
        if not source.is_dir():
            raise ValueError(f"missing resource directory: {source}")
        shutil.copytree(source, app_dir / name)
    for name in RESOURCE_FILES:
        source = REPO / name
        if not source.is_file():
            raise ValueError(f"missing resource file: {source}")
        shutil.copy2(source, app_dir / name)


def copy_icons(app_dir: Path) -> None:
    source = IOS_DIR / "Assets.xcassets" / "AppIcon.appiconset" / "AppIcon.png"
    if not source.is_file():
        raise ValueError(f"missing app icon source: {source}")
    width, height, rows = read_png_rgb(source)
    if width != height:
        raise ValueError(f"app icon must be square: {source} is {width}x{height}")
    resized: dict[int, bytes] = {}
    for name, expected_size in ICON_VARIANTS.items():
        if expected_size not in resized:
            resized[expected_size] = encode_png_rgb(
                expected_size,
                expected_size,
                resize_png_rgb(width, height, rows, expected_size),
            )
        destination = app_dir / name
        destination.write_bytes(resized[expected_size])
        if png_dimensions(destination) != (expected_size, expected_size):
            raise ValueError(f"generated icon {name} has the wrong size")


def write_ipa(app_dir: Path, ipa_path: Path) -> None:
    ipa_path.parent.mkdir(parents=True, exist_ok=True)
    temporary = ipa_path.with_name(ipa_path.name + ".tmp")
    if temporary.exists():
        temporary.unlink()
    with zipfile.ZipFile(
        temporary, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6
    ) as archive:
        for path in sorted(app_dir.rglob("*")):
            if not path.is_file():
                continue
            relative = path.relative_to(app_dir).as_posix()
            archive.write(path, f"Payload/{APP_NAME}.app/{relative}")
    temporary.replace(ipa_path)


def verify_ipa(ipa_path: Path) -> None:
    expected_entries = (
        f"Payload/{APP_NAME}.app/{APP_NAME}",
        f"Payload/{APP_NAME}.app/Info.plist",
        f"Payload/{APP_NAME}.app/Frameworks/{DYLIB_NAME}",
    )
    with zipfile.ZipFile(ipa_path) as archive:
        names = set(archive.namelist())
        missing = [name for name in expected_entries if name not in names]
        if missing:
            raise ValueError(f"IPA is missing entries: {', '.join(missing)}")
        executable_mode = archive.getinfo(expected_entries[0]).external_attr >> 16
        if not executable_mode & 0o111:
            raise ValueError("the app executable in the IPA is not executable")
        info = plistlib.loads(archive.read(expected_entries[1]))
    if info.get("CFBundleExecutable") != APP_NAME:
        raise ValueError("Info.plist CFBundleExecutable does not match the executable")
    if info.get("CFBundleIdentifier") == "$(PRODUCT_BUNDLE_IDENTIFIER)":
        raise ValueError("Info.plist bundle identifier was not expanded")


def build(
    binary: Path,
    sdl_dylib: Path,
    output_dir: Path,
    ipa_path: Path,
    platform: str,
) -> None:
    if not binary.is_file():
        raise ValueError(f"built host binary not found: {binary}")
    if not sdl_dylib.is_file():
        raise ValueError(f"shared SDL2 library not found: {sdl_dylib}")
    binary_type, binary_cpu = macho_info(binary, "host binary")
    sdl_type, sdl_cpu = macho_info(sdl_dylib, "SDL2 library")
    if binary_type != MH_EXECUTE:
        raise ValueError(f"host binary is not a Mach-O executable: {binary}")
    if sdl_type != MH_DYLIB:
        raise ValueError(f"SDL2 library is not a Mach-O dynamic library: {sdl_dylib}")
    if platform == "iphoneos":
        if binary_cpu != CPU_TYPE_ARM64:
            raise ValueError(f"device host binary is not arm64: {binary}")
    elif binary_cpu not in (CPU_TYPE_ARM64, CPU_TYPE_X86_64):
        raise ValueError(f"simulator host binary has an unsupported CPU type: {binary}")
    if binary_cpu != sdl_cpu:
        raise ValueError(
            "host binary and SDL2 library use different architectures: "
            f"{CPU_NAMES.get(binary_cpu, hex(binary_cpu))} and "
            f"{CPU_NAMES.get(sdl_cpu, hex(sdl_cpu))}"
        )

    xcconfig = read_xcconfig(IOS_DIR / "Config" / "Build.xcconfig")
    info_plist = make_info_plist(xcconfig, platform)

    app_dir = output_dir / f"{APP_NAME}.app"
    if app_dir.exists():
        shutil.rmtree(app_dir)
    frameworks_dir = app_dir / "Frameworks"
    frameworks_dir.mkdir(parents=True)

    executable_path = app_dir / APP_NAME
    shutil.copy2(binary, executable_path)
    executable_path.chmod(0o755)
    shutil.copy2(sdl_dylib, frameworks_dir / DYLIB_NAME)
    (frameworks_dir / DYLIB_NAME).chmod(0o755)

    copy_icons(app_dir)
    copy_resources(app_dir)
    (app_dir / "Info.plist").write_bytes(info_plist)

    write_ipa(app_dir, ipa_path)
    verify_ipa(ipa_path)

    print(f"App bundle: {app_dir}")
    print(f"Unsigned IPA: {ipa_path}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path, help="built Rust host executable")
    parser.add_argument("--sdl-dylib", required=True, type=Path, help="shared libSDL2 dylib")
    parser.add_argument("--output-dir", required=True, type=Path, help="where to put HyperHLE.app")
    parser.add_argument("--ipa", required=True, type=Path, help="path for the unsigned IPA")
    parser.add_argument(
        "--platform",
        choices=("iphoneos", "iphonesimulator"),
        default="iphoneos",
        help="Apple platform the binaries were built for",
    )
    args = parser.parse_args()

    try:
        build(
            args.binary,
            args.sdl_dylib,
            args.output_dir,
            args.ipa,
            args.platform,
        )
    except (OSError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
