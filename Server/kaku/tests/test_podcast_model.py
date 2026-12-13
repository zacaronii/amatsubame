"""Podcasts' own model: which jobs it gets, what it leaves alone, and every word with a time."""
import os
from dataclasses import replace

import numpy as np
import pytest
from test_ui_settings import change, setup

from conftest import NOW, FakeAudiobookshelf, FakeJellyfin, FakeTranscriber
from kaku import cohere, cuts, fetch
from kaku.cohere import COHERE, COHERE_FOLDER, CohereTranscriber, goes_on, leads_on, placed, units
from kaku.config import Config
from kaku.db import BACKLOG
from kaku.main import build
from kaku.pipeline import ModelNotReady
from kaku.split import Word
from kaku.transcript import Segment, sentences
from kaku.worker import is_kakus_trouble


@pytest.fixture(autouse=True)
def with_pytorch(monkeypatch):
    """The tests run in an image without it too."""
    monkeypatch.setattr(cohere, 'has_pytorch', lambda: True)


# The words

def tokens(*texts):
    """Offsets as a tokenizer gives them, one token per text; a number is that many tokens for one character."""
    out, at = [], 0
    for text in texts:
        times, length = (text, 1) if isinstance(text, int) else (1, len(text))
        out += [(at, at + length)] * times
        at += length
    return out


def test_all_of_the_text_is_in_the_words():
    text = '「猫」が、3匹。 うん!?'
    parts = units(text, [(0, 1), *tokens('「', 3, '」', 'が', '、', '3', '匹', '。'), (9, 11), (11, 12), (12, 13)])
    assert parts == ['「猫」', 'が、', '3', '匹。', ' うん!?'] and ''.join(parts) == text
    assert units('鯨', [(0, 0), (0, 1), (0, 1), (0, 1)]) == ['鯨'], 'bytes of one character'
    assert units('ねえ', [(0, 1)]) == ['ね', 'え'], 'nothing is lost when a token is missing'
    assert units('…。', tokens('…', '。')) == [] and units('', []) == [], 'marks alone are no words'


def test_the_models_times_are_the_episodes():
    assert placed(['朝', 'だ。'], [('朝', 0.5, 0.9), ('だ。', 0.9, 1.2)], 30.0, 45.0) == [('朝', 30.5, 30.9), ('だ。', 30.9, 31.2)]
    # One past the end of its piece, and one written another way (full width).
    assert placed(['Ａ', 'だ'], [('A', 0.5, 0.9), ('だ', 14.8, 15.3)], 30.0, 45.0) == [('Ａ', 30.5, 30.9), ('だ', 44.8, 45.0)]


@pytest.mark.parametrize('timed', [
    [('鯨', 1.0, 1.4), ('た', 3.0, 3.2)],                     # room between them
    [('鯨', 1.0, 1.4), ('た', 1.4, 1.6)],                     # none
    [('た', 3.0, 3.2)], [('鯨', 1.0, 1.4)], [],               # the first, the last, all
    [('雲', 1.0, 1.4), ('た', 3.0, 3.2)],                     # times of something else
])
def test_a_word_without_a_time_gets_one_between_its_neighbours(timed):
    parts = ['鯨', '潮', '吹い', 'た']
    words = placed(parts, timed, 60.0, 75.0)
    assert [text for text, _, _ in words] == parts
    assert all(60 <= start < end <= 75 for _, start, end in words)
    assert all(one[2] <= other[1] + 1e-9 for one, other in zip(words, words[1:])), 'in order'
    if len(timed) == 2 and timed[0][0] == '鯨':
        assert words[3][1:] == pytest.approx((60 + timed[1][1], 60 + timed[1][2])), 'those it timed keep their times'


# Its transcriber, with the model itself made up

