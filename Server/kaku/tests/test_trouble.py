"""What goes wrong around a job (1.12.1): servers that stop, files cut off, results worse than what's
there, a database that can't be written, a crash."""
import http.server
import os
import shutil
import sqlite3
import threading
import time
import urllib.error
from dataclasses import replace

import pytest

from conftest import NOW
from test_api import AUTH, client
from test_libraries import queued, run_all
from test_queue import KEY, enable_podcasts

from kaku.audiobookshelf import Audiobookshelf
from kaku.db import LONGEST_PAUSE, MAX_ATTEMPTS, MAX_DROPS, Database
from kaku.db import NOW as ASKED
from kaku.transcript import Segment

FAR = NOW + 10_000_000


def down(service, error):
    """Audiobookshelf answers everything with `error`; returns what brings it back."""
    server = service.audiobookshelf
    real = server.get

    def get(path):
        raise error(path) if callable(error) else error
    server.get = get

    def back():
        server.get = real
        for name, (_, times, reason) in list(service.worker.held.items()):
            service.worker.held[name] = (0, times, reason)  # the wait is over
    return back


def answer(code):
    return lambda path: urllib.error.HTTPError('http://abs.test' + path, code, 'No', {}, None)


def states(db):
    return {job['episode_id']: (job['state'], job['attempts']) for job in db.queue() + db.failed()}


# Servers that stop

@pytest.mark.parametrize('error', [urllib.error.URLError('Connection refused'), TimeoutError('timed out'), answer(502),
                                   answer(404), answer(401)])
def test_a_server_that_is_away_costs_no_attempts(service, error):
    """Refused, timed out, the proxy's 502 or 404: the queue waits, and goes on by itself."""
    worker, db = queued(service)
    back = down(service, error)
    for _ in range(5):
        run_all(service)
        worker.held = {name: (0, times, why) for name, (_, times, why) in worker.held.items()}
    assert states(db) == {'episode-1': ('queued', 0), 'episode-2': ('queued', 0)}
    assert 'isn’t answering' in db.queue()[0]['error']
    assert client(service).get('/health').json()['waitingFor'] == ['Audiobookshelf']
    back()
    run_all(service)
    assert db.counts() == {'done': 2} and worker.held == {}


def test_while_one_server_is_away_the_others_jobs_go_on(service):
    worker, db = queued(service)
    client(service).post('/jellyfin/jobs', headers=AUTH, json={'itemIds': ['jf-anime-1']})
    db.execute("UPDATE job SET priority = 2, added_at = 0 WHERE item_id LIKE 'jf:%'")  # last in line
    down(service, answer(503))
    assert worker.run_once(), 'Audiobookshelf is asked once'
    assert worker.run_once() and db.transcript('jf:jf-anime-1', ''), 'then Jellyfin’s job runs'
    assert not worker.run_once(), 'and nothing spins while it waits'


def test_the_wait_grows_to_five_minutes(service):
    worker = service.worker
    waits = []
    for _ in range(5):
        worker.hold('Audiobookshelf', 'away')
        waits.append(round(worker.held['Audiobookshelf'][0] - time.monotonic(), -1))
    assert waits == [60, 120, 240, 300, 300]
    assert not worker.is_due('Audiobookshelf') and worker.is_due('Jellyfin')


def test_an_episode_that_is_really_gone_fails_at_once(service):
    worker, db = queued(service)
    service.audiobookshelf.routes.pop('/api/items/item-1?expanded=1')
    assert worker.run_once()
    assert db.failed()[0]['error'] == 'The episode is no longer in Audiobookshelf.'


