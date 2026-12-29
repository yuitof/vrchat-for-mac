#!/usr/bin/env python3
"""Record one source of the guest twice at once, directly and through vfm-pulse-filter, and compare the samples.

  same-sound.py SOURCE SECONDS CHANNELS      in the guest, with parec in /tmp/pwt; the sound is not stored
SPDX-License-Identifier: MIT
"""
import os, subprocess, sys, threading, time
source, seconds, channels = sys.argv[1], float(sys.argv[2]), int(sys.argv[3])
frame = 2 * channels
data = {}
def record(name):
    p = subprocess.Popen(["/tmp/pwt/parec", f"--server=unix:/run/vfm-audio/pulse/{name}", "-d", source, "--raw", "--format=s16le",
                          "--rate=48000", f"--channels={channels}", "--latency-msec=20"], stdout=subprocess.PIPE)
    out = bytearray(); worst = 0; last = None; end = time.time() + seconds
    while time.time() < end:
        part = os.read(p.stdout.fileno(), 65536); now = time.time()
        if last: worst = max(worst, now - last)
        last = now; out += part
    p.terminate(); data[name] = (bytes(out), worst)
ts = [threading.Thread(target=record, args=(n,)) for n in ("native", "game")]
[t.start() for t in ts]; [t.join() for t in ts]
(a, wa), (b, wb) = data["native"], data["game"]
for n, d, w in (("direct", a, wa), ("filter", b, wb)):
    sil = sum(1 for i in range(0, len(d) - 960, 960) if not any(d[i:i+960])) * 960 / frame / 48
    print(f"{n}: {len(d)/frame/48000:.2f} s, longest wait {w*1e3:.0f} ms, {sil:.0f} ms of digital silence")
KEY = 256 * frame
def find(x, y, i, reach):          # where y's sound at i is in x
    for j in range(i, min(i + 480000 * frame, len(y) - KEY), KEY):
        k = y[j:j+KEY]
        if len(set(k)) < 24: continue
        for lo, hi in ((max(0, j - reach), j + reach + KEY),):
            p = x.find(k, lo, hi)
            while p >= 0 and p % frame: p = x.find(k, p + 1, hi)
            if p >= 0: return j, p
    return None
i = 0; same = 0; breaks = 0; lost = 0; shift = None
while True:
    m = find(a, b, i, 96000 * frame)
    if not m: break
    j, p = m
    if shift is not None and p - j != shift: lost += abs(p - j - shift) / frame
    shift = p - j
    n = min(len(b) - j, len(a) - p); step = 1 << 16; k = 0
    while k < n and a[p+k:p+k+step] == b[j+k:j+k+step]: k += step
    if k >= n: same += n; break
    while a[p+k:p+k+frame] == b[j+k:j+k+frame]: k += frame
    same += k; breaks += 1; i = j + k
    e = 0
    while e < min(len(b) - i, len(a) - p - k, 96000 * frame) and a[p+k+e:p+k+e+960] != b[i+e:i+e+960]: e += 960
    za, zb = a[p+k:p+k+e], b[i:i+e]
    print(f"  differ at {i/frame/48000:.2f} s for {e/frame/48:.0f} ms: silent in direct {not any(za)}, in filter {not any(zb)}")
    i -= i % frame
print(f"identical: {same/frame/48000:.2f} s, {breaks} breaks, {lost/48:.1f} ms lost or repeated")
