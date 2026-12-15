"""Play raw PCM (16 bit, mono) from stdin: player.py RATE LEAD_IN_SECONDS PAUSE_FILE

Run by speak.py with the Python of the mlx-audio uv tool, which brings
sounddevice. The output device is opened at once and fed silence until the
first audio arrives on stdin, for at least LEAD_IN_SECONDS: an output device,
a Bluetooth one above all, swallows what it is given while it wakes up. Every
write blocks until the device has taken it, so nothing is dropped, however
late or slowly stdin delivers. While PAUSE_FILE exists it plays silence and
keeps what it has.
"""

import os
import queue
import sys
import threading

import sounddevice

rate, lead_in, pause_file = int(sys.argv[1]), float(sys.argv[2]), sys.argv[3]
tick = bytes(rate // 20 * 2)  # 50 ms of silence
chunks = queue.Queue()


def read_stdin():
    while chunk := sys.stdin.buffer.read(rate // 10 * 2):
        chunks.put(chunk)
    chunks.put(None)


threading.Thread(target=read_stdin, daemon=True).start()
with sounddevice.RawOutputStream(samplerate=rate, channels=1, dtype="int16") as output:
    for _ in range(int(lead_in * 20)):
        output.write(tick)
    while True:
        if os.path.exists(pause_file):
            output.write(tick)
            continue
        try:
            chunk = chunks.get_nowait()
        except queue.Empty:
            output.write(tick)  # keep the device running while the model works
            continue
        if chunk is None:
            break
        output.write(chunk)
    for _ in range(8):  # Bluetooth cuts the tail off without it
        output.write(tick)