@pytest.fixture
def transcriber(monkeypatch):
    """30 s in two pieces; the model gives them in its own order."""
    monkeypatch.setattr(cohere, 'ungated', lambda wav, longest: (
        [0] * 30 * 16000, [{'start': 0.0, 'end': 15.0}, {'start': 15.0, 'end': 24.0}, {'start': 24.0, 'end': 30.0}], [(14.0, 20.0)]))
    made = CohereTranscriber()
    monkeypatch.setattr(made, 'load', lambda: None)
    said = {15: ('朝だ。', ['朝', 'だ。'], [('朝', 1.0, 1.5), ('だ。', 1.5, 2.0)], 0.9),
            9: ('うん。', ['うん。'], [('うん。', 0.5, 1.0)], 0.8),
            6: ('ぺろっ。', ['ぺろっ。'], [('ぺろっ。', 1.0, 2.0)], 0.7)}
    monkeypatch.setattr(made, 'read', lambda sounds: [said[len(sound) // 16000] for sound in sounds])
    return made


def test_the_pieces_come_back_in_order_and_the_protections_apply(transcriber):
    heard = []
    segments = transcriber.transcribe('audio.wav', heard.append)
    assert heard == [30.0]
    assert [word.text for segment in segments for word in segment.words] == ['朝', 'だ。', 'うん。', 'ぺろっ。']
    assert (segments[1].words[0].start, segments[1].words[0].end) == (15.5, 16.0)
    assert [line['text'] for line in sentences(segments)] == ['朝だ。', 'うん。'], 'no mouth sounds where nobody speaks'


def test_a_piece_the_model_is_stuck_in_is_heard_again_in_two(transcriber, monkeypatch):
    stuck = ['る'] * 60
    loop = (''.join(stuck), stuck, [('る', index / 10, index / 10 + 0.1) for index in range(60)], 0.5)
    heard = []

    def read(sounds):
        heard.append([len(sound) // 16000 for sound in sounds])
        return [(f'{size}。', [f'{size}。'], [(f'{size}。', 1.0, 1.5)], 0.9) if size in (6, 9, 8) else loop
                for size in heard[-1]]
    monkeypatch.setattr(transcriber, 'read', read)
    monkeypatch.setattr(cohere, 'halves', lambda audio, piece: [{'start': 0.0, 'end': 8.0}, {'start': 8.0, 'end': 15.0}])
    segments = transcriber.transcribe('audio.wav')
    assert heard == [[15, 9, 6], [8, 7]], 'once more, and no more'
    assert [''.join(word.text for word in segment.words) for segment in segments] == ['8。', 'る' * 5, '9。', '6。']
    assert segments[1].looping and segments[1].words[0].start == 8.0


def test_the_two_halves_meet_where_it_is_quietest(monkeypatch):
    def listen(audio):
        speech = np.ones(len(audio) // cuts.WINDOW)
        speech[200:206] = 0  # 6.4 s in
        return speech, speech
    monkeypatch.setattr(cuts, 'listen', listen)
    one, other = cohere.halves(np.zeros(60 * cuts.RATE, dtype='float32'), {'start': 30.0, 'end': 44.0})
    assert one['start'] == 30 and one['end'] == other['start'] == pytest.approx(36.5, abs=0.1) and other['end'] == 44


# The 。 at a cut

@pytest.mark.parametrize('text, leads', [
    ('犬が庭で。', True), ('その。', True), ('こんな。', True), ('走って。 ', True),
    ('走ったから。', False), ('走ったけど。', False), ('走ったけれども。', False), ('走ったし。', False), ('走ったので。', False),
    ('犬が走った。', False), ('走ります。', False), ('庭で', False), ('庭で?', False), ('。', False), ('', False)])
def test_only_a_word_that_leads_on_may_lose_its_mark(text, leads):
    assert leads_on(text) is leads


def test_whether_the_sentence_goes_on_is_read_where_the_pieces_meet():
    before, after = '朝になった。犬が庭で。', '走り回った。昼になった。'
    assert goes_on(before, after, 'なった。犬が庭で走り回った。昼に')
    assert goes_on(before, after, 'なった。犬が、庭で、走り回った')
    assert not goes_on(before, after, 'なった。犬が庭で。走り回った。昼に')
    assert not goes_on(before, after, 'なった犬が庭で?走り回った')
    for nothing in ('', '。', 'まったく違う話をしている', '朝になった。犬が庭で', '走り回った。昼になった'):
        assert not goes_on(before, after, nothing), 'the place has to be found'


def joined(heard, *texts, seconds=40):
    """The pieces' texts after `join`, and what was heard again. `texts`: (start, text); `heard`: what `read` answers."""
    transcriber, asked, steps = CohereTranscriber(), [], []

    def read(sounds):
        asked.append([len(sound) / cuts.RATE for sound in sounds])
        answer = heard(len(asked)) if callable(heard) else heard
        return [(answer, [], [], 0.9) for _ in sounds]
    transcriber.read = read
    segments = [(start, Segment(words=[Word(part, start + at, start + at + 0.5) for at, part in enumerate(text.split('|')) if part],
                                gated=False)) for start, text in texts]
    times = [(word.start, word.end) for _, segment in segments for word in segment.words]
    transcriber.join(np.zeros(seconds * cuts.RATE, dtype='float32'), segments, lambda: steps.append(1))
    assert times == [(word.start, word.end) for _, segment in segments for word in segment.words]
    return ['|'.join(word.text for word in segment.words) for _, segment in segments], asked


def test_a_mark_in_the_middle_of_a_sentence_goes():
    assert joined('犬が庭で走り回った', (0, '朝だ。|犬が|庭で。'), (14, '走り|回った。')) == (['朝だ。|犬が|庭で', '走り|回った。'], [[10]])


def test_every_other_mark_stays():
    def same(heard, *texts):
        after, asked = joined(heard, *texts)
        assert after == [text for _, text in texts]
        return asked
    assert same('犬が庭で。走り回った', (0, '犬が|庭で。'), (14, '走り|回った。')) == [[10]], 'the model ends it there again'
    assert same('犬が走った。昼になった', (0, '犬が|走った。'), (14, '昼に|なった。')) == [], 'a true end isn’t even heard again'
    assert same('走ったから昼になった', (0, '走った|から。'), (14, '昼に|なった。')) == []
    assert same('犬が庭で走り回った', (0, '犬が|庭で?'), (14, '走り|回った。')) == []
    assert same('犬が庭で走り回った', (0, '犬が|庭で。')) == [], 'the last piece has nothing after it'
    assert same('犬が庭で走り回った', (0, ''), (12, '犬が|庭で。'), (24, ''), (36, '走り|回った。')) == [], 'nor one before a silent piece'


def test_the_first_and_the_last_cut_are_heard_as_far_as_there_is_sound():
    after, asked = joined('犬が庭で走り回って昼になった', (0, '犬が|庭で。'), (3, '走り|回って。'), (18, '昼に|なって。'), (38, '夜。'))
    assert asked == [[10, 8, 7]], 'the longest first'
    assert after[:2] == ['犬が|庭で', '走り|回って']


def test_the_marks_stay_when_the_sound_cant_be_heard_again():
    texts = [(14 * at, '犬が|庭で。') if at % 2 == 0 else (14 * at, '走り|回った。') for at in range(20)]

    def heard(time):
        if time == 1:
            raise RuntimeError('no such kernel')
        return '犬が庭で走り回った'
    after, asked = joined(heard, *texts, seconds=280)
    assert [len(sounds) for sounds in asked] == [8, 2]
    assert [text for text in after if text.startswith('犬')] == ['犬が|庭で。'] * 8 + ['犬が|庭で'] * 2
    assert len(after) == 20


def test_out_of_memory_while_hearing_again_is_kakus_trouble():
    def heard(time):
        raise RuntimeError('CUDA out of memory. Tried to allocate 1 GiB')
    with pytest.raises(RuntimeError) as raised:
        joined(heard, (0, '犬が|庭で。'), (14, '走り|回った。'))
    assert is_kakus_trouble(raised.value)


def test_the_line_goes_on_over_the_cut(transcriber, monkeypatch):
    said = {15: ('犬が庭で。', ['犬が', '庭で。'], [('犬が', 13.5, 14.0), ('庭で。', 14.0, 14.5)], 0.9),
            9: ('走った。', ['走った。'], [('走った。', 0.2, 1.0)], 0.8), 6: ('', [], [], 0.0), 10: ('犬が庭で走った', [], [], 0.9)}
    monkeypatch.setattr(transcriber, 'read', lambda sounds: [said[len(sound) // 16000] for sound in sounds])
    assert [line['text'] for line in sentences(transcriber.transcribe('audio.wav'))] == ['犬が庭で走った。']


def test_it_takes_no_prompt():
    assert CohereTranscriber().prompt_for() == '' and CohereTranscriber().prompt_for(jellyfin=True) == ''


# Which model a job gets

class FakeCohere(FakeTranscriber):
    version = 'fake cohere'

    def __init__(self):
        super().__init__(COHERE, prompt='')


@pytest.fixture
def both(service):
    podcasts = service.worker.podcast_transcriber = FakeCohere()
    service.worker.podcast_model = COHERE
    api = service.audiobookshelf
    service.db.sync_libraries(api.libraries())
    for library in ('lib-1', 'lib-2'):
        service.db.set_enabled(library, True)
    service.db.offer(api.episode('item-1', 'episode-1'), BACKLOG, 'x', now=NOW)
    return service, podcasts


def test_podcasts_get_their_model_and_the_rest_keep_theirs(both):
    service, podcasts = both
    worker, db = service.worker, service.db
    assert worker.run_once()
    made = worker.saved({'item_id': 'item-1', 'episode_id': 'episode-1'})
    assert made['source']['model'] == COHERE and made['source']['modelVersion'] == 'fake cohere'
    assert db.transcript('item-1', 'episode-1')['model'].startswith(f'{COHERE}/')
    assert podcasts.prompts == [''] and not service.transcriber.calls
    db.offer(service.audiobookshelf.episode('book-1', ''), BACKLOG, 'x', now=NOW)
    db.offer(service.jellyfin.episode('jf-anime-1'), BACKLOG, 'x', now=NOW + 1)
    assert worker.run_once() and worker.run_once()
    assert len(service.transcriber.calls) == 2 and len(podcasts.calls) == 1
    assert db.transcript('book-1', '')['model'].startswith('large-v3/')


def test_only_one_model_is_loaded_at_a_time(both):
    service, podcasts = both
    service.transcriber.loaded = True
    assert service.worker.run_once() and podcasts.loaded and not service.transcriber.loaded
    service.db.offer(service.audiobookshelf.episode('book-1', ''), BACKLOG, 'x', now=NOW)
    assert service.worker.run_once() and service.transcriber.loaded and not podcasts.loaded


def test_without_the_setting_podcasts_go_to_the_model_too(both):
    service, podcasts = both
    service.worker.podcast_model = ''
    podcasts.not_ready = 'not downloaded'
    assert service.worker.run_once() and service.transcriber.calls and not podcasts.calls
    assert service.worker.model_error is None


def test_changing_it_queues_nothing(both):
    service, _ = both
    service.poller.poll_once(now=NOW)
    while service.worker.run_once():
        pass
    for model in ('', COHERE):
        service.worker.podcast_model = model
        assert service.poller.poll_once(now=NOW + 1000) == 0


def test_only_podcasts_wait_for_a_model_that_isnt_there(both):
    service, podcasts = both
    podcasts.not_ready = 'No cohere-transcribe-2'
    service.db.offer(service.audiobookshelf.episode('book-1', ''), BACKLOG, 'x', now=NOW + 5)
    assert service.worker.run_once() and not service.worker.run_once()
    assert service.db.transcript('book-1', '') and service.db.job('item-1', 'episode-1')['state'] == 'queued'
    assert service.worker.model_error == 'No cohere-transcribe-2'
    podcasts.not_ready = None
    assert service.worker.run_once() and service.worker.model_error is None


def test_out_of_memory_waits_and_gives_back_what_it_has(both, monkeypatch):
    service, podcasts = both

    def full(*_, **__):
        podcasts.loaded = True
        raise RuntimeError('CUDA out of memory. Tried to allocate 2 GiB')
    monkeypatch.setattr(podcasts, 'transcribe', full)
    assert service.worker.run_once()
    assert service.db.job('item-1', 'episode-1')['state'] == 'queued' and service.worker.trouble
    assert not podcasts.loaded and not service.worker.run_once(), 'the queue waits'


def test_both_are_unloaded_when_idle(both):
    service, podcasts = both
    podcasts.loaded = service.transcriber.loaded = True
    assert service.worker.loaded == [service.transcriber, podcasts]


# The setting

def test_the_setting():
    env = {'AUDIOBOOKSHELF_URL': 'http://abs.test', 'AUDIOBOOKSHELF_API_KEY': 'k', 'KAKU_API_TOKEN': 't'}
    assert Config.from_env(env).podcast_model == '' == Config.from_env({**env, 'KAKU_PODCAST_MODEL': 'same'}).podcast_model
    assert Config.from_env({**env, 'KAKU_PODCAST_MODEL': COHERE}).podcast_model == COHERE
    with pytest.raises(SystemExit):
        Config.from_env({**env, 'KAKU_PODCAST_MODEL': 'coheer'})


def downloaded(models, revision=cohere.REVISION):
    folder = models / COHERE_FOLDER
    folder.mkdir(parents=True, exist_ok=True)
    (folder / 'model.safetensors').write_bytes(b'weights')
    (folder / cohere.DONE).write_text(revision + '\n')
    return str(folder)


def test_the_settings_page_changes_it(service, tmp_path):
    service.config = replace(service.config, models_dir=str(tmp_path / 'models'))
    api, headers = setup(service)
    assert '<option value="same" selected>Same as Model</option>' in api.get('/ui/settings', headers=headers).text
    refused = change(api, headers, 'podcast_model', COHERE)
    assert refused.status_code == 400 and 'get-podcast-model.sh' in refused.text
    assert change(api, headers, 'podcast_model', 'other').status_code == 400
    downloaded(tmp_path / 'models')
    assert change(api, headers, 'podcast_model', COHERE).status_code == 200
    assert service.worker.podcast_model == COHERE and '<dt>Podcast model' in api.get('/ui', headers=headers).text
    again = build(service.config, transcriber=FakeTranscriber(), audiobookshelf=FakeAudiobookshelf(), jellyfin=FakeJellyfin())
    assert again.worker.podcast_model == COHERE, 'kept over a restart'
    assert change(api, headers, 'podcast_model', 'same').status_code == 200 and service.worker.podcast_model == ''
    assert '<dt>Podcast model' not in api.get('/ui', headers=headers).text


# The download

def test_an_image_without_pytorch_says_so(tmp_path, monkeypatch):
    downloaded(tmp_path)
    monkeypatch.setattr(cohere, 'has_pytorch', lambda: False)
    with pytest.raises(ModelNotReady, match='KAKU_PODCASTS=on'):
        CohereTranscriber(str(tmp_path)).check()


def test_only_the_pinned_revision_counts(tmp_path):
    with pytest.raises(ModelNotReady):
        CohereTranscriber(str(tmp_path)).check()
    folder = downloaded(tmp_path)
    CohereTranscriber(str(tmp_path)).check()
    downloaded(tmp_path, revision='main')
    with pytest.raises(ModelNotReady):
        cohere.check_downloaded(folder)


def test_the_download_is_pinned_and_checked(tmp_path, monkeypatch):
    import huggingface_hub
    asked = []

    def snapshot(repository, revision, local_dir, allow_patterns):
        asked.append((repository, revision, allow_patterns))
        os.makedirs(local_dir, exist_ok=True)
        with open(os.path.join(local_dir, 'model.safetensors'), 'wb') as file:
            file.write(b'weights')
    monkeypatch.setattr(huggingface_hub, 'snapshot_download', snapshot)
    with pytest.raises(SystemExit):
        fetch.main(['--models', str(tmp_path)])
    with pytest.raises(ModelNotReady):
        CohereTranscriber(str(tmp_path)).check()
    monkeypatch.setattr(fetch, 'WEIGHTS_SHA256', fetch.sha256(tmp_path / f'{COHERE_FOLDER}.tmp' / 'model.safetensors'))
    fetch.main(['--models', str(tmp_path)])
    CohereTranscriber(str(tmp_path)).check()
    fetch.main(['--models', str(tmp_path)])
    assert len(asked) == 2 and asked[0][:2] == (cohere.REPOSITORY, cohere.REVISION), 'not again once it is there'
    assert not any(name.endswith('.py') for name in asked[0][2])
