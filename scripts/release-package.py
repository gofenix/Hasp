#!/usr/bin/env python3
"""Build, Developer ID sign, optionally notarize/staple, package, and update Cask for Hasp."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent


def run(command, dry_run=False, capture=False):
    text = " ".join(str(part) for part in command)
    print(f"+ {text}", flush=True)
    if dry_run:
        return ""
    if capture:
        return subprocess.check_output([str(part) for part in command], cwd=ROOT, text=True)
    subprocess.run([str(part) for part in command], cwd=ROOT, check=True)
    return ""


def default_version():
    pbxproj = (ROOT / "Hasp.xcodeproj/project.pbxproj").read_text()
    match = re.search(r"MARKETING_VERSION\s*=\s*([^;]+);", pbxproj)
    return match.group(1).strip() if match else "0.2.0"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(65536):
            digest.update(chunk)
    return digest.hexdigest()


def update_cask(cask_path: Path, version: str, archive_sha256: str, dry_run: bool):
    content = cask_path.read_text()
    updated = re.sub(r'version\s+"[^"]+"', f'version "{version}"', content, count=1)
    updated = re.sub(
        r'sha256\s+(?::no_check|"[0-9a-f]{64}")(?:\s*#.*)?',
        f'sha256 "{archive_sha256}"',
        updated,
        count=1,
    )
    if dry_run:
        print(f"[dry-run] Would update {cask_path} to version={version} sha256={archive_sha256}")
        return
    cask_path.write_text(updated)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", default=default_version(), help="Release version string (without leading v)")
    parser.add_argument("--identity", default="Developer ID Application", help="Code signing identity")
    parser.add_argument("--notary-profile", help="Keychain profile name created with xcrun notarytool store-credentials")
    parser.add_argument("--skip-notarize", action="store_true", help="Skip notarization and stapling even if --notary-profile is supplied")
    parser.add_argument("--output-dir", default="build/release", help="Output directory relative to repo root")
    parser.add_argument("--dry-run", action="store_true", help="Print steps without modifying files or signing")
    options = parser.parse_args()
    version = re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-preview(?:\.[0-9A-Za-z-]+)*)?", options.version)
    if not version:
        parser.error("--version must be X.Y.Z or X.Y.Z-preview with optional dot-separated preview identifiers")
    marketing_version = ".".join(version.groups())

    out_dir = (ROOT / options.output_dir).resolve()
    staging = out_dir / "staging"
    staged_app = staging / "Hasp.app"
    built_app = ROOT / "build/Build/Products/Release/Hasp.app"
    zip_name = f"Hasp-{options.version}-universal.zip"
    zip_path = out_dir / zip_name

    if not options.dry_run:
        if staging.exists():
            shutil.rmtree(staging)
        staging.mkdir(parents=True, exist_ok=True)
        out_dir.mkdir(parents=True, exist_ok=True)
        if zip_path.exists():
            zip_path.unlink()

    run(
        [
            "xcodebuild",
            "-project",
            "Hasp.xcodeproj",
            "-scheme",
            "Hasp",
            "-configuration",
            "Release",
            "-destination",
            "generic/platform=macOS",
            "-derivedDataPath",
            "build",
            "ARCHS=arm64 x86_64",
            "ONLY_ACTIVE_ARCH=NO",
            "CODE_SIGNING_ALLOWED=NO",
            f"MARKETING_VERSION={marketing_version}",
            "build",
        ],
        dry_run=options.dry_run,
    )

    if not options.dry_run:
        if not built_app.exists():
            sys.exit(f"Missing built app at {built_app}")
        run(["ditto", built_app, staged_app])
        info_plist = plistlib.loads((staged_app / "Contents/Info.plist").read_bytes())
        actual_version = info_plist.get("CFBundleShortVersionString")
        if actual_version != marketing_version:
            sys.exit(f"Bundle version mismatch: expected {marketing_version}, found {actual_version!r}")
        profile = staged_app / "Contents/embedded.provisionprofile"
        if profile.exists():
            profile.unlink()
    else:
        run(["ditto", built_app, staged_app], dry_run=True)
        print(f"[dry-run] Would verify CFBundleShortVersionString is {marketing_version} before signing")

    run(
        [
            "codesign",
            "--force",
            "--options",
            "runtime",
            "--timestamp",
            "--entitlements",
            ROOT / "Hasp/Hasp.entitlements",
            "--sign",
            options.identity,
            staged_app,
        ],
        dry_run=options.dry_run,
    )
    run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", staged_app], dry_run=options.dry_run)

    binary = staged_app / "Contents/MacOS/Hasp"
    lipo_info = run(["lipo", "-info", binary], dry_run=options.dry_run, capture=True).strip()
    if not options.dry_run and ("arm64" not in lipo_info or "x86_64" not in lipo_info):
        sys.exit(f"Expected universal arm64 + x86_64 binary, got: {lipo_info}")

    run(["ditto", "-c", "-k", "--keepParent", staged_app, zip_path], dry_run=options.dry_run)

    notarized = False
    if options.notary_profile and not options.skip_notarize:
        run(
            [
                "xcrun",
                "notarytool",
                "submit",
                zip_path,
                "--keychain-profile",
                options.notary_profile,
                "--wait",
            ],
            dry_run=options.dry_run,
        )
        run(["xcrun", "stapler", "staple", staged_app], dry_run=options.dry_run)
        run(["spctl", "--assess", "--type", "execute", "--verbose=4", staged_app], dry_run=options.dry_run)
        if not options.dry_run and zip_path.exists():
            zip_path.unlink()
        run(["ditto", "-c", "-k", "--keepParent", staged_app, zip_path], dry_run=options.dry_run)
        notarized = True

    if options.dry_run:
        update_cask(ROOT / "packaging/homebrew/hasp.rb", options.version, "0" * 64, dry_run=True)
        print("[dry-run] Would write SHA256SUMS.txt and BUILD-INFO.json")
        return

    archive_sha = sha256_file(zip_path)
    (out_dir / "SHA256SUMS.txt").write_text(f"{archive_sha}  {zip_name}\n")

    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    compiler = subprocess.check_output(["xcrun", "swiftc", "--version"], cwd=ROOT, text=True).strip().splitlines()[0]
    build_info = {
        "version": options.version,
        "bundleShortVersion": actual_version,
        "bundleVersion": info_plist.get("CFBundleVersion"),
        "minimumSystemVersion": info_plist.get("LSMinimumSystemVersion"),
        "architectures": ["arm64", "x86_64"],
        "commit": commit,
        "compiler": compiler,
        "developerDirectory": os.environ.get("DEVELOPER_DIR", "system default"),
        "notarized": notarized,
        "archive": zip_name,
        "sha256": archive_sha,
    }
    (out_dir / "BUILD-INFO.json").write_text(json.dumps(build_info, indent=2) + "\n")
    update_cask(ROOT / "packaging/homebrew/hasp.rb", options.version, archive_sha, dry_run=False)
    print(f"Release package ready: {zip_path} (sha256={archive_sha}, notarized={notarized})")


if __name__ == "__main__":
    main()
