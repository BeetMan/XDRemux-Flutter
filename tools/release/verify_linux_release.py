#!/usr/bin/env python3
"""Verify Linux release asset names, checksums and bundled app version data."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile


class PackageCheckError(ValueError):
    pass


def expected_linux_files(asset_version):
    base = f"XDRemux-Linux-{asset_version}-x64"
    return [f"{base}.AppImage", f"{base}.tar.gz", f"{base}.sha256"]


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def verify_checksum_file(checksum_path, directory, payload_names):
    lines = [
        line
        for line in Path(checksum_path).read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    found = {}
    problems = []
    for number, line in enumerate(lines, 1):
        match = re.fullmatch(r"([0-9a-f]{64}) [ *](.+)", line)
        if not match:
            problems.append(f"{Path(checksum_path).name}:{number}: malformed checksum line {line!r}")
            continue
        digest, name = match.groups()
        if name in found:
            problems.append(f"{Path(checksum_path).name}: duplicate entry for {name}")
        found[name] = digest
    if set(found) != set(payload_names):
        missing = sorted(set(payload_names) - set(found))
        extra = sorted(set(found) - set(payload_names))
        if missing:
            problems.append(f"checksum manifest is missing entries: {', '.join(missing)}")
        if extra:
            problems.append(f"checksum manifest has unexpected entries: {', '.join(extra)}")
    for name in payload_names:
        if name not in found:
            continue
        actual = sha256_file(Path(directory) / name)
        if actual != found[name]:
            problems.append(
                f"checksum mismatch for {name}: manifest {found[name]}, actual {actual}"
            )
    if problems:
        raise PackageCheckError(
            "Linux checksum verification failed:\n  - " + "\n  - ".join(problems)
        )


def verify_version_data(data, source, package_version, build_number):
    if not isinstance(data, dict):
        raise PackageCheckError(f"{source}: version.json is not a JSON object")
    problems = []
    expected = {
        "version": package_version,
        "build_number": build_number,
    }
    for key, wanted in expected.items():
        actual = data.get(key)
        if str(actual) != wanted:
            problems.append(f"{source}: {key} expected {wanted}, got {actual!r}")
    if problems:
        raise PackageCheckError("Linux packaged version mismatch:\n  - " + "\n  - ".join(problems))
    return {"version": str(data["version"]), "build_number": str(data["build_number"])}


def read_tar_version_data(tar_path, asset_version):
    member = (
        f"XDRemux-Linux-{asset_version}-x64/"
        "bundle/data/flutter_assets/version.json"
    )
    try:
        with tarfile.open(tar_path, "r:gz") as archive:
            try:
                entry = archive.getmember(member)
            except KeyError as error:
                raise PackageCheckError(
                    f"{Path(tar_path).name}: missing bundled version data {member}"
                ) from error
            if not entry.isfile():
                raise PackageCheckError(f"{Path(tar_path).name}: {member} is not a regular file")
            stream = archive.extractfile(entry)
            if stream is None:
                raise PackageCheckError(f"{Path(tar_path).name}: cannot read {member}")
            return json.loads(stream.read().decode("utf-8"))
    except (tarfile.TarError, json.JSONDecodeError, UnicodeDecodeError) as error:
        raise PackageCheckError(f"{Path(tar_path).name}: cannot read {member}: {error}") from error


def read_appimage_version_data(appimage_path):
    """Use the AppImage runtime's own extractor without mounting FUSE."""
    appimage = Path(appimage_path).resolve()
    with tempfile.TemporaryDirectory(prefix="xdremux-appimage-check-") as directory:
        try:
            result = subprocess.run(
                [str(appimage), "--appimage-extract"],
                cwd=directory,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                text=True,
                timeout=180,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise PackageCheckError(
                f"{appimage.name}: could not run AppImage extractor: {error}"
            ) from error
        if result.returncode != 0:
            detail = result.stderr.strip().splitlines()[-1:] or ["no stderr"]
            raise PackageCheckError(
                f"{appimage.name}: AppImage extraction failed with exit {result.returncode}: {detail[0]}"
            )
        version_path = (
            Path(directory) / "squashfs-root/usr/bin/data/flutter_assets/version.json"
        )
        if not version_path.is_file():
            raise PackageCheckError(
                f"{appimage.name}: extracted AppImage has no {version_path.relative_to(directory)}"
            )
        try:
            return json.loads(version_path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, UnicodeDecodeError) as error:
            raise PackageCheckError(f"{appimage.name}: invalid bundled version.json: {error}") from error


def verify_linux_release(
    dist_directory,
    asset_version,
    package_version,
    build_number,
    appimage_version_reader=read_appimage_version_data,
):
    directory = Path(dist_directory)
    if not directory.is_dir():
        raise PackageCheckError(f"Linux artifact directory not found: {directory}")
    expected = expected_linux_files(asset_version)
    entries = sorted(path.name for path in directory.iterdir())
    missing = sorted(set(expected) - set(entries))
    unexpected = sorted(set(entries) - set(expected))
    if missing or unexpected:
        details = []
        if missing:
            details.append("missing: " + ", ".join(missing))
        if unexpected:
            details.append("unexpected: " + ", ".join(unexpected))
        raise PackageCheckError(
            f"Linux release asset list mismatch for version {asset_version}: " + "; ".join(details)
        )
    appimage, tarball, checksum = (directory / name for name in expected)
    verify_checksum_file(checksum, directory, expected[:2])

    tar_data = read_tar_version_data(tarball, asset_version)
    appimage_data = appimage_version_reader(appimage)
    result = {
        "asset_version": asset_version,
        "files": expected,
        "checksums": "pass",
        "tar_gz": verify_version_data(
            tar_data, tarball.name, package_version, build_number
        ),
        "appimage": verify_version_data(
            appimage_data, appimage.name, package_version, build_number
        ),
    }
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dist", required=True)
    parser.add_argument("--asset-version", required=True)
    parser.add_argument("--package-version", required=True)
    parser.add_argument("--build-number", required=True)
    args = parser.parse_args(argv)
    try:
        result = verify_linux_release(
            args.dist,
            args.asset_version,
            args.package_version,
            args.build_number,
        )
    except (PackageCheckError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