def test_what_a_server_cant_give_waits_and_never_fails(service):
    """The server answers, but not for this item (its disk is away, say): tried ever more seldom."""
    worker, db = queued(service)
    real = service.audiobookshelf.get
    service.audiobookshelf.get = lambda path: real(path) if path == '/api/libraries' else (_ for _ in ()).throw(answer(500)(path))
    assert worker.run_once()
    first = db.job('item-1', 'episode-1')
    assert (first['state'], first['attempts'], first['troubles']) == ('queued', 0, 1) and first['not_before'] > time.time() + 500
    assert worker.held == {} and worker.trouble is None
    for _ in range(50):
        db.execute('UPDATE job SET not_before = 0')
        run_all(service)
    assert states(db) == {'episode-1': ('queued', 0), 'episode-2': ('queued', 0)}
    wait = db.job('item-1', 'episode-1')['not_before'] - time.time()
    assert LONGEST_PAUSE - 60 < wait <= LONGEST_PAUSE
    service.audiobookshelf.get = real
    db.execute('UPDATE job SET not_before = 0')
    run_all(service)
    assert db.counts() == {'done': 2}


def takes_it_down(service, episode_id):
    """Audiobookshelf stops while it sends this episode's file, and is back for the next question."""
    server, real = service.audiobookshelf, service.audiobookshelf.download
    tried = []

    def download(episode, track, destination, check=None):
        if episode.episode_id != episode_id:
            return real(episode, track, destination, check)
        tried.append(episode_id)
        back = down(service, answer(502))
        try:
            server.must_answer()
        finally:
            back()
    server.download = download
    return tried


def waits_over(service):
    service.worker.held = {name: (0, times, why) for name, (_, times, why) in service.worker.held.items()}
    service.db.execute('UPDATE job SET not_before = 0')


def test_a_file_that_takes_its_server_down_doesnt_block_the_queue(service):
    worker, db = queued(service)
    tried = takes_it_down(service, 'episode-1')
    assert worker.run_once() and db.job('item-1', 'episode-1')['drops'] == 1
    worker.held = {name: (0, times, why) for name, (_, times, why) in worker.held.items()}
    assert worker.run_once() and db.job('item-1', 'episode-2')['state'] == 'done', 'the others go first'
    for _ in range(10):
        waits_over(service)
        run_all(service)
    job = db.job('item-1', 'episode-1')
    assert len(tried) == MAX_DROPS and job['state'] == 'failed'
    assert 'the server stopped answering 3 times while this was being fetched' in job['error']
    assert db.requeue('item-1', 'episode-1') and db.job('item-1', 'episode-1')['drops'] == 0


def test_an_item_that_takes_its_server_down_doesnt_block_the_queue_either(service):
    """Already when its details are asked for: the server had just answered, so it's this job."""
    worker, db = queued(service)
    real, stopped = service.audiobookshelf.get, []

    def get(path):
        if path.startswith('/api/items/'):
            stopped.append(path)
        if stopped:  # for this question and the next, which is whether it still answers
            if path == '/api/libraries':
                stopped.clear()
            raise answer(502)(path)
        return real(path)
    service.audiobookshelf.get = get
    for _ in range(20):
        waits_over(service)
        worker.run_once()
    assert {job['state'] for job in db.failed()} == {'failed'} and db.queue() == []


def test_a_server_that_goes_away_in_the_middle_of_a_job_costs_no_attempt(service):
    """And while it stays away no job goes to it: one stop counts once at most."""
    worker, db = queued(service)
    real, backs = service.audiobookshelf.download, []

    def download(*arguments):
        backs.append(down(service, answer(502)))
        service.audiobookshelf.must_answer()
    service.audiobookshelf.download = download
    assert worker.run_once()
    for _ in range(50):
        waits_over(service)
        assert not worker.run_once()
    assert db.job('item-1', 'episode-1')['drops'] == 1 and db.job('item-1', 'episode-1')['attempts'] == 0
    service.audiobookshelf.download = real
    backs[0]()
    waits_over(service)
    run_all(service)
    assert db.counts() == {'done': 2}


def test_the_api_says_when_a_server_is_away(service):
    down(service, answer(404))
    asked = client(service).post('/jobs', headers=AUTH, json={'itemId': 'item-1', 'episodeId': 'episode-1'})
    assert asked.status_code == 503 and 'Audiobookshelf isn’t answering' in asked.json()['detail']


