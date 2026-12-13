"""Cohere Transcribe 2 (Apache-2.0) through transformers, for podcasts (docs/kaku.md ▸ The podcast model).

It runs on PyTorch, which is only imported when it's loaded. The model's own heads time the words; this
file cuts the audio, keeps all of the text and gives every word a place in the episode."""
from __future__ import annotations

import difflib
import gc
import importlib.util
import logging
import math
import os
import re
import sys
import threading
import unicodedata
import zlib

from . import cuts
from .pipeline import ModelNotLoaded, ModelNotReady, ungated
from .split import Word
from .transcript import Segment

log = logging.getLogger('kaku.cohere')

COHERE = 'cohere-transcribe-2'
COHERE_FOLDER = 'cohere-transcribe-2'
REPOSITORY = 'CohereLabs/cohere-transcribe-2.0'
# The revision compared against anime-whisper on podcasts (2026-12-13). ./get-podcast-model.sh fetches
# it and checks the weights; nothing in the repository is run (transformers has the model's code).
REVISION = 'e317dfd3fbb332e2478a9d8f6672a5a73731ce6b'
WEIGHTS_SHA256 = 'fa297096a0ca09110b7d21c89a8987ed5e8bfbd377809221dd45f0da11319e30'
FILES = ('config.json', 'generation_config.json', 'model.safetensors', 'processor_config.json', 'tokenizer.json',
         'tokenizer_config.json', 'special_tokens_map.json', 'chat_template.jinja', 'alignment_tokenizer/*')
# Written by the download once everything is there and checked.
DONE = 'revision.txt'

# Seconds of audio per piece (the model takes up to 35).
LONGEST = 15
BATCH_SIZE = 8
MOST_TOKENS = 256
# Seconds a character gets when the model couldn't time it (`placed`).
PER_CHARACTER = 0.2
OPENING = set('「『（([［〈《【“')

# The model ends nearly every piece with a 。, also in the middle of a sentence (`leads_on`, `goes_on`).
# Seconds heard again on each side of a cut.
AROUND = 5.0
# What a sentence goes on after…
LEADS_ON = re.compile('(て|で|と|の|に|を|が|は|も|や|ど|ば|たら|なら|たり|なんか|まあ|もう|こう|いう|みたいな|[こそあど]んな|やっぱり?)$')
# …but not these (nor から and し): what's said often stops there.
STOPS_TOO = re.compile('(けど|けれども?|ので)$')
ENDS = '。!?！？'
# Letters on each side of a cut to find it by in what was heard again.
NEAR = 14


def has_pytorch():
    return importlib.util.find_spec('transformers') is not None


def check_ready(folder):
    """Raises ModelNotReady unless this image can run the model and `folder` holds it."""
    if not has_pytorch():
        raise ModelNotReady(f'This image was built without PyTorch, which {COHERE} needs: build it with KAKU_PODCASTS=on '
                            '(docs/kaku.md ▸ The podcast model).')
    check_downloaded(folder)


def check_downloaded(folder):
    """Raises ModelNotReady unless `folder` holds the pinned revision, whole."""
    try:
        with open(os.path.join(folder, DONE), encoding='utf-8') as file:
            found = file.read().strip()
    except OSError:
        found = ''
    if found != REVISION or not os.path.exists(os.path.join(folder, 'model.safetensors')):
        raise ModelNotReady(f'No {COHERE} in {folder}: run ./get-podcast-model.sh once (docs/kaku.md ▸ The podcast model).')


def units(text, offsets):
    """`text` in the tokenizer's pieces, as a list that joins up to all of it again. `offsets`: each
    token's (start, end) in it. Tokens that are bytes of one character are that character, and marks go
    with the word before them (an opening bracket with the one after)."""
    ends = []
    for _, end in offsets:
        if end > (ends[-1] if ends else 0):
            ends.append(end)
    if text and (not ends or ends[-1] < len(text)):
        ends.append(len(text))
    out, held = [], ''
    for start, end in zip([0, *ends], ends):
        part = text[start:end]
        if any(character.isalnum() for character in part):
            out.append(held + part)
            held = ''
        elif held or not out or part.strip() and set(part.strip()) <= OPENING:
            held += part
        else:
            out[-1] += part
    if held and out:
        out[-1] += held
    return out


