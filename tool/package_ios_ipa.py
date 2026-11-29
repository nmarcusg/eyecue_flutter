#!/usr/bin/env python3
"""Package an unsigned Flutter iOS .app directory as a standard .ipa archive."""

from __future__ import annotations

import argparse
import os
import plistlib
import stat
import tempfile
import zipfile
from pathlib import Path


def add_app_tree(archive: zipfile.ZipFile, app: Path) -> None:
    root_name = f"Payload/{app.name}"
    for directory, child_dirs, files in os.walk(app, followlinks=False):
        current = Path(directory)
        relative = current.relative_to(app)
        archive_dir = Path(root_name) / relative
        if relative.parts:
            add_directory(archive, archive_dir.as_posix())

        # os.walk reports symlinked directories in child_dirs. Store them as
        # symlinks and keep them out of traversal, matching ZIP's Unix mode.
        traversed = []
        for name in child_dirs:
            path = current / name
            if path.is_symlink():
                add_symlink(archive, (archive_dir / name).as_posix(), path)
            else:
                traversed.append(name)
        child_dirs[:] = traversed

        for name in files:
            path = current / name
            member = (archive_dir / name).as_posix()
            if path.is_symlink():
                add_symlink(archive, member, path)
            elif path.is_file():
                info = zipfile.ZipInfo.from_file(path, member)
                info.compress_type = zipfile.ZIP_DEFLATED
                with path.open("rb") as source:
                    archive.writestr(info, source.read())


def add_directory(archive: zipfile.ZipFile, member: str) -> None:
    info = zipfile.ZipInfo(member.rstrip("/") + "/")
    info.create_system = 3
    info.external_attr = (stat.S_IFDIR | 0o755) << 16
    archive.writestr(info, b"")


def add_symlink(archive: zipfile.ZipFile, member: str, path: Path) -> None:
    info = zipfile.ZipInfo(member)
    info.create_system = 3
    info.external_attr = (stat.S_IFLNK | 0o777) << 16
    archive.writestr(info, os.readlink(path).encode("utf-8"))


def package(app: Path, output: Path) -> None:
    if not app.is_dir() or app.suffix != ".app":
        raise ValueError(f"--app must name an existing .app directory: {app}")
    info_path = app / "Info.plist"
    if not info_path.is_file():
        raise ValueError(f"App bundle is missing Info.plist: {info_path}")
    with info_path.open("rb") as stream:
        metadata = plistlib.load(stream)
    executable = metadata.get("CFBundleExecutable")
    if not isinstance(executable, str) or not executable or not (app / executable).is_file():
        raise ValueError("Info.plist does not name an existing CFBundleExecutable")
    if metadata.get("CFBundlePackageType") != "APPL":
        raise ValueError("Info.plist CFBundlePackageType must be APPL")

    output.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary_name = tempfile.mkstemp(prefix=f".{output.name}.", suffix=".tmp", dir=output.parent)
    os.close(fd)
    temporary = Path(temporary_name)
    try:
        with zipfile.ZipFile(temporary, "w", allowZip64=True) as archive:
            add_directory(archive, "Payload")
            add_directory(archive, f"Payload/{app.name}")
            add_app_tree(archive, app)
        with zipfile.ZipFile(temporary) as archive:
            bad_member = archive.testzip()
            if bad_member is not None:
                raise ValueError(f"IPA archive failed its CRC check at {bad_member}")
            if f"Payload/{app.name}/Info.plist" not in archive.namelist():
                raise ValueError("IPA archive is missing the app bundle Info.plist")
        os.replace(temporary, output)
    finally:
        temporary.unlink(missing_ok=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path, help="Flutter-built Runner.app directory")
    parser.add_argument("--output", required=True, type=Path, help="Destination .ipa file")
    args = parser.parse_args()
    try:
        package(args.app.resolve(), args.output.resolve())
    except (OSError, ValueError, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        parser.error(str(error))
    print(f"Packaged {args.app} -> {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