def test_jobs_given_up_on_before_the_update_are_tried_again_once(service):
    worker, db = queued(service)
    path = service.config.data_dir + '/kaku.db'
    db.execute("UPDATE job SET state = 'failed', attempts = 3, error = '<urlopen error [Errno 111] Connection refused>' WHERE episode_id = 'episode-1'")
    db.execute("INSERT INTO job (item_id, episode_id, library_id, title, priority, added_at, queued_at, state, error, fingerprint) "
               "VALUES ('item-1', 'memory', 'lib-1', 'T', 1, 0, 0, 'failed', 'CUDA failed with error out of memory', '1:2:3.0')")
    db.execute("UPDATE job SET state = 'failed', attempts = 3, error = 'Invalid data found' WHERE episode_id = 'episode-2'")
    db.execute("DELETE FROM meta WHERE key = 'unreachable_revived'")
    reopened = Database(path)
    assert states(reopened) == {'memory': ('queued', 0), 'episode-1': ('queued', 0), 'episode-2': ('failed', 3)}
    reopened.execute("UPDATE job SET state = 'failed', attempts = 3, error = 'HTTP Error 502: Bad Gateway'")
    assert Database(path).queue() == [], 'only once'


# Files cut off

@pytest.fixture
def file_server():
    """Announces 1000 bytes; `handler.sends` of them arrive."""
    class Handler(http.server.BaseHTTPRequestHandler):
        sends = 1000

        def do_GET(self):
            self.send_response(200)
            if self.path == '/api/libraries':
                body = b'{"libraries": [{"id": "lib-1", "name": "Podcasts", "mediaType": "podcast"}]}'
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            self.send_header('Content-Length', '1000')
            self.end_headers()
            self.wfile.write(b'a' * Handler.sends)

        def log_message(self, *args):
            pass
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield f'http://127.0.0.1:{server.server_port}', Handler
    server.shutdown()
    server.server_close()


def real_downloads(service, url):
    real = Audiobookshelf(url, 'key')
    service.audiobookshelf.download = real.download


def test_a_download_cut_off_is_never_done(service, file_server):
    url, handler = file_server
    worker, db = queued(service)
    real_downloads(service, url)
    handler.sends = 300
    assert worker.run_once()
    job = db.job('item-1', 'episode-1')
    assert job['state'] == 'queued' and job['attempts'] == 0 and '300 of 1000 bytes' in job['error']
    assert db.transcript('item-1', 'episode-1') is None and service.transcriber.calls == []
    handler.sends = 1000
    db.execute('UPDATE job SET not_before = 0')
    run_all(service)
    assert db.counts() == {'done': 2}


def test_a_download_can_be_cancelled(service, file_server, tmp_path):
    url, _ = file_server
    episode = service.audiobookshelf.episode('item-1', 'episode-1')

    def check():
        raise InterruptedError
    with pytest.raises(InterruptedError):
        Audiobookshelf(url, 'key').download(episode, episode.tracks[0], str(tmp_path / 'file'), check)


def test_audio_that_comes_out_short_is_never_done(service):
    worker, db = queued(service)
    service.heard = 1000  # of 2179 s
    for _ in range(MAX_ATTEMPTS):
        db.execute("UPDATE job SET not_before = CASE episode_id WHEN 'episode-1' THEN 0 ELSE ? END", (time.time() + 3600,))
        assert worker.run_once()
    job = db.job('item-1', 'episode-1')
    assert job['state'] == 'failed' and 'only 16.7 of its 36.3 minutes' in job['error']
    assert service.transcriber.calls == []


def test_a_whole_file_shorter_than_its_header_says_is_taken(service):
    """An MP3 whose header is wrong, or only guessed from: there is no more of it."""
    worker, db = queued(service)
    service.heard, service.audiobookshelf.whole = 1000, True
    assert worker.run_once() and db.transcript('item-1', 'episode-1')


def test_only_a_file_of_the_known_size_is_whole(service, file_server, tmp_path):
    url, _ = file_server
    episode = service.audiobookshelf.episode('item-1', 'episode-1')
    for size, whole in ((1000, True), (0, True), (2000, False)):
        assert Audiobookshelf(url, 'key').download(episode, replace(episode.tracks[0], size=size), str(tmp_path / 'file')) is whole


