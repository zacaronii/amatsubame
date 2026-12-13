"""The speech gate off: cuts over the whole audio, and stuck repetitions out without the real ones."""
import sys
import types

import numpy as np
import pytest
from test_pipeline import loaded
from test_ui_settings import change, setup

from conftest import FakeAudiobookshelf, FakeJellyfin, FakeTranscriber
from kaku import cuts
from kaku.config import Config
from kaku.main import build
from kaku.pipeline import WhisperTranscriber
from kaku.split import Word, split
from kaku.transcript import Segment, sentences

STEP = cuts.WINDOW / cuts.RATE


def said(*texts, pace=0.25, start=0.0):
    """Words one after another, `pace` seconds each."""
    return [Word(text, start + index * pace, start + (index + 1) * pace) for index, text in enumerate(texts)]


def text(words):
    return ''.join(word.text for word in words)


# The cuts

def windows(seconds):
    return int(seconds / STEP)


@pytest.mark.parametrize('seconds', [0.5, 14.9, 15.1, 16, 31, 600, 1437.3])
@pytest.mark.parametrize('longest', [5, 15, 30])
def test_the_pieces_cover_everything_once(seconds, longest):
    speech = np.random.default_rng(1).random(int(np.ceil(seconds / STEP)))
    pieces = cuts.pieces(speech, speech, seconds, longest)
    assert pieces[0]['start'] == 0 and pieces[-1]['end'] == seconds
    assert all(one['end'] == other['start'] for one, other in zip(pieces, pieces[1:])), 'no gap and no overlap'
    lengths = [piece['end'] - piece['start'] for piece in pieces]
    assert max(lengths) <= longest + cuts.MIN_PIECE and min(lengths) > 0
    assert len(pieces) == 1 or min(lengths) >= cuts.MIN_PIECE


def test_a_cut_falls_in_the_pause():
    speech = np.ones(windows(25))
    speech[windows(11):windows(11.5)] = 0
    pieces = cuts.pieces(speech, speech, 25.0)
    assert 11 < pieces[0]['end'] < 11.6


def test_without_a_pause_in_the_speech_the_quietest_moment_is_cut():
    speech, loudness = np.ones(windows(25)), np.ones(windows(25))
    loudness[windows(9):windows(9.5)] = 0.2
    assert 9 < cuts.pieces(speech, loudness, 25.0)[0]['end'] < 9.6


def test_no_audio_no_pieces():
    assert cuts.pieces(np.array([]), np.array([]), 0.0) == []


# Stuck repetitions

@pytest.mark.parametrize('line', [
    ['はい', 'はい', 'はい', 'はい'],
    ['はい。'] * 6,
    ['あ', 'は'] + ['は'] * 9 + ['!'],
    ['ふ'] * 10,
    ['オラ'] * 12,
    ['走れ'] * 10 + ['ェ!'],
    ['ありがとう!'] * 7,
    ['早く', '早く', '早く', '早く', '朝ごはん', 'だよ'],
    ['数えて', '数えて', '数えて', '数えて', 'ね'],
    ['りんご'] * 5 + ['と'],
    ['ラララ', 'ラララ', 'ラー', '、'] * 4,
])
def test_real_repetition_stays(line):
    words = said(*line)
    assert cuts.unstuck(words) == words and text(words) == ''.join(line)


def test_a_chant_at_a_persons_pace_stays():
    chant = said(*['わっしょい!'] * 15, pace=0.95)
    assert text(cuts.unstuck(chant)) == 'わっしょい!' * 15
    refrain = said(*['ゆらゆら、', '舟がゆく。'] * 4, pace=1.8)
    assert text(cuts.unstuck(refrain)) == 'ゆらゆら、舟がゆく。' * 4


@pytest.mark.parametrize('line, left', [
    (['る'] * 95, 'るるるるる'),
    (['ふっ'] * 49, 'ふっ' * 5),
    (['は', 'はは'] * 16, 'ははははは'),
    (['んっ', '、'] * 21, 'んっ、' * 5),
    (['あ'] * 40 + ['!'], 'あああああ!'),
    (['ちゅぱ'] * 30, 'ちゅぱ' * 5),
])
def test_a_stuck_repetition_is_cut_short(line, left):
    assert text(cuts.unstuck(said(*line, pace=0.1))) == left


def test_what_is_said_around_a_loop_keeps_its_words_and_times():
    before, loop = said('待', 'って', '!'), said(*['る'] * 40, pace=0.1, start=1.0)
    after = said('行く', 'ぞ', '。', start=6.0)
    out = cuts.unstuck(before + loop + after)
    assert text(out) == '待って!るるるるる行くぞ。'
    assert [(word.start, word.end) for word in out[:3] + out[-3:]] == [(0, .25), (.25, .5), (.5, .75), (6, 6.25), (6.25, 6.5), (6.5, 6.75)]
    assert all(one.end <= other.start + 1e-9 for one, other in zip(out, out[1:]))


