"""Builds the transcript JSON (docs/AUDIO_PLAN.md, "Transcript format") from timed words, drops
known hallucinations, and writes the files."""
from __future__ import annotations

import contextlib
import json
import os
import shutil
import tempfile
from dataclasses import dataclass

from .cuts import far_repeats, made_up_noise
from .split import ENDERS, Word, repeated, split

def prompt_sentences(prompt):
    """The sentences of the prompt, ending at 。！？."""
    found, current = set(), ''
    for character in prompt:
        current += character
        if character in ENDERS:
            found.add(current.strip())
            current = ''
    if current.strip():
        found.add(current.strip())
    return found


@dataclass
class Segment:
    """What the model returns per segment, reduced to what the filters need."""
    words: list
    no_speech_prob: float = 0.0
    avg_logprob: float = 0.0
    compression_ratio: float = 1.0
    # Whether voice detection chose what the model heard (docs/kaku.md ▸ Speech gate).
    gated: bool = True
    # With the gate off, where in the file it would have heard speech: [(start, end)].
    heard: list | tuple = ()

    @property
    def no_speech(self):
        return self.no_speech_prob > 0.6 and self.avg_logprob < -1.0

    @property
    def looping(self):
        return self.compression_ratio > 2.4


def sentences(segments, prompt=''):
    """Sentences from the model's segments, without hallucinations:
    - runs of 3 or more identical lines keep only the first (with the speech gate off, see `far_repeats`);
    - with the speech gate off, a line of mouth sounds where no speech is heard is dropped;
    - a sentence that is one of the prompt's is dropped;
    - sentences that start in a segment the model itself thinks has no speech are dropped;
    - a segment with a high compression ratio (repetitive text) halves its sentences' confidence."""
    words = []
    for index, segment in enumerate(segments):
        for word in segment.words:
            words.append(Word(word.text, word.start, word.end, word.probability, index))
    built = split(words)
    loops = repeated(built) if all(segment.gated for segment in segments) else far_repeats(built)
    leaked = prompt_sentences(prompt) if prompt else set()
    out = []
    for index, sentence in enumerate(built):
        segment = segments[sentence.words[0].segment]
        if index in loops or segment.no_speech or sentence.text in leaked:
            continue
        if not segment.gated and made_up_noise(sentence, segment.heard):
            continue
        out.append(_entry(sentence, sentence.confidence * (0.5 if segment.looping else 1.0)))
    return out


def _entry(sentence, confidence):
    return {
        'start': round(sentence.start, 2), 'end': round(sentence.end, 2), 'text': sentence.text,
        'confidence': round(confidence, 3),
        'words': [{'text': w.text, 'start': round(w.start, 2), 'end': round(w.end, 2),
                   'confidence': round(w.probability, 3)} for w in sentence.words],
    }