def test_each_file_of_a_book_is_measured_before_its_padding(service):
    service.db.sync_libraries(service.audiobookshelf.libraries())
    episode = service.audiobookshelf.episode('book-1', '')
    service.db.offer(episode, ASKED, KEY)
    service.heard = 2000  # of 2700 s each
    assert service.worker.run_once()
    assert 'audio file 1 of 2: only 33.3 of its 45.0 minutes' in service.db.job('book-1', '')['error']
    assert not any('apad' in command for command in service.commands)


def test_a_jellyfin_stream_cut_off_is_never_done(service):
    client(service).post('/jellyfin/jobs', headers=AUTH, json={'itemIds': ['jf-anime-1']})
    service.heard, job = 100, lambda: service.db.job('jf:jf-anime-1', '')
    assert service.worker.run_once()
    assert (job()['state'], job()['attempts']) == ('queued', 1) and 'minutes could be read' in job()['error']
    # And when that's because Jellyfin stopped, it isn't the job's fault.
    service.db.execute('UPDATE job SET not_before = 0')
    real = service.jellyfin.get
    service.jellyfin.get = lambda path: real(path) if path.startswith('/Items') else (_ for _ in ()).throw(answer(503)(path))
    assert service.worker.run_once()
    assert (job()['state'], job()['attempts']) == ('queued', 1) and 'Jellyfin isn’t answering' in job()['error']


# Results worse than what's there

def lines(*ends):
    class Word:
        def __init__(self, end):
            self.text, self.start, self.end, self.probability = f'文{end}。', end - 1, end, 0.9
    return [Segment(words=[Word(end)]) for end in ends]


def transcribes(service, *results):
    results = list(results)
    service.transcriber.transcribe = lambda wav, progress=None, prompt='': results.pop(0)


def replaced_audio(service):
    """Episode 1 gets another file, and the poll sees it."""
    routes = service.audiobookshelf.routes
    routes['/api/libraries/lib-1/items?limit=100&page=0']['results'][0]['updatedAt'] += 1
    routes['/api/items/item-1?expanded=1']['media']['episodes'][0]['audioFile']['metadata']['size'] += 1
    assert service.poller.poll_once(now=NOW + 1) == 1


FULL = range(5, 2100, 30)


@pytest.mark.parametrize('worse, why', [
    ((), 'came out empty'), ((5, 60), 'nothing in 3'), ((2100,), 'nothing in 3'), ((*range(5, 600, 30), *range(1500, 2100, 30)), 'nothing in 1')])
def test_a_worse_transcript_never_replaces_the_old_one(service, worse, why):
    """Empty, cut off, only its last line, or a hole in the middle."""
    worker, db = queued(service)
    transcribes(service, lines(*FULL), lines(*worse), lines(*worse))
    assert worker.run_once()
    path = db.transcript('item-1', 'episode-1')['path']
    old = open(path, encoding='utf-8').read()
    db.cancel('item-1', 'episode-2')
    replaced_audio(service)
    assert worker.run_once()
    job = db.job('item-1', 'episode-1')
    assert job['state'] == 'failed' and why in job['error'] and 'the earlier one was kept' in job['error']
    assert open(path, encoding='utf-8').read() == old
    assert service.poller.poll_once(now=NOW + 2) == 0, 'not tried again by itself'
    # Asked for (Transcribe Again): it's taken, and the old one stays beside it.
    db.offer(service.audiobookshelf.episode('item-1', 'episode-1'), ASKED, KEY, force=True)
    assert worker.run_once() and db.job('item-1', 'episode-1')['state'] == 'done'
    assert open(path, encoding='utf-8').read() != old
    assert open(path + '.old', encoding='utf-8').read() == old and os.path.exists(path[:-4] + 'vtt.old')


def test_try_again_takes_what_was_refused(service):
    worker, db = queued(service)
    transcribes(service, lines(*FULL), lines(), lines())
    db.cancel('item-1', 'episode-2')
    assert worker.run_once()
    replaced_audio(service)
    assert worker.run_once() and db.job('item-1', 'episode-1')['state'] == 'failed'
    assert db.requeue('item-1', 'episode-1') and worker.run_once()
    assert db.job('item-1', 'episode-1')['state'] == 'done'


