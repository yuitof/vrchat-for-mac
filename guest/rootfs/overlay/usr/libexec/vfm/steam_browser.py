# SPDX-License-Identifier: MIT
"""Bounded connection to Steam's guest-local Chromium debugger."""
import base64
import hashlib
import json
import os
import re
import socket
import struct
import urllib.request

PORT = 8080
MAX_MESSAGE = 96 * 1024


class ConnectionError(Exception):
    pass


class SteamPage:
    def __init__(self, identifier):
        if re.fullmatch(r"[0-9A-Fa-f]{32}", identifier) is None:
            raise ConnectionError("Invalid Steam page identifier")
        self.sock = socket.create_connection(("127.0.0.1", PORT), timeout=3)
        self.input = self.sock.makefile("rb")
        self.msgid = 0
        try:
            key = base64.b64encode(os.urandom(16))
            self.sock.sendall(
                f"GET /devtools/page/{identifier} HTTP/1.1\r\nHost: 127.0.0.1:{PORT}\r\n"
                "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n"
                .encode() + b"Sec-WebSocket-Key: " + key + b"\r\n\r\n"
            )
            if not self.input.readline(512).startswith(b"HTTP/1.1 101 "):
                raise ConnectionError("Steam page did not accept the connection")
            expected = base64.b64encode(hashlib.sha1(
                key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
            ).digest())
            accepted = False
            for _ in range(32):
                line = self.input.readline(512)
                if line == b"\r\n":
                    break
                header, _, value = line.partition(b":")
                if header.lower() == b"sec-websocket-accept":
                    accepted = value.strip() == expected
            else:
                raise ConnectionError("Invalid Steam page response")
            if not accepted:
                raise ConnectionError("Invalid Steam page handshake")
        except Exception:
            self.close()
            raise

    def close(self):
        self.input.close()
        self.sock.close()

    def read(self, length):
        data = self.input.read(length)
        if len(data) != length:
            raise ConnectionError("Steam page disconnected")
        return data

    def frame(self, opcode, data):
        mask = os.urandom(4)
        header = bytes((0x80 | opcode, 0x80 | len(data))) if len(data) < 126 else (
            bytes((0x80 | opcode, 254)) + struct.pack(">H", len(data)))
        masked = bytes(byte ^ mask[i % 4] for i, byte in enumerate(data))
        self.sock.sendall(header + mask + masked)

    def receive(self):
        data = bytearray()
        for _ in range(64):
            opcode, length = self.read(2)
            if length & 128 or opcode & 0x70:
                raise ConnectionError("Invalid Steam page frame")
            if length >= 126:
                length = int.from_bytes(self.read(2 if length == 126 else 8), "big")
            if length > MAX_MESSAGE - len(data):
                raise ConnectionError("Steam page response is too large")
            chunk = self.read(length)
            if opcode == 0x89 and length <= 125:
                self.frame(10, chunk)
                continue
            if opcode & 15 not in (0, 1):
                raise ConnectionError("Unexpected Steam page response")
            data.extend(chunk)
            if opcode & 128:
                return json.loads(data)
        raise ConnectionError("Steam page response is too fragmented")

    def call(self, method, **params):
        self.msgid += 1
        self.frame(1, json.dumps({"id": self.msgid, "method": method, "params": params}).encode())
        for _ in range(64):
            message = self.receive()
            if message.get("id") != self.msgid:
                continue
            result = message.get("result", {})
            if "error" in message or "exceptionDetails" in result:
                raise ConnectionError("Steam rejected the browser request")
            return result
        raise ConnectionError("Steam page did not answer")

    def evaluate(self, expression, *, await_promise=False):
        result = self.call("Runtime.evaluate", expression=expression, returnByValue=True,
                           awaitPromise=await_promise)
        return result.get("result", {}).get("value")


def pages():
    with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/json/list", timeout=2) as response:
        data = response.read(MAX_MESSAGE + 1)
    if len(data) > MAX_MESSAGE:
        raise ConnectionError("Steam's page list is too large")
    return json.loads(data)