def loses_text(old, new):
    """Why `new` shouldn't replace `old` (a transcript, or None), or None when it may: it's empty, or
    has nothing near a quarter or more (and at least 2) of the minutes the old one has text in. No
    speech at all is a fine result where there was no text before."""
    if not old or not old.get('sentences'):
        return None
    if not new['sentences']:
        return 'The new transcript came out empty, so the earlier one was kept.'
    length = new['source']['duration']

    def minutes(transcript):
        return {minute for line in transcript['sentences'] for minute in range(int(line['start'] // 60), int(line['end'] // 60) + 1)}
    # A replaced file may be shorter: there's no text to expect after its end.
    before = {minute for minute in minutes(old) if length <= 0 or minute * 60 < length}
    now = minutes(new)
    lost = [minute for minute in before if not now & {minute - 1, minute, minute + 1}]
    if len(lost) >= 2 and len(lost) * 4 >= len(before):
        return (f'The new transcript has nothing in {len(lost)} of the {len(before)} minutes the earlier one has text in, '
                'so the earlier one was kept (Transcribe Again takes the new one).')
    return None


def resplit(transcript):
    """The same transcript with its stored words split into lines again (after `split` changes),
    without the model. A line keeps the confidence penalty of the line its first word was in.
    Returns None when nothing changes."""
    old = transcript['sentences']
    words = []
    for index, line in enumerate(old):
        for word in line['words']:
            words.append(Word(word['text'], word['start'], word['end'], word.get('confidence', 1.0), index))
    new = []
    for sentence in split(words):
        first = old[sentence.words[0].segment]
        plain = sum(w.get('confidence', 1.0) for w in first['words']) / max(len(first['words']), 1)
        factor = first['confidence'] / plain if plain else 1.0
        new.append(_entry(sentence, sentence.confidence * min(factor, 1.0)))
    if [line['text'] for line in new] == [line['text'] for line in old]:
        return None
    return dict(transcript, sentences=new)


def document(item, source, sentence_list):
    return {'item': item, 'source': source, 'sentences': sentence_list}


def vtt(transcript):
    def stamp(seconds):
        millis = int(round(seconds * 1000))
        hours, rest = divmod(millis, 3_600_000)
        minutes, rest = divmod(rest, 60_000)
        secs, millis = divmod(rest, 1000)
        return f'{hours:02}:{minutes:02}:{secs:02}.{millis:03}'
    cues = [f"{stamp(s['start'])} --> {stamp(s['end'])}\n{s['text']}" for s in transcript['sentences']]
    return 'WEBVTT\n\n' + '\n\n'.join(cues) + '\n'


def srt(transcript):
    """SubRip, for players and Jellyfin (Miru keeps a Kaku subtitle as an .srt like a Jimaku pick)."""
    def stamp(seconds):
        millis = int(round(seconds * 1000))
        hours, rest = divmod(millis, 3_600_000)
        minutes, rest = divmod(rest, 60_000)
        secs, millis = divmod(rest, 1000)
        return f'{hours:02}:{minutes:02}:{secs:02},{millis:03}'
    cues = [f"{index}\n{stamp(s['start'])} --> {stamp(s['end'])}\n{s['text']}" for index, s in enumerate(transcript['sentences'], 1)]
    return '\n\n'.join(cues) + '\n'


def keep_replaced(folder, name, transcript):
    """Copies the transcript about to be replaced to `<name>.json.old` (and `.vtt.old`). One kept
    before stays when it has more than the one replaced now."""
    path = os.path.join(folder, f'{name}.json')
    try:
        with open(path, encoding='utf-8') as file:
            current = json.load(file)
    except (OSError, ValueError):
        return  # none, or nothing worth keeping
    if current['sentences'] == transcript['sentences']:
        return
    try:
        with open(f'{path}.old', encoding='utf-8') as file:
            if loses_text(json.load(file), current):
                return
    except (OSError, ValueError, KeyError):
        pass
    for extension in ('vtt', 'json'):
        path = os.path.join(folder, f'{name}.{extension}')
        if os.path.isfile(path):
            with replacing(f'{path}.old') as temporary:
                shutil.copyfile(path, temporary)


@contextlib.contextmanager
def replacing(path):
    """A temporary file beside `path` that takes its place, or is deleted when that fails."""
    handle, temporary = tempfile.mkstemp(dir=os.path.dirname(path), suffix='.tmp')
    os.close(handle)
    try:
        yield temporary
        os.replace(temporary, path)
    except BaseException:
        os.unlink(temporary)
        raise


def write(folder, name, transcript, keep=False):
    """Writes `<name>.json` and `<name>.vtt` atomically; returns the JSON path. `keep` what they replace."""
    os.makedirs(folder, exist_ok=True)
    if keep:
        keep_replaced(folder, name, transcript)
    for extension, text in (('vtt', vtt(transcript)), ('json', json.dumps(transcript, ensure_ascii=False))):
        with replacing(os.path.join(folder, f'{name}.{extension}')) as temporary, open(temporary, 'w', encoding='utf-8') as file:
            file.write(text)
    return os.path.join(folder, f'{name}.json')