def test_a_slightly_different_transcript_replaces_the_old_one(service):
    worker, db = queued(service)
    transcribes(service, lines(*FULL), lines(*range(25, 1990, 45)))
    db.cancel('item-1', 'episode-2')
    assert worker.run_once()
    replaced_audio(service)
    assert worker.run_once() and db.job('item-1', 'episode-1')['state'] == 'done'


def test_the_one_kept_beside_isnt_lost_to_a_worse_one(service):
    """Good, then a bad one asked for twice: the good one is still there."""
    worker, db = queued(service)
    transcribes(service, lines(*FULL), lines(5), lines(7))
    assert worker.run_once()
    path = db.transcript('item-1', 'episode-1')['path']
    old = open(path, encoding='utf-8').read()
    for _ in range(2):
        db.offer(service.audiobookshelf.episode('item-1', 'episode-1'), ASKED, KEY, force=True)
        assert worker.run_once()
    assert open(path + '.old', encoding='utf-8').read() == old


def test_an_episode_without_speech_is_done_and_stays_done(service):
    worker, db = queued(service)
    transcribes(service, lines(), lines(), lines())
    run_all(service)
    assert db.counts() == {'done': 2}
    assert service.poller.poll_once(now=NOW + 1) == 0 and not worker.run_once()
    db.offer(service.audiobookshelf.episode('item-1', 'episode-1'), ASKED, KEY, force=True)
    assert worker.run_once() and db.job('item-1', 'episode-1')['state'] == 'done', 'empty over empty is fine'


# A database that can't be written, threads, /health

class Broken:
    """The database's connection, with writes to jobs (and the poll's times) failing while `on`."""
    def __init__(self, connection):
        self.connection, self.on = connection, False

    def execute(self, sql, arguments=()):
        if self.on and sql.lstrip().startswith(('UPDATE', 'INSERT', 'DELETE')):
            raise sqlite3.OperationalError('database or disk is full')
        return self.connection.execute(sql, arguments)

    def __getattr__(self, name):
        return getattr(self.connection, name)


def wait_for(what, seconds=10):
    end = time.monotonic() + seconds
    while not what():
        assert time.monotonic() < end, 'waited too long'
        time.sleep(0.01)


def test_the_worker_survives_a_database_that_cant_be_written(service):
    worker, db = queued(service)
    db.connection = broken = Broken(db.connection)
    service.transcriber.gate = threading.Event()
    stop = threading.Event()
    thread = threading.Thread(target=worker.run, args=(stop,), daemon=True)
    thread.start()
    try:
        wait_for(lambda: worker.current is not None and service.transcriber.calls)
        broken.on = True  # the disk fills up while it transcribes
        service.transcriber.gate.set()
        wait_for(lambda: worker.pulse.error)
        health = client(service).get('/health').json()
        assert health['ok'] is True and health['worker'] == {'state': 'failing', 'error': 'database or disk is full'}
        worker.wake.set()
        time.sleep(0.1)
        assert thread.is_alive()
        broken.on = False
        worker.wake.set()
        wait_for(lambda: db.counts() == {'done': 2})
        assert len(service.transcriber.calls) == 2, 'nothing transcribed twice'
        wait_for(lambda: client(service).get('/health').json()['worker']['state'] == 'ok')
    finally:
        stop.set()
        worker.wake.set()
        thread.join(5)


def test_finished_work_is_written_once_the_database_can_be(service):
    worker, db = queued(service)
    db.connection = broken = Broken(db.connection)
    finish = db.finish

    def failing(*arguments, **names):
        broken.on = True
        finish(*arguments, **names)
    db.finish = failing
    with pytest.raises(sqlite3.OperationalError):
        worker.run_once()
    assert db.job('item-1', 'episode-1')['state'] == 'running'
    broken.on, db.finish = False, finish
    run_all(service)
    assert db.counts() == {'done': 2} and len(service.transcriber.calls) == 2, 'nothing transcribed twice'
    assert len(db.history()) == 2