def placed(parts, timed, start, end):
    """[(text, start, end)] for every one of `parts` (`units`), in order and between `start` and `end`,
    the piece's. `timed`: [(text, start, end)] as the model timed them, in order too, in the piece's own
    time; it may have left some out, and those get a place between their neighbours."""
    def plain(text):
        return ''.join(unicodedata.normalize('NFKC', text).split())
    times, index = [], 0
    for part in parts:
        found = index < len(timed) and plain(timed[index][0]) == plain(part)
        times.append([min(max(start + time, start), end) for time in timed[index][1:]] if found else None)
        index += found
    if index < len(timed):
        times = [None] * len(parts)  # not the same words: its times are of something else
    first = 0
    while first < len(parts):
        if times[first] is not None:
            first += 1
            continue
        last = first
        while last < len(parts) and times[last] is None:
            last += 1
        # With no room between the neighbours, the one before gives some of its own.
        before = first
        low, high = times[first - 1][1] if first else start, times[last][0] if last < len(parts) else end
        if first and high - low < 0.05 * (last - first):
            before, low = first - 1, times[first - 1][0]
        lengths = [len(part) for part in parts[before:last]]
        step = min((high - low) / sum(lengths), PER_CHARACTER)
        for place, length in zip(range(before, last), lengths):
            times[place] = [low, low + step * length]
            low += step * length
        first = last
    return [(part, *time) for part, time in zip(parts, times)]


def leads_on(text):
    """Whether a piece's text ends in a 。 after a word that a sentence seldom ends with."""
    text = text.strip()
    said = text.rstrip('。')
    return said != text and bool(LEADS_ON.search(said)) and not STOPS_TOO.search(said)


def goes_on(before, after, heard):
    """Whether `heard`, the model's text of the sound around a cut, has no sentence end where `before` and
    `after`, the texts of the pieces on each side, meet. False too when that place isn't found in it."""
    def letters(text):
        places = [place for place, character in enumerate(text) if character.isalnum() or character in 'ーっ']
        return ''.join(text[place] for place in places), places
    before, after = letters(before)[0][-NEAR:], letters(after)[0][:NEAR]
    plain, places = letters(heard)
    if not before or not after:
        return False
    same = {}
    for mine, its, length in difflib.SequenceMatcher(None, before + after, plain, autojunk=False).get_matching_blocks():
        same.update((mine + step, its + step) for step in range(length))
    left = max((place for place in same if place < len(before)), default=None)
    right = min((place for place in same if place >= len(before)), default=None)
    if (left is None or right is None or len(before) - left > 4 or right - len(before) > 3
            or len(same) < 0.5 * len(before + after)):
        return False
    return not any(character in ENDS for character in heard[places[same[left]] + 1:places[same[right]]])


def compression_ratio(text):
    """As Whisper measures how repetitive a text is."""
    data = text.encode()
    return len(data) / len(zlib.compress(data)) if data else 1.0


def sound(audio, piece):
    return audio[round(piece['start'] * cuts.RATE):round(piece['end'] * cuts.RATE)]


def halves(audio, piece):
    """The piece as two, cut where it's quietest near the middle."""
    length = piece['end'] - piece['start']
    return [{side: piece['start'] + half[side] for side in half}
            for half in cuts.pieces(*cuts.listen(sound(audio, piece)), length, 0.7 * length)]


