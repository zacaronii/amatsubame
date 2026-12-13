"""Whether a background thread is still getting on with it, for /health (1.12.1)."""
from __future__ import annotations

import threading
import time

# Longer than any one step takes: downloading a model, or finding the speech in a very long book.
STUCK_AFTER = 3600


class Pulse:
    def __init__(self):
        self.thread = None
        # Why its last round failed (a database that can't be written, say); None when it went well.
        self.error = None
        self.due = None

    def start(self):
        """From the thread itself, as it begins."""
        self.thread = threading.current_thread()
        self.beat()

    def beat(self, rest=0):
        """A sign of life; `rest` is how long it now means to wait."""
        self.due = time.monotonic() + rest + STUCK_AFTER

    def state(self):
        """starting, ok, failing (its last round failed; it goes on trying), stuck or dead."""
        if self.thread is None:
            return 'starting'
        if not self.thread.is_alive():
            return 'dead'
        if time.monotonic() > self.due:
            return 'stuck'
        return 'failing' if self.error else 'ok'

    @property
    def running(self):
        """False when only a restart helps."""
        return self.state() not in ('dead', 'stuck')

    def view(self):
        return {'state': self.state(), 'error': self.error}