def test_the_poller_survives_a_database_that_cant_be_written(service):
    enable_podcasts(service)
    db, poller = service.db, service.poller
    db.connection = broken = Broken(db.connection)
    broken.on = True
    stop = threading.Event()
    thread = threading.Thread(target=poller.run, args=(stop,), daemon=True)
    thread.start()
    try:
        wait_for(lambda: poller.pulse.error)
        assert client(service).get('/health').json()['poller']['state'] == 'failing'
        broken.on = False
        poller.wake.set()
        wait_for(lambda: poller.pulse.state() == 'ok' and db.counts() == {'queued': 2})
    finally:
        stop.set()
        poller.wake.set()
        thread.join(5)


def test_a_long_check_gives_signs_of_life(service, monkeypatch):
    """After each podcast or book, so that a slow server with many isn't taken for a stuck poller."""
    enable_podcasts(service)
    beats = []
    monkeypatch.setattr(service.poller.pulse, 'beat', lambda rest=0: beats.append(rest))
    service.poller.poll_once(now=NOW)
    assert beats


def test_health_says_when_a_thread_is_dead_or_stuck(service):
    api = client(service)
    assert api.get('/health').json()['ok'] is True
    thread = threading.Thread(target=service.worker.pulse.start)
    thread.start()
    thread.join()
    health = api.get('/health')
    assert health.status_code == 200 and health.json()['ok'] is False and health.json()['worker']['state'] == 'dead'
    service.worker.pulse.start()
    service.worker.pulse.due = time.monotonic() - 1
    assert api.get('/health').json()['worker']['state'] == 'stuck'
    service.worker.pulse.beat()
    assert api.get('/health').json()['ok'] is True


def test_kakus_own_trouble_costs_no_attempts(service):
    worker, db = queued(service)

    def no_memory(wav, progress=None, prompt=''):
        raise RuntimeError('CUDA failed with error out of memory')
    service.transcriber.transcribe = no_memory
    assert worker.run_once()
    job = db.job('item-1', 'episode-1')
    assert (job['state'], job['attempts'], job['troubles']) == ('queued', 0, 1)
    # It would meet every job: the whole queue waits, and says so.
    assert not worker.run_once() and db.job('item-1', 'episode-2')['attempts'] == 0
    assert 'out of memory' in client(service).get('/health').json()['trouble']


def test_kakus_own_trouble_never_fails_the_queue(service):
    worker, db = queued(service)
    good = service.transcriber.transcribe
    service.transcriber.transcribe = lambda wav, progress=None, prompt='': (_ for _ in ()).throw(RuntimeError('CUDA out of memory'))
    waits = []
    for _ in range(40):
        db.execute('UPDATE job SET not_before = 0')
        assert worker.run_once()
        waits.append(round((worker.trouble[0] - time.monotonic()) / 60))
        worker.trouble = (0, *worker.trouble[1:])
    assert waits[:7] == [1, 2, 4, 8, 16, 30, 30] and db.counts() == {'queued': 2}
    service.transcriber.transcribe = good
    db.execute('UPDATE job SET not_before = 0')
    run_all(service)
    assert db.counts() == {'done': 2} and worker.trouble is None


# The transcripts' folder

def test_a_transcripts_folder_that_is_away_queues_nothing(service):
    worker, db = queued(service)
    run_all(service)
    folder = os.path.join(service.config.data_dir, 'transcripts')
    os.rename(folder, folder + '-away')
    for empty in (False, True):
        if empty:
            os.mkdir(folder)
        assert service.poller.poll_once(now=NOW + 1) == 0
        assert 'transcripts can’t be found' in client(service).get('/health').json()['lastPollError']
    os.rmdir(folder)
    os.rename(folder + '-away', folder)
    assert service.poller.poll_once(now=NOW + 2) == 0 and client(service).get('/health').json()['lastPollError'] is None
    assert db.counts() == {'done': 2}


