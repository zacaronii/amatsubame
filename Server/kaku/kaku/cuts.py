"""The speech gate off (docs/kaku.md ▸ Speech gate): the whole audio in chunks cut where it's
quietest, so the model hears everything, and the stuck repetitions that brings taken out again.

The gate (Silero's voice detection, faster-whisper's default) throws away what it isn't sure is
speech, and in anime that is a lot of real lines: under music, shouted, whispered. Here the same
detector only says where a cut hurts least."""
from __future__ import annotations

import bisect
import re
import unicodedata

import numpy as np

RATE = 16000
# Voice detection's window (samples): 32 ms.
WINDOW = 512
# A last piece shorter than this (seconds) joins the one before it.
MIN_PIECE = 1.0


def listen(audio):
    """(speech 0-1, loudness 0-1) of each 32 ms window."""
    from faster_whisper.vad import get_vad_model
    padded = np.pad(audio, (0, -len(audio) % WINDOW))
    windows = padded.reshape(-1, WINDOW)
    power = np.sqrt(np.maximum(np.einsum('ij,ij->i', windows, windows) / WINDOW, 1e-9))
    loudness = np.clip(np.log10(power / 1e-4) / 4, 0, 1)
    return np.asarray(get_vad_model()(padded)).reshape(-1)[:len(loudness)], loudness


def pieces(speech, loudness, seconds, longest=15):
    """[{'start', 'end'}] in seconds, end to end over the whole audio, none over `longest`: each cut
    is in the second half of what a piece may be, where speech is least likely (then quietest)."""
    if not len(speech):
        return []
    step = WINDOW / RATE
    most = max(int(longest / step), 2)
    cost = np.convolve(speech, np.ones(5) / 5, 'same') + 0.3 * loudness
    edges = [0]
    while len(cost) - edges[-1] > most:
        first = edges[-1] + most // 2
        edges.append(first + int(np.argmin(cost[first:edges[-1] + most])) + 1)
    if len(edges) > 1 and (len(cost) - edges[-1]) * step < MIN_PIECE:
        edges.pop()
    times = [edge * step for edge in edges] + [seconds]
    return [{'start': start, 'end': end} for start, end in zip(times, times[1:])]


# The gate's own numbers (faster-whisper's voice detection as Kaku runs it): speech starts at a window
# of SPEECH, ends once no window reached it for QUIET windows (160 ms) from one under SILENCE, and
# gets PADDING seconds on both sides.
SPEECH, SILENCE = 0.5, 0.35
QUIET = 5
PADDING = 0.4


def heard(speech, seconds):
    """[(start, end)] in seconds of what the gate would have let through, from `listen`'s values."""
    step = WINDOW / RATE
    spans, start, quiet = [], None, None
    for index, value in enumerate(speech):
        if value >= SPEECH:
            start, quiet = index if start is None else start, None
        elif start is not None and value < SILENCE:
            quiet = index if quiet is None else quiet
            if index - quiet >= QUIET:
                spans.append((start * step, quiet * step))
                start = quiet = None
    if start is not None:
        spans.append((start * step, seconds))
    out = []
    for start, end in spans:
        start, end = max(start - PADDING, 0), min(end + PADDING, seconds)
        if out and start <= out[-1][1]:
            start = out.pop()[0]
        out.append((start, end))
    return out


def within(words, pieces, seek):
    """A piece's words, none of them ending after it: the model gets every piece padded with silence
    and sometimes times its last word into that, over the next piece's first. `seek`: the piece's
    start as faster-whisper gives it, in whole hundredths of a second."""
    piece = pieces[bisect.bisect_right([piece['start'] for piece in pieces], (seek + 1) / 100) - 1]
    for word in words:
        word.start, word.end = min(word.start, piece['end']), min(word.end, piece['end'])
    return words


# A repetition is a stuck model, not a person, only past these counts. In 171,000 subtitle lines of
# 150 shows almost nobody repeats one or two characters more than 12 times, and nobody anything
# longer more than 8 (オラオラ, はいはい, ははは and ありがとう！ありがとう！ all stay under).
MOST_SHORT = 12
MOST_LONG = 8
# A chant (わっしょい, a refrain) goes on longer, but at a person's pace (repeats a second).
CHANT_PACE = 2.0
MOST_CHANTED = 20
# How many of a stuck run stay: still a laugh, or a cry.
KEPT = 5
LONGEST_UNIT = 20
MARKS = set(' 　、。，．！？!?…・～〜「」『』（）()♪')
REPEATS = re.compile(r'(.{1,%d}?)\1{%d,}' % (LONGEST_UNIT, MOST_LONG), re.DOTALL)