class CohereTranscriber:
    """The same calls as `WhisperTranscriber`. It always hears the whole file (there is no gate) and
    takes no prompt."""
    name = COHERE

    def __init__(self, models_dir=None):
        self.models_dir = models_dir
        self.model = None
        self.processor = None
        self.lock = threading.Lock()

    @property
    def version(self):
        import transformers
        return f'transformers {transformers.__version__} ({REVISION[:7]})'

    @property
    def loaded(self):
        return self.model is not None

    def prompt_for(self, jellyfin=False):
        return ''

    @property
    def folder(self):
        return os.path.join(self.models_dir or '/models', COHERE_FOLDER)

    def check(self):
        """Raises ModelNotReady when the model can't run (not downloaded, or no PyTorch)."""
        check_ready(self.folder)

    def load(self):
        with self.lock:
            if self.model is None:
                self.check()
                log.info('loading %s', self.folder)
                try:
                    import torch
                    from transformers import AutoModelForSpeechSeq2Seq, AutoProcessor
                    from transformers.utils import logging as transformers_logging
                    transformers_logging.disable_progress_bar()
                    here = dict(local_files_only=True, trust_remote_code=False)
                    processor = AutoProcessor.from_pretrained(self.folder, **here)
                    # use_kernels would fetch faster code from the Hub at run time.
                    self.model = AutoModelForSpeechSeq2Seq.from_pretrained(
                        self.folder, dtype=torch.bfloat16, use_kernels=False, **here).to('cuda').eval()
                    self.model.generation_config.max_length = None  # MOST_TOKENS instead
                    self.processor = processor
                except Exception as error:
                    self.forget()
                    raise ModelNotLoaded(f'{self.name} couldn’t be loaded: {error}') from error

    def forget(self):
        self.model = self.processor = None
        gc.collect()
        torch = sys.modules.get('torch')  # not there when it's what couldn't be loaded
        if torch is not None and torch.cuda.is_available():
            torch.cuda.empty_cache()

    def unload(self):
        with self.lock:
            self.forget()  # loaded or not: a load that failed halfway leaves something too

    def transcribe(self, wav, progress=lambda seconds: None, prompt=''):
        self.load()
        audio, pieces, heard = ungated(wav, LONGEST)
        # Pieces of about the same length together (the short ones are padded to the longest), and the
        # longest first: PyTorch keeps the memory it took, and the rest fits in it. The other way round it
        # took over 10 GB on a long file.
        order = sorted(pieces, key=lambda piece: piece['start'] - piece['end'])
        segments, done = [], 0.0
        # Over and over the same word is the model stuck, and what's said after it is lost: such a piece is
        # heard again in two, cut where it's quietest, and only then cut short.
        for first in (True, False):
            stuck = []
            for at in range(0, len(order), BATCH_SIZE):
                batch = order[at:at + BATCH_SIZE]
                sounds = [sound(audio, piece) for piece in batch]
                for piece, (text, parts, timed, confidence) in zip(batch, self.read(sounds)):
                    words = [Word(*word, confidence) for word in placed(parts, timed, piece['start'], piece['end'])]
                    kept = cuts.unstuck(words)
                    if first and kept is not words:
                        stuck.append(piece)
                        continue
                    segments.append((piece['start'], Segment(
                        words=kept, avg_logprob=math.log(max(confidence, 1e-9)),
                        compression_ratio=compression_ratio(text), gated=False, heard=heard)))
                    done += piece['end'] - piece['start']
                progress(done)
            order = [half for piece in stuck for half in halves(audio, piece)]
        segments.sort(key=lambda one: one[0])
        self.join(audio, segments, lambda: progress(done))
        return [segment for _, segment in segments]

    def join(self, audio, segments, progress):
        """Takes out the 。 at the end of a piece where the sentence goes on in the next one: its last word
        leads on, and the model, hearing both sides of the cut as one, ends no sentence there. Nothing
        else changes. `segments`: [(start, Segment)] in order."""
        seconds = len(audio) / cuts.RATE
        joins = []
        for (_, segment), (cut, following) in zip(segments, segments[1:]):
            before, after = (''.join(word.text for word in one.words) for one in (segment, following))
            if after.strip() and leads_on(before):
                joins.append(({'start': max(cut - AROUND, 0.0), 'end': min(cut + AROUND, seconds)}, segment.words[-1], before, after))
        joins.sort(key=lambda join: join[0]['start'] - join[0]['end'])  # the longest first, as the pieces
        for at in range(0, len(joins), BATCH_SIZE):
            batch = joins[at:at + BATCH_SIZE]
            try:
                texts = [text for text, *_ in self.read([sound(audio, around) for around, *_ in batch])]
            except Exception as error:
                if isinstance(error, MemoryError) or 'out of memory' in str(error).lower():
                    raise  # the worker waits and tries the job again
                log.warning('%d cuts couldn’t be heard again, so their 。 stay: %s', len(batch), error)
                continue
            for (_, word, before, after), heard in zip(batch, texts):
                if goes_on(before, after, heard):
                    word.text = ''.join(word.text.rsplit('。', 1))
            progress()

    def read(self, sounds):
        """For each of `sounds`: its text, that in `units`, the words the model timed, and how sure it
        was of the whole (0-1)."""
        import torch
        inputs = self.processor.apply_transcription_request(sounds, language='ja').to(self.model.device, dtype=self.model.dtype)
        with torch.inference_mode():
            made = self.model.generate(**inputs, max_new_tokens=MOST_TOKENS, return_alignment_logits=True, output_scores=True)
            scores = self.model.compute_transition_scores(made.sequences, made.scores, normalize_logits=True)
        # Pieces that were done before the longest one are filled up with padding.
        real = made.sequences[:, -scores.shape[1]:] != self.model.config.pad_token_id
        texts = self.processor.decode(made.sequences, skip_special_tokens=True)
        tokenizer = self.processor.tokenizer
        parts = [units(text, tokenizer(text, add_special_tokens=False, return_offsets_mapping=True)['offset_mapping'])
                 for text in texts]
        # Asked to time Japanese, the model's processor goes by tokens, and leaves out the kanji that
        # are several (革 in 革命家). So the words are given to it as words, with spaces.
        spaced = [' '.join(''.join(part.split()) for part in row) for row in parts]
        aligned = self.processor.align_word_timestamps(spaced, made.alignment_logits, inputs['attention_mask'], language='en')
        for text, row, times, score, tokens in zip(texts, parts, aligned, scores, real):
            yield (text, row, [(word['text'], *word['timestamp']) for word in times['chunks']],
                   round(float(score[tokens].float().mean().exp()), 3) if tokens.any() else 0.0)