def test_a_loop_inside_one_word_is_shortened():
    word = types.SimpleNamespace(text='うわ' + 'あ' * 60, start=3.0, end=5.0, probability=0.4)
    out = cuts.unstuck([word])
    assert out[0].text == 'うわ' + 'あ' * 5 and (out[0].start, out[0].end) == (3.0, 5.0)


# The same line again and again

def lines(*items, gated):
    return [item['text'] for item in sentences([Segment(words=[Word(t, s, s + 0.5) for t, s in items], gated=gated)])]


def test_a_refrain_stays_and_a_line_made_up_in_every_silence_goes():
    cheer = [('がんばれ!', index * 0.9) for index in range(5)]
    assert lines(*cheer, gated=False) == ['がんばれ!'] * 5
    silence = [('おやすみ。', index * 12.0) for index in range(6)]
    assert lines(*silence, gated=False) == ['おやすみ。']
    assert lines(*[('うん。', 0.0), ('うん。', 9.0)], gated=False) == ['うん。', 'うん。'], 'twice is an answer, not a loop'
    assert lines(*cheer, gated=True) == ['がんばれ!'], 'the gated rule is as it was'
    assert len(cuts.far_repeats(split([Word('はい。', index * 0.6, index * 0.6 + 0.5) for index in range(30)]))) == 22


# Mouth sounds where nobody speaks

def left(*items, heard, gated=False):
    words = [Word(text, start, end) for text, start, end in items]
    return [item['text'] for item in sentences([Segment(words=words, gated=gated, heard=heard)])]


@pytest.mark.parametrize('line', ['ちゅっ。', 'チュッ、チュパッ!', 'じゅる…れろれろ。', 'ごくっ。', 'ぺろっ♡!', 'んっ、ちゅう。'])
def test_mouth_sounds_go_only_where_no_speech_is_heard(line):
    items = ('おはよう。', 0.0, 1.0), (line, 5.0, 7.0), ('おやすみ。', 9.0, 10.0)
    without = ['おはよう。', 'おやすみ。']
    assert left(*items, heard=[(0.0, 1.4), (8.6, 10.4)]) == without
    assert left(*items, heard=[]) == without
    assert left(*items, heard=[(0.0, 5.3), (8.6, 10.4)]) == without, 'the speech before it reaches a little into it'
    assert left(*items, heard=[(0.0, 5.5), (8.6, 10.4)]) == ['おはよう。', line, 'おやすみ。'], 'a quarter of it is speech'
    assert left(*items, heard=[], gated=True) == ['おはよう。', line, 'おやすみ。'], 'the gate on changes nothing'


def test_a_sound_someone_says_stays():
    assert left(('チュピ、チュピ!', 5.0, 7.0), heard=[]) == ['チュピ、チュピ!'], 'not all of it is on the list'
    assert left(('ちゅーっ、ちゅー!', 5.0, 7.0), heard=[(4.6, 7.4)]) == ['ちゅーっ、ちゅー!']


@pytest.mark.parametrize('line', ['んっ', 'んっ、んっ…', 'ぱっ!', 'るるる', 'ん…?', '…', 'はぁ…', 'ちゅうしゃ。',
                                  'ちゅっ、して。', 'れろれろしないで!', 'ごくごく飲む。', '牛乳、ごくっ。', 'くん。'])
def test_anything_else_stays_where_no_speech_is_heard(line):
    assert left((line, 5.0, 7.0), heard=[]) == [line]


def test_a_long_line_of_mouth_sounds_is_quick_to_read():
    assert not cuts.mouth_sounds('ちゅくちゅっ' * 200 + '駅') and cuts.mouth_sounds('ちゅくちゅっ' * 200)


def test_where_the_gate_would_hear_speech():
    speech = np.zeros(windows(30))
    speech[100:200] = 0.9
    speech[150:154] = 0.1  # shorter than 160 ms: the same speech
    speech[170:180] = 0.4  # unsure isn't silence
    speech[206:210] = 0.6  # close enough for the padding to meet
    speech[400:401] = 0.5
    speech[600:700] = 0.45  # never sure: no speech
    ends = [(100 * STEP - 0.4, 210 * STEP + 0.4), (400 * STEP - 0.4, 401 * STEP + 0.4)]
    assert cuts.heard(speech, 30.0) == [pytest.approx(span) for span in ends]
    assert cuts.heard(np.ones(windows(3)), 3.0) == [(0, 3.0)] and cuts.heard(np.array([]), 0.0) == []


# The pipeline

