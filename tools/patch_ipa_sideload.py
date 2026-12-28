#!/usr/bin/env python3
"""
Patch an unsigned/fake-signed Monolith (Nagram-iOS / Telegram-iOS) IPA for Feather sideloading.

Actions:
  1. Optionally copy zxPluginsInject.dylib + sideloadFixerLol.dylib into Payload/<App>.app/Frameworks/.
  2. Inject @rpath/zxPluginsInject.dylib and @rpath/sideloadFixerLol.dylib into the main executable
     via LC_LOAD_DYLIB (idempotent).
  3. Inject @rpath/zxPluginsInject.dylib into every PlugIns/*.appex executable (idempotent),
     preserving App Group access across Team ID re-signing in Feather (NSE/NCE/Share/etc.).
  4. Strip _CodeSignature directories from the main app and all .appex bundles so Feather signs cleanly.
  5. Verify and print a structured audit summary (bundle ID, version, extensions, LC_LOAD_DYLIB, SHA-256).
  6. Repack with ZIP_DEFLATED preserving POSIX file modes (external_attr).
"""

from __future__ import annotations

import argparse
import hashlib
import os
import plistlib
import shutil
import stat
import sys
import tempfile
import zipfile
from pathlib import Path
from typing import Iterable

try:
    import lief
except ImportError as exc:
    raise SystemExit(
        "ERROR: Python package 'lief' is required. Install with: pip install lief"
    ) from exc


REQUIRED_EXTENSIONS = (
    "NotificationServiceExtensionv1.appex",
    "NotificationContentExtension.appex",
)

EXPECTED_DYLIB_SHA256 = {
    "zxPluginsInject.dylib": "cd903ea15657cbd356398adcb60c8872c41c29b69acc1a5dfb78a49d6e75dea5",
    "sideloadFixerLol.dylib": "d6deb84a6694ab03819b0f1392886bd962c2f6a72ed0dc36e497dd1a8a3e35f5",
}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def extract_zip_preserving_attrs(zip_path: Path, dest: Path) -> dict[str, int]:
    """Extract zip while restoring Unix permission bits and recording external_attr."""
    attrs: dict[str, int] = {}
    with zipfile.ZipFile(zip_path, "r") as zf:
        for info in zf.infolist():
            norm_name = info.filename.replace("\\", "/")
            attrs[norm_name] = info.external_attr
            target = dest / norm_name
            if info.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            mode = (info.external_attr >> 16) & 0o170000
            if mode == stat.S_IFLNK:
                link_target = zf.read(info.filename).decode("utf-8")
                if target.exists() or target.is_symlink():
                    target.unlink()
                os.symlink(link_target, target)
            else:
                with zf.open(info, "r") as src, target.open("wb") as dst:
                    shutil.copyfileobj(src, dst)
                perm = (info.external_attr >> 16) & 0o7777
                if perm:
                    try:
                        os.chmod(target, perm)
                    except OSError:
                        pass
    return attrs


def load_plist(path: Path) -> dict:
    with path.open("rb") as f:
        return plistlib.load(f)


def list_macho_binaries(macho_path: Path) -> list:
    parsed = lief.MachO.parse(str(macho_path))
    if parsed is None or len(parsed) == 0:
        raise RuntimeError(f"Failed to parse Mach-O binary: {macho_path}")
    return list(parsed)


def get_load_dylibs(macho_path: Path) -> list[str]:
    fat = lief.MachO.parse(str(macho_path))
    if fat is None or len(fat) == 0:
        return []
    libs: list[str] = []
    for lib in fat[0].libraries:
        if lib.name not in libs:
            libs.append(lib.name)
    return libs


def inject_load_dylibs(macho_path: Path, dylib_names: Iterable[str]) -> list[str]:
    """Add missing @rpath/<dylib> LC_LOAD_DYLIB entries to thin or fat Mach-O."""
    fat = lief.MachO.parse(str(macho_path))
    if fat is None or len(fat) == 0:
        raise RuntimeError(f"Failed to parse Mach-O binary: {macho_path}")

    added: list[str] = []
    changed = False
    for binary in fat:
        existing = {lib.name for lib in binary.libraries}
        for name in dylib_names:
            install_name = name if name.startswith("@") else f"@rpath/{name}"
            if install_name not in existing:
                binary.add_library(install_name)
                if install_name not in added:
                    added.append(install_name)
                changed = True

    if changed:
        orig_mode = stat.S_IMODE(os.stat(macho_path).st_mode)
        tmp_path = macho_path.with_suffix(macho_path.suffix + ".tmp_lief")
        fat.write(str(tmp_path))
        os.chmod(tmp_path, orig_mode | 0o111)
        os.replace(tmp_path, macho_path)

    return added


