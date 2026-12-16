# SPDX-License-Identifier: MIT
"""Publish VRChat screenshots from the Linux guest to its mounted Mac folder."""

import filecmp
import json
import os
from pathlib import Path, PureWindowsPath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time


PNG_END = bytes.fromhex("0000000049454e44ae426082")
JPEG_END = b"\xff\xd9"


def photo_folders(home, prefix):
    profile = prefix / "drive_c/users/steamuser"
    yield profile / "Pictures/VRChat"
    yield profile / "My Pictures/VRChat"
    yield home / "Pictures/VRChat"

    try:
        config = profile / "AppData/LocalLow/VRChat/VRChat/config.json"
        folder = json.loads(config.read_text(encoding="utf-8-sig")).get("picture_output_folder")
        windows = PureWindowsPath(folder or "")
        if windows.root and re.fullmatch(r"[a-zA-Z]:", windows.drive):
            yield prefix / "dosdevices" / windows.drive.lower() / Path(*windows.parts[1:])
    except (OSError, ValueError, AttributeError, TypeError):
        pass


def sources(home):
    steamapps = home / ".local/share/Steam/steamapps"
    prefix = steamapps / "compatdata/438100/pfx"
    for folder in dict.fromkeys(path.resolve() for path in photo_folders(home, prefix)):
        if not folder.is_dir():
            continue
        yield folder, Path(), False
        for month in folder.iterdir():
            if re.fullmatch(r"\d{4}-\d{2}", month.name) and not month.is_symlink() and month.is_dir():
                yield month, Path(month.name), False
    game = steamapps / "common/VRChat"
    if game.is_dir():
        yield game, Path(), True


def signature(info):
    return info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def publish(temporary, destination):
    index = 1
    output = destination
    while True:
        # GNU mv leaves the temporary file in place when the destination already exists.
        result = subprocess.run(["mv", "-nT", "--", temporary, output], capture_output=True)
        if not temporary.exists():
            return
        if result.returncode and not os.path.lexists(output):
            raise OSError(result.stderr.decode(errors="replace").strip() or "Could not publish screenshot")
        if not output.is_symlink() and output.is_file() and filecmp.cmp(temporary, output, shallow=False):
            return
        index += 1
        output = destination.with_name(f"{destination.stem} ({index}){destination.suffix}")


def export(source, target, expected):
    target.parent.mkdir(exist_ok=True)
    if target.parent.is_symlink():
        raise OSError("Screenshot destination is a symbolic link")
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as original:
        info = os.fstat(original.fileno())
        if signature(info) != expected:
            return False
        trailer = PNG_END if source.suffix.lower() == ".png" else JPEG_END
        if info.st_size < len(trailer):
            return False
        original.seek(-len(trailer), os.SEEK_END)
        if original.read() != trailer:
            return False
        original.seek(0)
        with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".vfm-screenshot-", delete=False) as copy:
            temporary = Path(copy.name)
            try:
                shutil.copyfileobj(original, copy)
                copy.close()
                if signature(os.fstat(original.fileno())) != expected:
                    return False
                publish(temporary, target)
                return True
            finally:
                temporary.unlink(missing_ok=True)


def export_ready(home, destination, exported):
    seen = set()
    for folder, relative, game in sources(home):
        for source in folder.iterdir():
            if source.suffix.lower() not in {".png", ".jpg", ".jpeg"}:
                continue
            if game and not source.name.lower().startswith(("vrchat_", "screenshot")):
                continue
            seen.add(source)
            try:
                info = source.lstat()
                if not stat.S_ISREG(info.st_mode) or info.st_size == 0:
                    continue
                current = signature(info)
                if exported.get(source) == current or time.time_ns() - info.st_mtime_ns < 2_000_000_000:
                    continue
                if export(source, destination / relative / source.name, current):
                    exported[source] = current
            except FileNotFoundError:
                continue
            except OSError as error:
                print(f"Could not export a VRChat screenshot: {error}", file=sys.stderr)
    for source in exported.keys() - seen:
        del exported[source]


if __name__ == "__main__":
    home, destination = map(Path, sys.argv[1:])
    exported = {}
    while True:
        try:
            export_ready(home, destination, exported)
        except OSError as error:
            print(f"Could not scan VRChat screenshot folders: {error}", file=sys.stderr)
        time.sleep(2)