def stuck(unit, count, seconds):
    if len(unit) < 3:
        return count > MOST_SHORT
    return count > MOST_CHANTED or (count > MOST_LONG and count > CHANT_PACE * seconds)


def unstuck(words):
    """One piece's words without stuck repetitions: the same thing said over and over, as Whisper
    does over music and noise (るるるる…), is cut to its first few. Marks between the repeats don't
    hide them. Words are only left out or shortened at the end; the rest keep their times."""
    every = [(index, position) for index, word in enumerate(words) for position in range(len(word.text))]

    def mark(place):
        return words[place[0]].text[place[1]] in MARKS
    places = [place for place in every if not mark(place)]
    text = ''.join(words[index].text[position] for index, position in places)
    drop = set()
    for found in REPEATS.finditer(text):
        unit, (first, last) = found[1], found.span()
        # ははは… is found as は; a unit that's itself one character repeated can't come up.
        count = (last - first) // len(unit)
        if not stuck(unit, count, words[places[last - 1][0]].end - words[places[first][0]].start):
            continue
        cut, end = every.index(places[first + KEPT * len(unit)]), every.index(places[last - 1])
        # んっ、んっ、…: the mark after the last one goes too, as the kept ones end with theirs.
        while mark(every[cut - 1]) and end + 1 < len(every) and mark(every[end + 1]):
            end += 1
        drop.update(every[cut:end + 1])
    if not drop:
        return words
    kept = []
    for index, word in enumerate(words):
        text = ''.join(character for position, character in enumerate(word.text) if (index, position) not in drop)
        if text == word.text or text.strip():
            word.text = text
            kept.append(word)
    return kept


def far_repeats(sentences, gap=5.0, run=3, most=MOST_LONG):
    """Indexes of lines to drop from a run of `run` or more identical ones: those said again only
    after a long wait (a made-up line in every piece of a silence), and all past `most`. So a refrain,
    a chant or はい。はい。はい。 stays; `split.repeated`, for a gated transcript, keeps one line of it."""
    flagged, start = set(), 0
    for index in range(1, len(sentences) + 1):
        if index < len(sentences) and sentences[index].text == sentences[start].text:
            continue
        if index - start >= run:
            flagged.update(later for later in range(start + 1, index)
                           if later - start >= most or sentences[later].start - sentences[later - 1].end > gap)
        start = index
    return flagged


# The noises the model writes for kissing, sucking and swallowing, in hiragana. `(?>`: each is taken
# once, so a long line can't make the search explode.
MOUTH = re.compile(
    '(?>[ちじぢ]ゅ[うー]*[っるぱぷぽぶくぅ]*|ちゅー*|[じぢず]ゅ?る+|れろ+|ぺろ+|[ごこ]くっ?ん?|くちゅ|ぬちゅ|ぱっ|[っんーぅぱぷ]|る)+')
# At least one of these has to be in it: んっ or ぱっ alone may be someone's voice.
MOUTH_SURE = re.compile('[ちじぢ]ゅ|れろ|ぺろ|ずる|くっ|くん')
NOT_LETTERS = re.compile('[^ぁ-ゖーa-zA-Z一-龥々0-9]')
# A line with less of its time than this in `heard` has no speech.
LEAST_HEARD = 0.2


def mouth_sounds(text):
    """Whether a line is nothing but mouth sounds (ちゅっ, じゅる、れろ…)."""
    text = ''.join(chr(ord(character) - 96) if 'ァ' <= character <= 'ヶ' else character
                   for character in unicodedata.normalize('NFKC', text))
    text = NOT_LETTERS.sub('', text)
    return bool(MOUTH_SURE.search(text) and MOUTH.fullmatch(text))


def made_up_noise(sentence, heard):
    """Mouth sounds where voice detection hears no speech either: music or noise. Both have to hold:
    a sound someone says (ちゅー!) is heard, and other words there may be the gate's miss."""
    if not mouth_sounds(sentence.text):
        return False
    spoken = sum(max(0, min(sentence.end, end) - max(sentence.start, start)) for start, end in heard)
    return spoken < LEAST_HEARD * (sentence.end - sentence.start + 0.01)
