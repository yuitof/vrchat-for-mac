#!/usr/bin/env python3
"""Offer the Mac's cameras to vfm-webcam.dll in the guest, for tests: run it in the guest without the v4l2loopback devices.

It reads the camera list from the VMM (docs/camera.md), listens on 127.0.0.1 for each camera and connects to the Mac only
while a program streams. With a file name it also writes the cameras' registry instances there, for `reg import`.
SPDX-License-Identifier: MIT
"""
import socket
import struct
import sys
import threading

HOST, CATALOG_PORT, FIRST_CAMERA_PORT, FIRST_LOCAL_PORT = 2, 4109, 4110, 4200
VIDEO_INPUTS = r"HKEY_LOCAL_MACHINE\Software\Classes\CLSID\{860BB310-5D01-11D0-BD3B-00A0C911CE86}\Instance"


def exactly(link, size):
    data = b""
    while len(data) < size:
        part = link.recv(size - len(data))
        if not part:
            raise EOFError
        data += part
    return data


def host(port):
    link = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    link.connect((HOST, port))
    return link


def relay(client, slot, header, frame):
    pictures = 0
    try:
        with client, host(FIRST_CAMERA_PORT + slot) as camera:
            print(f"camera {slot}: open", flush=True)
            while True:
                if header:
                    client.sendall(header + exactly(camera, frame))
                else:
                    size = exactly(camera, 4)
                    width, height = struct.unpack("<HH", size)
                    client.sendall(size + exactly(camera, width * height * 3))
                pictures += 1
    except (OSError, EOFError):
        print(f"camera {slot}: closed after {pictures} pictures", flush=True)


def listen(slot, header, frame):
    server = socket.create_server(("127.0.0.1", FIRST_LOCAL_PORT + slot))
    while True:
        client, _ = server.accept()
        threading.Thread(target=relay, args=(client, slot, header, frame), daemon=True).start()


with host(CATALOG_PORT) as link:
    magic, version, count, fps, width, height = struct.unpack("<3sBBBHH", exactly(link, 10))
    if magic != b"VFC" or version not in (1, 2) or not 0 < count <= 10:
        sys.exit("invalid camera list")
    names = [exactly(link, 32).split(b"\0")[0].decode() for _ in range(count)]
print(f"{names}, {width}x{height}, {fps} fps, version {version}", flush=True)
if len(sys.argv) > 1:
    text = "Windows Registry Editor Version 5.00\n"
    for slot, name in enumerate(names):
        quoted = name.replace("\\", "\\\\").replace('"', '\\"')
        text += (f'\n[{VIDEO_INPUTS}\\vfm-{slot}]\n"CLSID"="{{5D1A6A0E-37C4-4D5B-9C2E-710B4E86F35A}}"\n"FriendlyName"="{quoted}"\n'
                 f'"DevicePath"="vfm-webcam-{slot}"\n"VfmPort"=dword:{FIRST_LOCAL_PORT + slot:08x}\n')
    with open(sys.argv[1], "wb") as out:
        out.write(b"\xff\xfe" + text.replace("\n", "\r\n").encode("utf-16-le"))
fixed = struct.pack("<HH", width, height) if version == 1 else b""
for slot in range(count):
    threading.Thread(target=listen, args=(slot, fixed, width * height * 3)).start()