def test_half_a_transcripts_folder_queues_nothing_either(service):
    worker, db = queued(service)
    run_all(service)
    path = db.transcript('item-1', 'episode-1')['path']
    for index in range(10):
        db.execute("INSERT INTO transcript VALUES ('other', ?, ?, '1:2:3.0', ?, 0)", (str(index), path if index < 5 else '/gone', KEY))
    os.remove(path)
    assert service.poller.poll_once(now=NOW + 1) == 0


def test_a_job_whose_transcript_is_back_isnt_done_again(service):
    """Queued in the moment its file was away."""
    worker, db = queued(service)
    run_all(service)
    done = len(service.transcriber.calls)
    path = db.transcript('item-1', 'episode-1')['path']
    os.rename(path, path + '-away')
    assert db.offer(service.audiobookshelf.episode('item-1', 'episode-1'), 1, KEY)
    os.rename(path + '-away', path)
    run_all(service)
    assert len(service.transcriber.calls) == done and db.counts() == {'done': 2} and len(db.history()) == 2


def test_a_job_queued_as_the_folder_went_waits(service):
    worker, db = queued(service)
    run_all(service)
    done = len(service.transcriber.calls)
    folder = os.path.join(service.config.data_dir, 'transcripts')
    os.rename(folder, folder + '-away')
    assert db.offer(service.audiobookshelf.episode('item-1', 'episode-1'), 1, KEY)
    run_all(service)
    assert len(service.transcriber.calls) == done and 'can’t be found' in worker.trouble[2]


def test_transcripts_really_gone_can_be_forgotten(service, monkeypatch, capsys):
    from kaku import forget
    worker, db = queued(service)
    run_all(service)
    shutil.rmtree(os.path.join(service.config.data_dir, 'transcripts'))
    monkeypatch.setattr(forget.Config, 'from_env', staticmethod(lambda: service.config))
    for arguments, told, queues in ((['--dry-run'], '2 of 2 transcripts have no file', 0), ([], '2 of 2 transcripts forgotten', 2)):
        monkeypatch.setattr('sys.argv', ['forget', *arguments])
        forget.main()
        assert told in capsys.readouterr().out and service.poller.poll_once(now=NOW + 1) == queues


def test_a_write_that_fails_leaves_no_file(tmp_path, monkeypatch):
    from kaku import transcript
    monkeypatch.setattr(transcript.os, 'replace', lambda *_: (_ for _ in ()).throw(OSError(28, 'No space left on device')))
    with pytest.raises(OSError):
        transcript.write(str(tmp_path), 'a', {'sentences': []})
    assert os.listdir(tmp_path) == []


# A crash, a stop

def test_a_file_that_kills_kaku_fails_and_the_queue_goes_on(service):
    worker, db = queued(service)
    path = service.config.data_dir + '/kaku.db'
    crashed = []
    for _ in range(MAX_ATTEMPTS):
        db.execute("UPDATE job SET not_before = 0 WHERE episode_id = 'episode-1'")
        crashed.append(db.claim()['episode_id'])  # and the process is killed
        db = Database(path)
    assert crashed == ['episode-1'] * MAX_ATTEMPTS
    job = db.job('item-1', 'episode-1')
    assert job['state'] == 'failed' and 'stopped unexpectedly' in job['error']
    assert db.claim()['episode_id'] == 'episode-2'


def test_after_a_crash_the_others_go_first(service):
    _, db = queued(service)
    db.claim()
    assert Database(service.config.data_dir + '/kaku.db').claim()['episode_id'] == 'episode-2'


def test_a_normal_stop_costs_nothing(service):
    _, db = queued(service)
    assert db.claim()['episode_id'] == 'episode-1'
    db.release_running()
    again = Database(service.config.data_dir + '/kaku.db').claim()
    assert (again['episode_id'], again['attempts']) == ('episode-1', 1)


