"""kaku.ffmpeg with a stand-in ffmpeg (a shell script), so the tests need no ffmpeg."""
import os
import time

import pytest

from kaku import ffmpeg
from kaku.ffmpeg import Unreadable, is_short, run_ffmpeg


def fake_ffmpeg(monkeypatch, folder, script):
    """An `ffmpeg` that runs `script`; its last argument is in $out."""
    bin_folder = folder / 'bin'
    bin_folder.mkdir()
    program = bin_folder / 'ffmpeg'
    program.write_text(f'#!/bin/sh\nfor out; do :; done\n{script}\n')
    program.chmod(0o755)
    monkeypatch.setenv('PATH', f'{bin_folder}{os.pathsep}{os.environ["PATH"]}')


def test_it_returns_what_ffmpeg_said(monkeypatch, tmp_path):
    fake_ffmpeg(monkeypatch, tmp_path, 'echo a warning >&2; echo audio > "$out"')
    assert run_ffmpeg(['ffmpeg', '-i', 'x', str(tmp_path / 'out.wav')], 'Problem') == 'a warning'
    assert (tmp_path / 'out.wav').exists()


def test_a_stream_that_stops_ends(monkeypatch, tmp_path):
    fake_ffmpeg(monkeypatch, tmp_path, 'echo some > "$out"; exec sleep 60')
    monkeypatch.setattr(ffmpeg, 'STALL_SECONDS', 0.5)
    started = time.monotonic()
    with pytest.raises(Unreadable, match='Problem: nothing came'):
        run_ffmpeg(['ffmpeg', str(tmp_path / 'out.wav')], 'Problem')
    assert time.monotonic() - started < 20


def test_slow_audio_isnt_stopped(monkeypatch, tmp_path):
    fake_ffmpeg(monkeypatch, tmp_path, 'for i in 1 2 3 4 5 6; do echo more >> "$out"; sleep 0.5; done')
    monkeypatch.setattr(ffmpeg, 'STALL_SECONDS', 2)
    run_ffmpeg(['ffmpeg', str(tmp_path / 'out.wav')], 'Problem')


def test_it_can_be_cancelled_while_it_hangs(monkeypatch, tmp_path):
    fake_ffmpeg(monkeypatch, tmp_path, f'echo $$ > {tmp_path}/pid; exec sleep 60')

    def check():
        raise InterruptedError
    started = time.monotonic()
    with pytest.raises(InterruptedError):
        run_ffmpeg(['ffmpeg', str(tmp_path / 'out.wav')], 'Problem', check)
    assert time.monotonic() - started < 20
    with pytest.raises(ProcessLookupError):
        os.kill(int((tmp_path / 'pid').read_text()), 0)


def test_a_little_short_is_fine():
    assert not is_short(0, 0), 'a server that gives no length'
    assert not is_short(1430, 1440) and not is_short(3570, 3600) and not is_short(35_700, 36_000)
    assert not is_short(4000, 3600), 'longer is no problem'
    assert is_short(1400, 1440) and is_short(3500, 3600) and is_short(35_000, 36_000) and is_short(50, 60)
