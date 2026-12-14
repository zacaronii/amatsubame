"""Finds work: every few minutes, every episode (and book) in the enabled libraries that has no
transcript of its current audio by the current model is queued."""
from __future__ import annotations

import logging
import threading
import time

from . import model_key
from .db import BACKLOG, NEW
from .pulse import Pulse

log = logging.getLogger('kaku.poller')


class Poller:
    def __init__(self, db, audiobookshelf, model, poll_seconds=300, new_days=7, on_queued=lambda: None):
        self.db = db
        self.audiobookshelf = audiobookshelf
        self.model = model
        self.poll_seconds = poll_seconds
        self.new_days = new_days
        self.on_queued = on_queued
        # Set to poll straight away (a library was switched on).
        self.wake = threading.Event()
        self.pulse = Pulse()

    def poll_once(self, now=None):
        """Returns how many episodes were queued. A library that can't be read is skipped and named in
        the poll's error; the others are still checked."""
        now = now or time.time()
        libraries = self.audiobookshelf.libraries()
        self.db.sync_libraries(libraries)
        enabled = set(self.db.enabled_libraries())
        queued, problems = 0, []
        # Many without their file: that says nothing about what is transcribed.
        missing = self.db.missing_transcripts()
        if missing:
            problems.append(missing)
        if not libraries and self.db.libraries():
            problems.append('Audiobookshelf listed no libraries')
        for library in libraries:
            if library['id'] not in enabled:
                continue
            try:
                episodes = self.audiobookshelf.episodes(library['id'], self.pulse.beat)
            except Exception as error:
                log.warning('poll of %s failed: %s', library['name'], error)
                problems.append(f'{library["name"]}: {error}')
                continue
            self.db.sync_shows(library['id'], getattr(self.audiobookshelf, 'shows', {}).get(library['id'], {}))
            if missing:
                continue
            # The web page's rules (1.10): a show skipped, high or low; the library new episodes only.
            rules = self.db.rules(library['id'])
            new_only = rules.get('') == 'new-only'
            for episode in episodes:
                mode = rules.get(episode.item_id)
                is_new = now - episode.added_at < self.new_days * 86400
                if mode == 'skip' or (new_only and not is_new and mode != 'high'):
                    continue
                priority = NEW if mode == 'high' else BACKLOG if mode == 'low' else NEW if is_new else BACKLOG
                queued += self.db.offer(episode, priority, model_key(self.model), now=now)
        self.db.set_meta('last_poll', now)
        self.db.set_meta('last_poll_error', '; '.join(problems)[:300])
        if queued:
            log.info('queued %d episode(s)', queued)
            self.on_queued()
        return queued

    def run(self, stop):
        """For as long as Kaku runs: nothing that goes wrong in a round ends it."""
        self.pulse.start()
        while not stop.is_set():
            wait = self.poll_seconds
            try:
                try:
                    self.poll_once()
                except Exception as error:  # A server that's down is tried again next time.
                    log.warning('poll failed: %s', error)
                    self.db.set_meta('last_poll_error', str(error)[:300])
                self.pulse.error = None
            except Exception as error:  # The database can't be written.
                log.exception('the poller tries again in a moment')
                self.pulse.error = (str(error) or type(error).__name__)[:200]
                wait = min(wait, 60)
            self.pulse.beat(wait)
            self.wake.wait(wait)
            self.wake.clear()