def remove_code_signatures(app_dir: Path) -> int:
    removed = 0
    for sig_dir in sorted(app_dir.rglob("_CodeSignature")):
        if sig_dir.is_dir():
            shutil.rmtree(sig_dir)
            removed += 1
    return removed


def remove_embedded_profiles(app_dir: Path) -> int:
    removed = 0
    for prov_file in sorted(app_dir.rglob("*.mobileprovision")):
        if prov_file.is_file() or prov_file.is_symlink():
            prov_file.unlink()
            removed += 1
    return removed


def repack_ipa(payload_root: Path, output_ipa: Path, orig_attrs: dict[str, int]) -> None:
    output_ipa.parent.mkdir(parents=True, exist_ok=True)
    if output_ipa.exists():
        output_ipa.unlink()

    with zipfile.ZipFile(output_ipa, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        for root, dirs, files in os.walk(payload_root, followlinks=False):
            dirs.sort()
            files.sort()
            root_path = Path(root)

            # Preserve symlinked directories if any exist.
            for d in list(dirs):
                dp = root_path / d
                if dp.is_symlink():
                    rel = dp.relative_to(payload_root).as_posix()
                    zi = zipfile.ZipInfo(rel)
                    zi.create_system = 3
                    zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                    zf.writestr(zi, os.readlink(dp))
                    dirs.remove(d)

            for fname in files:
                fp = root_path / fname
                rel = fp.relative_to(payload_root).as_posix()
                if fp.is_symlink():
                    zi = zipfile.ZipInfo(rel)
                    zi.create_system = 3
                    zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                    zf.writestr(zi, os.readlink(fp))
                    continue

                if rel in orig_attrs and orig_attrs[rel]:
                    ext_attr = orig_attrs[rel]
                else:
                    mode = stat.S_IMODE(os.stat(fp).st_mode)
                    if mode == 0:
                        mode = 0o644
                    ext_attr = (stat.S_IFREG | mode) << 16

                zi = zipfile.ZipInfo(rel)
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.create_system = 3
                zi.external_attr = ext_attr
                with fp.open("rb") as src:
                    zf.writestr(zi, src.read(), compress_type=zipfile.ZIP_DEFLATED)


def main() -> int:
    parser = argparse.ArgumentParser(description="Patch Monolith IPA for Feather sideloading")
    parser.add_argument("--input", required=True, help="Path to raw built IPA")
    parser.add_argument("--output", required=True, help="Path to patched output IPA")
    parser.add_argument(
        "--sideload-dir",
        default="tools/sideload",
        help="Directory containing zxPluginsInject.dylib and sideloadFixerLol.dylib",
    )
    parser.add_argument(
        "--no-inject",
        action="store_true",
        help="Skip copying/injecting sideload dylibs (only strip _CodeSignature and audit)",
    )
    args = parser.parse_args()

    input_ipa = Path(args.input).resolve()
    output_ipa = Path(args.output).resolve()
    sideload_dir = Path(args.sideload_dir).resolve()

    if not input_ipa.is_file():
        print(f"ERROR: Input IPA not found: {input_ipa}", file=sys.stderr)
        return 1

    if not args.no_inject:
        for dylib_name, expected_sha in EXPECTED_DYLIB_SHA256.items():
            dylib_path = sideload_dir / dylib_name
            if not dylib_path.is_file():
                print(f"ERROR: Missing sideload dylib: {dylib_path}", file=sys.stderr)
                return 1
            actual_sha = sha256_file(dylib_path)
            if actual_sha != expected_sha:
                print(
                    f"WARNING: SHA-256 mismatch for {dylib_name}: {actual_sha} != {expected_sha}",
                    file=sys.stderr,
                )

    with tempfile.TemporaryDirectory(prefix="monolith_patch_") as tmp:
        work = Path(tmp)
        print(f"[patch] Extracting {input_ipa} ...")
        orig_attrs = extract_zip_preserving_attrs(input_ipa, work)

        payload_dir = work / "Payload"
        apps = sorted(payload_dir.glob("*.app")) if payload_dir.is_dir() else []
        if len(apps) != 1:
            print(f"ERROR: Expected exactly 1 .app in Payload/, found: {apps}", file=sys.stderr)
            return 1
        app_dir = apps[0]

        app_plist = load_plist(app_dir / "Info.plist")
        exe_name = app_plist["CFBundleExecutable"]
        exe_path = app_dir / exe_name
        if not exe_path.is_file():
            print(f"ERROR: Main executable not found: {exe_path}", file=sys.stderr)
            return 1

        frameworks_dir = app_dir / "Frameworks"
        frameworks_dir.mkdir(parents=True, exist_ok=True)

        if not args.no_inject:
            for dylib_name in ("zxPluginsInject.dylib", "sideloadFixerLol.dylib"):
                src = sideload_dir / dylib_name
                dst = frameworks_dir / dylib_name
                shutil.copy2(src, dst)
                os.chmod(dst, 0o755)
                print(f"[patch] Copied {dylib_name} -> Frameworks/{dylib_name}")

            added_main = inject_load_dylibs(
                exe_path,
                ["@rpath/zxPluginsInject.dylib", "@rpath/sideloadFixerLol.dylib"],
            )
            print(f"[patch] Main executable ({exe_name}) added LC_LOAD_DYLIB: {added_main or ['(already present)']}")

        # Enumerate and patch PlugIns/*.appex
        plugins_dir = app_dir / "PlugIns"
        appex_dirs = sorted(plugins_dir.glob("*.appex")) if plugins_dir.is_dir() else []
        appex_names = {p.name for p in appex_dirs}
        missing_ext = [req for req in REQUIRED_EXTENSIONS if req not in appex_names]
        if missing_ext:
            print(
                f"ERROR: Required notification extensions missing from PlugIns/: {missing_ext}",
                file=sys.stderr,
            )
            return 1

        ext_summary: list[tuple[str, str, list[str]]] = []
        for appex in appex_dirs:
            eplist = load_plist(appex / "Info.plist")
            e_id = eplist.get("CFBundleIdentifier", "?")
            e_exe = eplist.get("CFBundleExecutable", "")
            e_path = appex / e_exe
            if not e_path.is_file():
                print(f"ERROR: Extension executable missing: {e_path}", file=sys.stderr)
                return 1
            if not args.no_inject:
                inject_load_dylibs(e_path, ["@rpath/zxPluginsInject.dylib"])
            libs = [
                lib
                for lib in get_load_dylibs(e_path)
                if "zxPluginsInject" in lib or "sideloadFixerLol" in lib
            ]
            ext_summary.append((appex.name, e_id, libs))

        removed_sigs = remove_code_signatures(app_dir)
        print(f"[patch] Removed {removed_sigs} _CodeSignature directories")
        removed_profiles = remove_embedded_profiles(app_dir)
        print(f"[patch] Removed {removed_profiles} embedded.mobileprovision files")
        remaining_profiles = sorted(p.relative_to(app_dir).as_posix() for p in app_dir.rglob("*.mobileprovision"))
        assert len(remaining_profiles) == 0, f"Unexpected embedded profiles left: {remaining_profiles}"

        # Audit output
        main_sideload_libs = [
            lib
            for lib in get_load_dylibs(exe_path)
            if "zxPluginsInject" in lib or "sideloadFixerLol" in lib
        ]
        print("\n=== MONOLITH IPA AUDIT ===")
        print(f"App bundle         : {app_dir.name}")
        print(f"CFBundleIdentifier : {app_plist.get('CFBundleIdentifier', '?')}")
        print(f"CFBundleDisplayName: {app_plist.get('CFBundleDisplayName', app_plist.get('CFBundleName', '?'))}")
        print(f"CFBundleShortVer   : {app_plist.get('CFBundleShortVersionString', '?')}")
        print(f"CFBundleVersion    : {app_plist.get('CFBundleVersion', '?')}")
        print(f"MinimumOSVersion   : {app_plist.get('MinimumOSVersion', '?')}")
        print(f"Embedded profiles  : {len(remaining_profiles)}")
        print(f"Main inject dylibs : {main_sideload_libs}")
        print(f"Extensions ({len(ext_summary)}):")
        for name, eid, libs in ext_summary:
            print(f"  - {name} ({eid}) -> {libs}")

        if not args.no_inject:
            assert "@rpath/zxPluginsInject.dylib" in main_sideload_libs, "zxPluginsInject missing in main exe"
            assert "@rpath/sideloadFixerLol.dylib" in main_sideload_libs, "sideloadFixerLol missing in main exe"
            for name, _, libs in ext_summary:
                assert "@rpath/zxPluginsInject.dylib" in libs, f"zxPluginsInject missing in {name}"

        print(f"\n[patch] Repacking -> {output_ipa} ...")
        repack_ipa(work, output_ipa, orig_attrs)

    size = output_ipa.stat().st_size
    digest = sha256_file(output_ipa)
    print(f"Output IPA size    : {size:,} bytes")
    print(f"Output IPA SHA-256 : {digest}")
    print("=== AUDIT PASS ===")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
