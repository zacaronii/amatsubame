"""Runs ffmpeg for the worker: it can be cancelled, it doesn't wait for ever on a stream that has
stopped, and what it wrote can be measured (1.12.1)."""
from __future__ import annotations

import os
import subprocess
import tempfile
import time

# No output for this long: the stream it reads has stopped.
STALL_SECONDS = 180
# The worker's WAVs: 16 kHz, mono, 16 bits.
BYTES_PER_SECOND = 32_000
# ffmpeg's warning for a file that doesn't say how long it is (an MP3 of varying bit rate without a
# header): Audiobookshelf, which uses ffprobe, then has the same guess as its duration.
GUESSED = 'Estimating duration from bitrate'


class Unreadable(RuntimeError):
    """ffmpeg couldn't read the audio, or got less of it than there should be."""


def run_ffmpeg(command, problem, check=lambda: None):
    """Runs `command` (its output last) and returns what it said. `check` is called while it runs
    and may raise to stop it. A failure gives only ffmpeg's last line after `problem`, since the
    command can carry a key."""
    with tempfile.TemporaryFile() as said:
        process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=said)
        try:
            size, moved = None, time.monotonic()
            while True:
                try:
                    code = process.wait(0.5)
                    break
                except subprocess.TimeoutExpired:
                    check()
                written = os.path.getsize(command[-1]) if os.path.exists(command[-1]) else None
                if written != size:
                    size, moved = written, time.monotonic()
                elif time.monotonic() - moved > STALL_SECONDS:
                    raise Unreadable(f'{problem}: nothing came for {STALL_SECONDS} s')
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
        # Both ends are enough: a damaged file can give a warning per frame.
        length = said.seek(0, os.SEEK_END)
        said.seek(0)
        text = said.read(65_536)
        if length > 65_536:
            said.seek(max(65_536, length - 65_536))
            text += said.read()
        text = text.decode(errors='replace').strip()
    if code != 0:
        last = text.splitlines()[-1:] or ['ffmpeg failed']
        raise Unreadable(f'{problem}: {last[0][:200]}')
    return text


def seconds(wav):
    """How much audio is in one of the worker's WAVs."""
    return os.path.getsize(wav) / BYTES_PER_SECOND


def is_short(got, expected):
    """Whether `got` seconds is clearly less than `expected`. Servers' durations are a little off
    (padding, an audio track that ends before its video): 1%, or up to 30 s in a short file."""
    return expected > 0 and expected - got > max(2, min(30, expected * 0.05), expected * 0.01)
