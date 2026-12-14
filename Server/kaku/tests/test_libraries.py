"""Libraries, and which audio is still to be transcribed (1.12.1)."""
import os

import pytest

from conftest import NOW
from test_api import AUTH, client
from test_queue import KEY, enable_podcasts

from kaku.db import NOW as ASKED


def queued(service):
    enable_podcasts(service)
    service.poller.poll_once(now=NOW)
    return service.worker, service.db


def run_all(service):
    while service.worker.run_once():
        pass


def test_an_empty_answer_forgets_nothing(service):
    _, db = queued(service)
    service.audiobookshelf.routes['/api/libraries'] = {'libraries': []}
    service.poller.poll_once(now=NOW + 1)
    assert db.enabled_libraries() == ['lib-1'] and 'no libraries' in db.meta('last_poll_error')
    service.audiobookshelf.routes['/api/libraries'] = {'libraries': [{'id': 'lib-1', 'name': 'Podcasts', 'mediaType': 'podcast'}]}
    service.audiobookshelf.routes['/api/libraries/lib-1/items?limit=100&page=0'] = {'results': [], 'total': 0}
    service.poller.poll_once(now=NOW + 2)
    assert db.enabled_libraries() == ['lib-1'] and db.shows('lib-1') and db.counts() == {'queued': 2}
    assert [library['id'] for library in db.libraries()] == ['lib-1'], 'one really removed still goes'


def test_one_librarys_error_doesnt_stop_the_others(service):
    enable_podcasts(service)
    service.db.set_enabled('lib-2', True)
    service.audiobookshelf.routes.pop('/api/libraries/lib-1/items?limit=100&page=0')
    assert service.poller.poll_once(now=NOW) == 1
    assert service.db.queue()[0]['item_id'] == 'book-1'
    assert service.db.meta('last_poll_error').startswith('Podcasts: HTTP Error 404') and service.db.meta('last_poll')


def test_switching_libraries_keeps_what_was_asked_for(service):
    api = client(service)
    api.put('/libraries', headers=AUTH, json={'enabled': ['lib-1']})
    api.post('/jobs', headers=AUTH, json={'itemId': 'book-1'})  # its library is off
    service.poller.poll_once(now=NOW)
    api.put('/libraries', headers=AUTH, json={'enabled': ['lib-1', 'lib-0']})
    assert service.db.job('book-1', '') and service.db.counts() == {'queued': 3}
    api.post('/jobs', headers=AUTH, json={'itemId': 'item-1', 'episodeId': 'episode-2'})
    api.put('/libraries', headers=AUTH, json={'enabled': []})
    assert {job['item_id'] for job in service.db.queue()} == {'book-1', 'item-1'} and service.db.counts() == {'queued': 2}


# Transcripts and their audio

def test_a_transcript_whose_file_is_gone_is_made_again(service):
    worker, db = queued(service)
    run_all(service)
    api = client(service)
    os.remove(db.transcript('item-1', 'episode-1')['path'])
    assert api.get('/transcripts/item-1/episode-1', headers=AUTH).status_code in (202, 404)
    assert service.poller.poll_once(now=NOW + 1) == 1
    run_all(service)
    assert api.get('/transcripts/item-1/episode-1', headers=AUTH).status_code == 200


def test_a_file_that_moved_to_another_disk_isnt_transcribed_again(service):
    """Audiobookshelf 2.x's scan takes over a file's new inode (LibraryItemScanData.compareUpdateLibraryFile)
    and the item's updatedAt moves."""
    worker, db = queued(service)
    run_all(service)
    routes = service.audiobookshelf.routes
    routes['/api/libraries/lib-1/items?limit=100&page=0']['results'][0]['updatedAt'] += 1
    audio = routes['/api/items/item-1?expanded=1']['media']['episodes'][0]['audioFile']
    audio['ino'] = '999999'
    assert service.poller.poll_once(now=NOW + 1) == 0
    audio['metadata']['size'] += 1
    routes['/api/libraries/lib-1/items?limit=100&page=0']['results'][0]['updatedAt'] += 1
    assert service.poller.poll_once(now=NOW + 2) == 1, 'another file is'


def test_a_file_changed_behind_the_polls_back_is_transcribed_once(service):
    """The item's updatedAt didn't move, so the poll still had the old fingerprint."""
    worker, db = queued(service)
    service.audiobookshelf.routes['/api/items/item-1?expanded=1']['media']['episodes'][0]['audioFile']['metadata']['size'] += 1
    run_all(service)
    for round in range(3):
        assert service.poller.poll_once(now=NOW + round) == 0


def test_an_id_cant_lead_to_another_path(service):
    server = service.audiobookshelf
    for item_id in ('../users', '..', 'a/b', ''):
        assert server.episode(item_id, '') is None
    assert server.requests == []


def test_many_jellyfin_states_dont_read_the_queue_for_each(service, monkeypatch):
    queued(service)
    service.db.offer(service.jellyfin.episode('jf-anime-1'), ASKED, KEY)
    monkeypatch.setattr(service.db, 'queue', lambda: pytest.fail('read the whole queue'))
    asked = client(service).post('/jellyfin/transcripts/status', headers=AUTH, json={'itemIds': ['jf-anime-1', 'other']})
    assert asked.json()['statuses'] == {'jf-anime-1': 'queued', 'other': 'missing'}


def test_a_book_whose_equal_parts_changed_places_is_transcribed_again(service):
    """Parts cut to the same length at a constant bit rate have the same size too."""
    db, server = service.db, service.audiobookshelf
    book = server.routes['/api/items/book-1?expanded=1']['media']
    for file in book['audioFiles']:
        file['metadata']['size'] = 43204000
    db.sync_libraries(server.libraries())
    db.offer(server.episode('book-1', ''), ASKED, KEY)
    run_all(service)
    assert not db.offer(server.episode('book-1', ''), ASKED, KEY)
    one, two = book['tracks']
    one['index'], two['index'] = two['index'], one['index']
    assert db.offer(server.episode('book-1', ''), ASKED, KEY)
    run_all(service)
    for part, ino in zip(book['tracks'], ('900', '901')):  # moved to another disk
        part['ino'] = ino
    book['audioFiles'][0]['ino'], book['audioFiles'][1]['ino'] = '900', '901'
    assert not db.offer(server.episode('book-1', ''), ASKED, KEY)


def test_an_episode_given_anothers_file_of_the_same_length_is_transcribed_again(service):
    _, db = queued(service)
    episodes = service.audiobookshelf.routes['/api/items/item-1?expanded=1']['media']['episodes']
    files = [episode['audioFile'] for episode in episodes if episode.get('audioFile')][:2]
    files[1]['duration'], files[1]['metadata']['size'] = files[0]['duration'], files[0]['metadata']['size']
    service.audiobookshelf.forget('item-1')
    service.poller.poll_once(now=NOW + 1)
    run_all(service)
    files[0]['ino'], files[1]['ino'] = files[1]['ino'], files[0]['ino']
    service.audiobookshelf.forget('item-1')
    assert service.poller.poll_once(now=NOW + 2) == 2
    run_all(service)
    assert service.poller.poll_once(now=NOW + 3) == 0