@pytest.fixture
def decoded(monkeypatch):
    """faster-whisper's decoding and voice detection, made up: 40 s with a pause at 12 s."""
    audio = np.full(40 * cuts.RATE, 0.1, dtype='float32')
    audio[12 * cuts.RATE:int(12.4 * cuts.RATE)] = 0
    whisper, vad = types.ModuleType('faster_whisper'), types.ModuleType('faster_whisper.vad')
    whisper.decode_audio = lambda path, sampling_rate: audio
    vad.get_vad_model = lambda: lambda samples: (samples.reshape(-1, cuts.WINDOW).any(axis=1)).astype(float)
    monkeypatch.setitem(sys.modules, 'faster_whisper', whisper)
    monkeypatch.setitem(sys.modules, 'faster_whisper.vad', vad)
    return audio


def test_gate_off_gives_the_model_all_the_audio(decoded):
    transcriber = loaded(WhisperTranscriber(speech_gate=False))
    segments = transcriber.transcribe('audio.wav')
    options = transcriber.batched.calls[0]
    assert options['vad_filter'] is False and options['word_timestamps'] and options['beam_size'] == 5
    pieces = options['clip_timestamps']
    assert pieces[0]['start'] == 0 and pieces[-1]['end'] == 40 and 12 < pieces[0]['end'] < 12.5
    assert segments[0].gated is False and segments[0].words[0].text == 'はい'
    assert segments[0].heard == [(0, 40)], 'the pause is shorter than the padding around speech'


def test_gate_on_is_exactly_as_before(monkeypatch):
    monkeypatch.setattr(cuts, 'unstuck', lambda words: pytest.fail('only with the gate off'))
    transcriber = loaded(WhisperTranscriber())
    segments = transcriber.transcribe('audio.wav')
    options = transcriber.batched.calls[0]
    assert options['vad_filter'] is True and 'clip_timestamps' not in options
    assert segments[0].gated and segments[0].heard == ()


def test_an_empty_file_has_no_segments(decoded, monkeypatch):
    monkeypatch.setattr(sys.modules['faster_whisper'], 'decode_audio', lambda path, sampling_rate: np.array([], 'float32'))
    transcriber = loaded(WhisperTranscriber(speech_gate=False))
    assert transcriber.transcribe('audio.wav') == [] and not transcriber.batched.calls


def test_no_word_runs_past_its_cut(decoded):
    # Seen on real episodes: a last っ… timed up to a second into the next piece.
    def say(wav, clip_timestamps, **_):
        for piece in clip_timestamps:
            words = [types.SimpleNamespace(word=text, start=start, end=end, probability=0.9)
                     for text, start, end in (('うん', piece['start'] + 0.1, piece['start'] + 0.5),
                                              ('待って', piece['end'] - 0.4, piece['end'] + 0.3), ('…', piece['end'] + 0.3, piece['end'] + 0.8))]
            yield types.SimpleNamespace(words=words, no_speech_prob=0.0, avg_logprob=-0.1, compression_ratio=1.0,
                                        end=piece['end'], seek=int(piece['start'] * 100))
    transcriber = loaded(WhisperTranscriber(speech_gate=False))
    transcriber.batched = types.SimpleNamespace(transcribe=lambda wav, **options: (say(wav, **options), None))
    words = [word for segment in transcriber.transcribe('audio.wav') for word in segment.words]
    assert len(words) >= 9 and all(word.start <= word.end for word in words)
    assert all(one.end <= other.start for one, other in zip(words, words[1:])), 'in order, over every cut'
    assert words[1].end - words[1].start == pytest.approx(0.4), 'a word is only shortened, never moved to another piece'


# The setting

def test_the_gate_is_on_unless_turned_off():
    env = {'AUDIOBOOKSHELF_URL': 'http://abs.test', 'AUDIOBOOKSHELF_API_KEY': 'k', 'KAKU_API_TOKEN': 't'}
    assert Config.from_env(env).speech_gate is True and Config.from_env({**env, 'KAKU_SPEECH_GATE': 'on'}).speech_gate is True
    assert Config.from_env({**env, 'KAKU_SPEECH_GATE': 'Off'}).speech_gate is False


def test_the_settings_page_switches_it(service):
    api, headers = setup(service)
    page = api.get('/ui/settings', headers=headers).text
    assert 'Speech gate' in page and '<option value="on" selected>On</option>' in page
    assert change(api, headers, 'speech_gate', 'maybe').status_code == 400
    answer = change(api, headers, 'speech_gate', 'off')
    assert answer.status_code == 200 and '<option value="off" selected>Off</option>' in answer.text
    assert service.transcriber.speech_gate is False
    again = build(service.config, transcriber=FakeTranscriber(), audiobookshelf=FakeAudiobookshelf(), jellyfin=FakeJellyfin())
    assert again.transcriber.speech_gate is False, 'kept over a restart'
    change(api, headers, 'speech_gate', action='setting-reset')
    assert service.transcriber.speech_gate is True