def test_a_stop_signal_puts_the_running_job_back(service, monkeypatch):
    """uvicorn hands SIGTERM on once it has shut down, which would end Kaku before it can do that."""
    import signal

    from kaku import main
    _, db = queued(service)
    service.transcriber.gate = threading.Event()
    monkeypatch.setattr(main.Config, 'from_env', staticmethod(lambda: service.config))
    monkeypatch.setattr(main, 'build', lambda config: service)
    monkeypatch.setattr(main.logs, 'install', lambda secrets: None)

    def serve(app, **settings):
        wait_for(lambda: service.transcriber.calls)
        signal.raise_signal(signal.SIGTERM)
    monkeypatch.setattr(main.uvicorn, 'run', serve)
    before = signal.getsignal(signal.SIGTERM)
    try:
        with pytest.raises(SystemExit):
            main.main()
        job = db.job('item-1', 'episode-1')
        assert (job['state'], job['attempts'], job['not_before']) == ('queued', 0, 0)
    finally:
        signal.signal(signal.SIGTERM, before)
        service.poller.wake.set()
        service.transcriber.gate.set()
        wait_for(lambda: service.worker.current is None)


def test_left_over_audio_goes_at_start(service):
    from kaku.main import build
    left = os.path.join(service.config.data_dir, 'tmp', 'item-1-episode-1')
    os.makedirs(left)
    build(service.config, transcriber=service.transcriber, audiobookshelf=service.audiobookshelf)
    assert not os.path.exists(left)


def test_a_database_from_1_12_opens(tmp_path):
    path = str(tmp_path / 'kaku.db')
    Database(path)
    old = sqlite3.connect(path)
    old.execute('ALTER TABLE job DROP COLUMN troubles')
    old.execute("DELETE FROM meta")
    old.execute("INSERT INTO job (item_id, episode_id, library_id, title, priority, added_at, queued_at, state, fingerprint) "
                "VALUES ('i', 'e', 'l', 'T', 1, 0, 0, 'queued', '1:2:3.0')")
    old.commit()
    old.close()
    for _ in range(2):
        job = Database(path).job('i', 'e')
        assert (job['state'], job['troubles'], job['title']) == ('queued', 0, 'T')


def test_a_stop_by_the_old_version_costs_nothing(tmp_path):
    """1.12.0 left the running job running at every stop: the update isn't its third crash."""
    path = str(tmp_path / 'kaku.db')
    Database(path)
    old = sqlite3.connect(path)
    old.execute('ALTER TABLE job DROP COLUMN troubles')
    old.execute("INSERT INTO job (item_id, episode_id, library_id, title, priority, added_at, queued_at, state, attempts, fingerprint) "
                "VALUES ('i', 'e', 'l', 'T', 1, 0, 0, 'running', 3, '1:2:3.0')")
    old.commit()
    old.close()
    job = Database(path).job('i', 'e')
    assert (job['state'], job['attempts'], job['not_before']) == ('queued', 2, 0)


def test_a_wait_set_by_a_wrong_clock_is_over(service):
    """The clock was years ahead when the job failed."""
    _, db = queued(service)
    db.execute('UPDATE job SET not_before = ?', (NOW + 5 * 365 * 86400,))
    assert db.claim(now=NOW)['episode_id'] == 'episode-1'
    db.execute('UPDATE job SET not_before = ?', (NOW + LONGEST_PAUSE,))
    assert db.claim(now=NOW) is None


def test_a_job_that_fails_after_its_library_went_off_doesnt_come_back(service):
    _, db = queued(service)
    job = db.claim(now=NOW)
    db.set_enabled('lib-1', False)
    db.fail(job, 'broken', now=NOW)
    assert db.counts() == {}


def test_the_pages_queue_says_why_a_job_waits(service):
    from test_ui_actions import setup
    api, headers = setup(service)
    down(service, answer(503))
    service.worker.run_once()
    page = api.get('/ui/sections', headers=headers).text
    assert page.count('Audiobookshelf isn’t answering: HTTP Error 503') == 2 and 'Its jobs wait' in page


def test_the_page_says_when_kaku_itself_is_in_trouble(service):
    from test_ui_actions import setup
    api, headers = setup(service)
    service.worker.pulse.start()
    service.worker.pulse.error = 'database or disk is full'
    assert 'Transcribing isn’t working: database or disk is full' in api.get('/ui/sections', headers=headers).text
    service.worker.pulse.due = 0
    assert 'Transcribing has stopped: restart Kaku.' in api.get('/ui/sections', headers=headers).text
