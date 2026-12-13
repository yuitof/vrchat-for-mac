#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Probe guest file semantics in an isolated directory on each filesystem."""

import fcntl
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import threading
import time


def case_sensitive(directory):
    (directory / "Name").write_bytes(b"upper")
    with (directory / "name").open("xb") as stream:
        stream.write(b"lower")
    assert (directory / "Name").read_bytes() == b"upper"


def symlink(directory):
    (directory / "target").write_bytes(b"data")
    link = directory / "link"
    link.symlink_to("target")
    assert os.readlink(link) == "target"
    assert link.read_bytes() == b"data"


def permissions(directory):
    path = directory / "mode"
    path.touch()
    path.chmod(0o640)
    assert stat.S_IMODE(path.stat().st_mode) == 0o640
    os.chown(path, 1000, 1000)
    assert (path.stat().st_uid, path.stat().st_gid) == (1000, 1000)


def lock_conflict(directory, operation):
    path = directory / operation.__name__
    with path.open("w+") as parent:
        operation(parent, fcntl.LOCK_EX)
        probe = """
import errno, fcntl, sys
with open(sys.argv[1], "r+") as f:
    try:
        getattr(fcntl, sys.argv[2])(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as error:
        if error.errno in (errno.EACCES, errno.EAGAIN):
            sys.exit(0)
        raise
sys.exit(1)
"""
        python = os.readlink("/proc/self/exe")
        subprocess.run([python, "-c", probe, str(path), operation.__name__],
                       check=True, timeout=5)


def rename_atomic(directory):
    path, temp = directory / "published", directory / "incoming"
    first, second = b"a" * 8192, b"b" * 8192
    path.write_bytes(first)
    errors = []
    stop = threading.Event()

    def read():
        try:
            while not stop.is_set():
                data = path.read_bytes()
                if data not in (first, second):
                    raise ValueError("observed a partial replacement")
        except (OSError, ValueError) as error:
            errors.append(error)

    reader = threading.Thread(target=read)
    reader.start()
    try:
        for i in range(80):
            temp.write_bytes(first if i % 2 else second)
            os.replace(temp, path)
    finally:
        stop.set()
        reader.join()
    if errors:
        raise errors[0]


def sync_and_measure(directory):
    data = os.urandom(1024 * 1024)
    path = directory / "sequential"
    start = time.perf_counter()
    with path.open("wb") as stream:
        for _ in range(64):
            stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    write = time.perf_counter() - start
    start = time.perf_counter()
    with path.open("rb") as stream:
        for _ in range(64):
            assert stream.read(len(data)) == data
    read = time.perf_counter() - start
    metadata = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(metadata)
    finally:
        os.close(metadata)
    start = time.perf_counter()
    with (directory / "increments").open("wb", buffering=0) as stream:
        for _ in range(32):
            stream.write(data[:4096])
            os.fsync(stream.fileno())
    small_sync_ms = (time.perf_counter() - start) * 1000 / 32
    print(f"benchmark write+fsync={64/write:.1f} MiB/s cached-read={64/read:.1f} MiB/s "
          f"4KiB+fsync={small_sync_ms:.3f} ms", flush=True)


def probe(path):
    tests = {
        "case": case_sensitive,
        "symlink": symlink,
        "permissions": permissions,
        "flock": lambda directory: lock_conflict(directory, fcntl.flock),
        "fcntl": lambda directory: lock_conflict(directory, fcntl.lockf),
        "rename": rename_atomic,
        "fsync": sync_and_measure,
    }
    for name, test in tests.items():
        try:
            with tempfile.TemporaryDirectory(prefix="vfm-storage-", dir=path) as directory:
                test(Path(directory))
        except (AssertionError, OSError, subprocess.SubprocessError, ValueError) as error:
            print(f"VFM-STORAGE {path} {name} FAIL {error}", flush=True)
        else:
            print(f"VFM-STORAGE {path} {name} PASS", flush=True)


for root in sys.argv[1:]:
    probe(Path(root))
