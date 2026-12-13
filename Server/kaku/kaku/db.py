"""Kaku's SQLite database: which libraries are on, the job queue, and the transcripts made."""
from __future__ import annotations

import contextlib
import os
import sqlite3
import threading
import time

from . import is_current, same_audio

# Job priorities, highest first.
NOW, NEW, BACKLOG = 0, 1, 2
PRIORITY_NAMES = {NOW: 'now', NEW: 'new', BACKLOG: 'backlog'}
# A job that fails is tried again later, up to this many times in all.
MAX_ATTEMPTS = 3
# Trouble that isn't the job's own (the server answers but can't give this file, a full disk, no GPU
# memory left) passes: the job waits 10 minutes, then 20, 30… and at most this long, until it does.
LONGEST_PAUSE = 6 * 3600
# A job during which its server stopped answering this many times is what stops it.
MAX_DROPS = 3

SCHEMA = '''
CREATE TABLE IF NOT EXISTS library (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, media_type TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS job (
    item_id TEXT NOT NULL, episode_id TEXT NOT NULL, library_id TEXT NOT NULL, title TEXT NOT NULL,
    priority INTEGER NOT NULL, added_at REAL NOT NULL, queued_at REAL NOT NULL,
    state TEXT NOT NULL,              -- queued, running, done, failed, cancelled (1.9: on the web page)
    progress REAL NOT NULL DEFAULT 0, -- 0…1 while running
    error TEXT, fingerprint TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
    not_before REAL NOT NULL DEFAULT 0, started_at REAL, finished_at REAL,
    troubles INTEGER NOT NULL DEFAULT 0, -- times put off without using up an attempt (1.12.1)
    drops INTEGER NOT NULL DEFAULT 0,    -- times its server stopped answering during it (1.12.1)
    forced INTEGER NOT NULL DEFAULT 0,   -- Transcribe Again, or tried again by hand: the new one wins (1.12.1)
    PRIMARY KEY (item_id, episode_id));
CREATE TABLE IF NOT EXISTS transcript (
    item_id TEXT NOT NULL, episode_id TEXT NOT NULL, path TEXT NOT NULL, fingerprint TEXT NOT NULL,
    model TEXT NOT NULL, created_at REAL NOT NULL, PRIMARY KEY (item_id, episode_id));
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
-- A failed job's last lines and traceback, kept 14 days (1.9, the web page's Problems).
CREATE TABLE IF NOT EXISTS job_log (
    item_id TEXT NOT NULL, episode_id TEXT NOT NULL, at REAL NOT NULL, text TEXT NOT NULL,
    PRIMARY KEY (item_id, episode_id));
-- Each library's shows (podcasts) or books, as Audiobookshelf lists them (1.10, the web page).
CREATE TABLE IF NOT EXISTS show (item_id TEXT PRIMARY KEY, library_id TEXT NOT NULL, title TEXT NOT NULL);
-- The web page's rules (1.10): a show's or book's mode (skip, pause, high, low), or a library's
-- default (item_id '': new-only, no backlog).
CREATE TABLE IF NOT EXISTS rule (
    library_id TEXT NOT NULL, item_id TEXT NOT NULL, mode TEXT NOT NULL, PRIMARY KEY (library_id, item_id));
-- Settings changed on the web page (1.11), over the environment's.
CREATE TABLE IF NOT EXISTS setting (key TEXT PRIMARY KEY, value TEXT NOT NULL);
-- Every transcript made, for the web page's stats (1.12): when, which library, how much audio, how
-- long it took (seconds; null for ones backfilled without a run) and by which model.
CREATE TABLE IF NOT EXISTS history (
    at REAL NOT NULL, item_id TEXT NOT NULL, episode_id TEXT NOT NULL, library_id TEXT NOT NULL,
    duration REAL NOT NULL, seconds REAL, model TEXT NOT NULL);
-- Changes made on the web page (/ui): who, what and when (1.9).
CREATE TABLE IF NOT EXISTS audit (at REAL NOT NULL, user TEXT NOT NULL, action TEXT NOT NULL, detail TEXT NOT NULL);
'''

# Claim order: "now" first in the order asked; "new" oldest first; the backlog newest first.
ORDER = '''priority, CASE priority WHEN 0 THEN queued_at WHEN 1 THEN added_at ELSE -added_at END'''


class Database:
    def __init__(self, path):
        self.connection = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        self.connection.row_factory = sqlite3.Row
        self.connection.execute('PRAGMA journal_mode=WAL')
        self.connection.executescript(SCHEMA)
        self.lock = threading.Lock()
        columns = {row['name'] for row in self.execute('PRAGMA table_info(job)')}
        if 'troubles' not in columns:
            # From before 1.12.1, which left the running job as it was at a normal stop too.
            self.release_running()
        for column in ('troubles', 'drops', 'forced'):
            if column not in columns:
                self.execute(f'ALTER TABLE job ADD COLUMN {column} INTEGER NOT NULL DEFAULT 0')
        self._recover_running()
        self._revive_unreachable()

    def execute(self, sql, arguments=()):
        with self.lock:
            return self.connection.execute(sql, arguments).fetchall()

    @contextlib.contextmanager
    def transaction(self):
        """All of it or nothing, so that a write that fails can be done again."""
        with self.lock:
            self.connection.execute('BEGIN IMMEDIATE')
            try:
                yield self.connection
                self.connection.execute('COMMIT')
            except BaseException:
                if self.connection.in_transaction:
                    self.connection.execute('ROLLBACK')
                raise

    def _recover_running(self, now=None):
        """A job still running at start was cut short by a crash (a normal stop puts it back:
        `release_running`). It may be what caused it, so the try counts and the others go first."""
        now = now or time.time()
        with self.transaction() as connection:
            connection.execute(
                "UPDATE job SET state = CASE WHEN attempts >= ? THEN 'failed' ELSE 'queued' END, progress = 0, "
                "not_before = ? + 600 * attempts, finished_at = ?, error = 'Kaku stopped unexpectedly while this was running.' "
                "WHERE state = 'running'", (MAX_ATTEMPTS, now, now))
            self._drop_switched_off(connection)

    def release_running(self):
        """Kaku is being stopped: its running job goes next when it's back, and the try isn't counted."""
        self.execute("UPDATE job SET state = 'queued', progress = 0, attempts = MAX(attempts - 1, 0) WHERE state = 'running'")

    def _revive_unreachable(self):
        """Once (1.12.1): jobs that older versions gave up on because a server didn't answer, a
        disk was full or the GPU's memory was taken are tried again. One whose file really is gone just fails again."""
        if self.meta('unreachable_revived'):
            return
        reasons = ('%urlopen error%', '%timed out%', 'HTTP Error 401%', 'HTTP Error 403%', 'HTTP Error 404%',
                   'HTTP Error 408%', 'HTTP Error 429%', 'HTTP Error 5%', '%Connection re%', '%Remote end closed%',
                   '%IncompleteRead%', 'Expecting value%', 'The episode is no longer in %', 'Couldn’t read the audio from Jellyfin%',
                   '%out of memory%', '%No space left on device%', '%disk is full%', '%disk I/O error%')
        self.execute("UPDATE job SET state = 'queued', attempts = 0, not_before = 0 WHERE state IN ('failed', 'queued') "
                     f"AND ({' OR '.join(['error LIKE ?'] * len(reasons))})", reasons)
        self.set_meta('unreachable_revived', '1')

    @staticmethod
    def _drop_switched_off(connection, item_id=None, episode_id=None):
        """Switching a library off takes its jobs out of the queue, but the running one only comes
        back to it later: it goes then. Jobs asked for stay."""
        connection.execute(
            f"DELETE FROM job WHERE state IN ('queued', 'failed') AND priority != {NOW} "
            'AND library_id IN (SELECT id FROM library WHERE enabled = 0)'
            + (' AND item_id = ? AND episode_id = ?' if item_id is not None else ''),
            (item_id, episode_id) if item_id is not None else ())

    # Libraries

    def sync_libraries(self, libraries):
        """Records Audiobookshelf's libraries (new ones start off) and forgets removed ones. An empty
        list is taken for a server that isn't itself, and changes nothing: forgetting them all would
        switch them all off."""
        if not libraries:
            return
        with self.lock:
            ids = [library['id'] for library in libraries]
            for library in libraries:
                self.connection.execute(
                    'INSERT INTO library (id, name, media_type) VALUES (?, ?, ?) '
                    'ON CONFLICT(id) DO UPDATE SET name = excluded.name, media_type = excluded.media_type',
                    (library['id'], library['name'], library['mediaType']))
            marks = ','.join('?' * len(ids))
            self.connection.execute(f'DELETE FROM library WHERE id NOT IN ({marks})', ids)

    def libraries(self):
        return [dict(row) | {'enabled': bool(row['enabled'])} for row in self.execute('SELECT * FROM library ORDER BY name')]

    def set_enabled(self, library_id, enabled):
        """Off removes the library's waiting and failed jobs, except those asked for (a library
        needn't be on for that)."""
        changed = self.execute('UPDATE library SET enabled = ? WHERE id = ? AND enabled != ? RETURNING id',
                               (int(enabled), library_id, int(enabled)))
        if changed and not enabled:
            self.execute(f"DELETE FROM job WHERE library_id = ? AND state IN ('queued', 'failed') AND priority != {NOW}",
                         (library_id,))

    def enabled_libraries(self):
        return [row['id'] for row in self.execute('SELECT id FROM library WHERE enabled = 1')]

    # Jobs

    def offer(self, episode, priority, model, now=None, force=False):
        """Queues `episode` unless it already has a current transcript (`is_current`: this audio, this
        pipeline, by whichever model; `force` queues it anyway: Transcribe Again), or is already
        queued or running. A queued job only ever
        moves up in priority; a failed one is tried again only when asked for (`NOW`) or when its
        audio changed. True if queued or moved up."""
        now = now or time.time()
        key = (episode.item_id, episode.episode_id)
        with self.lock:
            # A transcript whose file is gone is made again (the poller looks first whether many are).
            if not force and self._is_made(episode):
                return False
            job = self.connection.execute('SELECT * FROM job WHERE item_id = ? AND episode_id = ?', key).fetchone()
            # Asked for again after it failed (it may have been refused for the earlier transcript).
            force = force or bool(job and job['state'] == 'failed' and priority == NOW)
            if job and self._is_same_audio(episode, job['fingerprint']):
                if force:
                    self.connection.execute('UPDATE job SET forced = 1 WHERE item_id = ? AND episode_id = ?', key)
                # Failed or cancelled: only when asked for again (the apps, Transcribe Again, the page).
                if job['state'] == 'running' or (job['state'] in ('failed', 'cancelled') and priority != NOW):
                    return False
                if job['state'] == 'queued':
                    if priority >= job['priority']:
                        return False
                    self.connection.execute('UPDATE job SET priority = ?, queued_at = ?, not_before = 0 '
                                            'WHERE item_id = ? AND episode_id = ?', (priority, now, *key))
                    return True
            self.connection.execute(
                'INSERT OR REPLACE INTO job (item_id, episode_id, library_id, title, priority, added_at, queued_at, state, fingerprint, forced) '
                "VALUES (?, ?, ?, ?, ?, ?, ?, 'queued', ?, ?)",
                (*key, episode.library_id, episode.title, priority, episode.added_at, now, episode.fingerprint, int(force)))
            return True

    def _is_same_audio(self, episode, fingerprint):
        """Whether `fingerprint` (a job's or a transcript's, of this episode) is of the audio it has
        now. Not when the file is another episode's of the same size and duration."""
        return fingerprint == episode.fingerprint or (
            same_audio(fingerprint, episode.fingerprint)
            and not self.connection.execute('SELECT 1 FROM transcript WHERE item_id = ? AND episode_id != ? AND fingerprint = ?',
                                            (episode.item_id, episode.episode_id, episode.fingerprint)).fetchone())

    def _is_made(self, episode):
        made = self.connection.execute('SELECT fingerprint, model, path FROM transcript WHERE item_id = ? AND episode_id = ?',
                                       (episode.item_id, episode.episode_id)).fetchone()
        return bool(made and os.path.isfile(made['path']) and is_current(made['model'], episode.fingerprint, episode.fingerprint)
                    and self._is_same_audio(episode, made['fingerprint']))

    def is_made(self, episode):
        """Whether its transcript is there, of this audio and by this pipeline."""
        with self.lock:
            return self._is_made(episode)

    def is_recorded(self, episode):
        """Whether it was transcribed once, whatever became of the file."""
        return bool(self.execute('SELECT 1 FROM transcript WHERE item_id = ? AND episode_id = ?', (episode.item_id, episode.episode_id)))

    def missing_transcripts(self):
        """What to say when so many transcripts have no file that the folder must be away (not
        mounted, being restored, not readable) rather than the transcripts gone; None otherwise."""
        paths = [row['path'] for row in self.execute('SELECT path FROM transcript')]
        missing = sum(not os.path.isfile(path) for path in paths)
        if missing and (missing == len(paths) or missing > max(3, len(paths) // 20)):
            return (f'{missing} of {len(paths)} transcripts can’t be found: is the transcripts folder there and readable? '
                    'Nothing is queued until they are back (docs/kaku.md ▸ Restarts and lost files)')
        return None

    def is_forced(self, job):
        """Asked for even though there is a transcript; read again, since that can come while it runs."""
        return any(row['forced'] for row in self.execute('SELECT forced FROM job WHERE item_id = ? AND episode_id = ?',
                                                         (job['item_id'], job['episode_id'])))

    def claim(self, now=None, audiobookshelf=True, jellyfin=True, podcasts=True):
        """The next job to run, marked running; None when nothing is due. A paused show's jobs
        wait, unless one was asked for; so do a server's while it isn't answering, and podcasts while their
        model isn't there (False). A wait
        longer than there is comes from a clock that was wrong, and is over."""
        now = now or time.time()
        servers = ('' if audiobookshelf else " AND item_id LIKE 'jf:%'") + ('' if jellyfin else " AND item_id NOT LIKE 'jf:%'")
        servers += '' if podcasts else " AND episode_id = ''"
        with self.lock:
            row = self.connection.execute(
                f"SELECT * FROM job WHERE state = 'queued' AND (not_before <= ? OR not_before > ?) AND (priority = {NOW} OR item_id NOT IN "
                f"(SELECT item_id FROM rule WHERE mode = 'pause')){servers} ORDER BY {ORDER} LIMIT 1",
                (now, now + LONGEST_PAUSE + 60)).fetchone()
            if row is None:
                return None
            self.connection.execute(
                "UPDATE job SET state = 'running', progress = 0, started_at = ?, attempts = attempts + 1 "
                'WHERE item_id = ? AND episode_id = ?', (now, row['item_id'], row['episode_id']))
            return dict(row) | {'attempts': row['attempts'] + 1}

    def set_progress(self, job, progress):
        self.execute('UPDATE job SET progress = ? WHERE item_id = ? AND episode_id = ?',
                     (progress, job['item_id'], job['episode_id']))

    def finish(self, job, path, model, now=None, duration=None, seconds=None):
        """Done: the transcript recorded, and (with the audio's `duration`) a line of history with
        how long it took."""
        now = now or time.time()
        with self.transaction() as connection:
            if duration is not None:
                connection.execute(
                    'INSERT INTO history (at, item_id, episode_id, library_id, duration, seconds, model) VALUES (?, ?, ?, ?, ?, ?, ?)',
                    (now, job['item_id'], job['episode_id'], job['library_id'], duration, seconds, model))
            connection.execute(
                "UPDATE job SET state = 'done', progress = 1, error = NULL, finished_at = ? WHERE item_id = ? AND episode_id = ?",
                (now, job['item_id'], job['episode_id']))
            connection.execute(
                'INSERT OR REPLACE INTO transcript (item_id, episode_id, path, fingerprint, model, created_at) VALUES (?, ?, ?, ?, ?, ?)',
                (job['item_id'], job['episode_id'], path, job['fingerprint'], model, now))

    def settle(self, job, now=None):
        """Nothing to do: its transcript is there after all. No run, so it counts in no average."""
        self.execute("UPDATE job SET state = 'done', progress = 1, error = NULL, started_at = NULL, finished_at = ? "
                     'WHERE item_id = ? AND episode_id = ?', (now or time.time(), job['item_id'], job['episode_id']))

    def fail(self, job, error, now=None, permanent=False):
        """Queues the job again in 10, then 20 minutes; after MAX_ATTEMPTS it stays failed."""
        now = now or time.time()
        final = permanent or job['attempts'] >= MAX_ATTEMPTS
        self._put_back(job, 'failed' if final else 'queued', error, now, not_before=now + 600 * job['attempts'])

    def postpone(self, job, error, now=None):
        """Trouble that isn't the job's own: later (10 minutes, then 20, 30… up to LONGEST_PAUSE),
        without using up an attempt, until it has passed."""
        now = now or time.time()
        troubles = job['troubles'] + 1
        self._put_back(job, 'queued', error, now, not_before=now + min(600 * troubles, LONGEST_PAUSE),
                       attempts=job['attempts'] - 1, troubles=troubles)

    def drop(self, job, error, now=None):
        """Its server answered, and stopped during this job. The others go first; after MAX_DROPS times
        it's this job that does it, and it stays failed."""
        now, drops = now or time.time(), job['drops'] + 1
        if drops >= MAX_DROPS:
            error = f'Given up: the server stopped answering {drops} times while this was being fetched. {error}'
        self._put_back(job, 'failed' if drops >= MAX_DROPS else 'queued', error, now, not_before=now + 600 * drops,
                       attempts=job['attempts'] - 1, drops=drops)

    def release(self, job, error, now=None):
        """Its server isn't answering: the job keeps its place and its attempts."""
        self._put_back(job, 'queued', error, now or time.time(), not_before=0, attempts=job['attempts'] - 1)

    def _put_back(self, job, state, error, now, not_before, attempts=None, troubles=None, drops=None):
        key = (job['item_id'], job['episode_id'])
        with self.transaction() as connection:
            connection.execute(
                'UPDATE job SET state = ?, error = ?, progress = 0, not_before = ?, finished_at = ?, attempts = ?, troubles = ?, drops = ? '
                'WHERE item_id = ? AND episode_id = ?',
                (state, str(error)[:500], not_before, now, job['attempts'] if attempts is None else attempts,
                 job['troubles'] if troubles is None else troubles, job['drops'] if drops is None else drops, *key))
            self._drop_switched_off(connection, *key)

    # The web page's queue actions (1.9). Each returns whether it changed anything.

    def move_to_front(self, item_id, episode_id, now=None):
        """A queued job goes next: asked-for priority, after the ones already asked for."""
        return bool(self.execute(
            "UPDATE job SET priority = ?, queued_at = ?, not_before = 0 WHERE item_id = ? AND episode_id = ? "
            "AND state = 'queued' RETURNING item_id", (NOW, now or time.time(), item_id, episode_id)))

    def requeue(self, item_id, episode_id, now=None):
        """A failed or cancelled job is queued again, next, with its tries counted afresh; what comes
        of it is taken, even if it failed because the earlier transcript has more."""
        return bool(self.execute(
            "UPDATE job SET state = 'queued', priority = ?, queued_at = ?, not_before = 0, attempts = 0, troubles = 0, drops = 0, forced = 1, error = NULL, "
            "progress = 0 WHERE item_id = ? AND episode_id = ? AND state IN ('failed', 'cancelled') RETURNING item_id",
            (NOW, now or time.time(), item_id, episode_id)))

    def cancel(self, item_id, episode_id, now=None):
        """A queued job leaves the queue; the poller doesn't queue it again until its audio changes."""
        return bool(self.execute(
            "UPDATE job SET state = 'cancelled', finished_at = ? WHERE item_id = ? AND episode_id = ? AND state = 'queued' "
            'RETURNING item_id', (now or time.time(), item_id, episode_id)))

    def cancel_running(self, item_id, episode_id, now=None):
        """The running job, stopped on the web page: cancelled like a queued one."""
        self.execute("UPDATE job SET state = 'cancelled', progress = 0, finished_at = ? "
                     "WHERE item_id = ? AND episode_id = ? AND state = 'running'", (now or time.time(), item_id, episode_id))

    # Shows and rules (1.10)

    MODES = ('skip', 'pause', 'high', 'low')

    def sync_shows(self, library_id, titles):
        """A library's shows or books as its last listing had them ({item id: title}); an empty
        one changes nothing."""
        if not titles:
            return
        with self.lock:
            for item_id, title in titles.items():
                self.connection.execute(
                    'INSERT INTO show (item_id, library_id, title) VALUES (?, ?, ?) '
                    'ON CONFLICT(item_id) DO UPDATE SET library_id = excluded.library_id, title = excluded.title',
                    (item_id, library_id, title))
            marks = ','.join('?' * len(titles))
            self.connection.execute(f'DELETE FROM show WHERE library_id = ? AND item_id NOT IN ({marks})',
                                    (library_id, *titles))

    def shows(self, library_id):
        """A library's shows or books by title, each with its job counts and rule."""
        rows = self.execute(
            "SELECT show.item_id, show.title, rule.mode, "
            "SUM(job.state = 'done') AS done, SUM(job.state IN ('queued', 'running')) AS waiting, "
            "SUM(job.state = 'failed') AS failed FROM show "
            "LEFT JOIN rule ON rule.library_id = show.library_id AND rule.item_id = show.item_id "
            "LEFT JOIN job ON job.item_id = show.item_id "
            "WHERE show.library_id = ? GROUP BY show.item_id ORDER BY show.title COLLATE NOCASE", (library_id,))
        return [dict(row) | {key: row[key] or 0 for key in ('done', 'waiting', 'failed')} for row in rows]

    def rules(self, library_id):
        """{item id: mode} for a library; '' holds its default ('new-only')."""
        return {row['item_id']: row['mode'] for row in self.execute('SELECT * FROM rule WHERE library_id = ?', (library_id,))}

    def paused_items(self):
        return {row['item_id'] for row in self.execute("SELECT item_id FROM rule WHERE mode = 'pause'")}

    def set_rule(self, library_id, item_id, mode):
        """A show's or book's mode (None: as the library does), applied to what's already queued:
        skip removes its waiting and failed jobs; high and low move its queued jobs between new and
        backlog (asked-for jobs stay first)."""
        if mode is None:
            self.execute('DELETE FROM rule WHERE library_id = ? AND item_id = ?', (library_id, item_id))
        else:
            self.execute('INSERT OR REPLACE INTO rule (library_id, item_id, mode) VALUES (?, ?, ?)', (library_id, item_id, mode))
        if mode == 'skip':
            self.execute(f"DELETE FROM job WHERE item_id = ? AND state IN ('queued', 'failed') AND priority != {NOW}", (item_id,))
        elif mode in ('high', 'low'):
            old, new = (BACKLOG, NEW) if mode == 'high' else (NEW, BACKLOG)
            self.execute("UPDATE job SET priority = ? WHERE item_id = ? AND state = 'queued' AND priority = ?", (new, item_id, old))

    def set_new_only(self, library_id, new_only):
        """A library without its backlog: only new episodes are queued (a high-priority show's too);
        its backlog jobs already waiting go."""
        if new_only:
            self.execute("INSERT OR REPLACE INTO rule (library_id, item_id, mode) VALUES (?, '', 'new-only')", (library_id,))
            self.execute(
                f"DELETE FROM job WHERE library_id = ? AND state = 'queued' AND priority = {BACKLOG} AND item_id NOT IN "
                "(SELECT item_id FROM rule WHERE library_id = ? AND mode = 'high')", (library_id, library_id))
        else:
            self.execute("DELETE FROM rule WHERE library_id = ? AND item_id = ''", (library_id,))

    # Stats (1.12)

    def history(self, since=0):
        return [dict(row) for row in self.execute('SELECT * FROM history WHERE at >= ? ORDER BY at', (since,))]

    def library_totals(self):
        """Each library's transcripts so far: {library_id: (hours of audio, count)}."""
        return {row['library_id']: (row['audio'] / 3600, row['n']) for row in self.execute(
            'SELECT library_id, SUM(duration) AS audio, COUNT(*) AS n FROM history GROUP BY library_id')}

    def speed(self, limit=20):
        """How much faster than real time the last `limit` timed transcripts went, per model:
        {model: (times real time, count)}."""
        rows = self.execute('SELECT model, duration, seconds FROM history WHERE seconds > 0 ORDER BY at DESC LIMIT ?', (limit,))
        totals = {}
        for row in rows:
            audio, taken, count = totals.get(row['model'], (0, 0, 0))
            totals[row['model']] = (audio + row['duration'], taken + row['seconds'], count + 1)
        return {model: (audio / taken, count) for model, (audio, taken, count) in totals.items() if taken}

    def backfill_history(self):
        """Once (1.12): transcripts made before history was kept get a line each, from their JSON's
        duration and their job's times when it still has them."""
        if self.meta('history_backfilled'):
            return 0
        import json
        added = 0
        for row in self.execute('SELECT t.*, j.library_id, j.started_at, j.finished_at, j.state FROM transcript t '
                                'LEFT JOIN job j ON j.item_id = t.item_id AND j.episode_id = t.episode_id'):
            try:
                with open(row['path'], encoding='utf-8') as file:
                    document = json.load(file)
                duration = float((document.get('source') or {}).get('duration') or 0)
            except (OSError, ValueError, AttributeError):
                continue
            library = row['library_id'] or (document.get('item') or {}).get('libraryId') or ''
            seconds = (row['finished_at'] - row['started_at']
                       if row['state'] == 'done' and row['started_at'] and row['finished_at'] else None)
            self.execute('INSERT INTO history (at, item_id, episode_id, library_id, duration, seconds, model) VALUES (?, ?, ?, ?, ?, ?, ?)',
                         (row['created_at'], row['item_id'], row['episode_id'], library, duration, seconds, row['model']))
            added += 1
        self.set_meta('history_backfilled', '1')
        return added

    # Settings (1.11)

    def settings(self):
        return {row['key']: row['value'] for row in self.execute('SELECT * FROM setting')}

    def set_setting(self, key, value):
        """`value` None: back to the environment's."""
        if value is None:
            self.execute('DELETE FROM setting WHERE key = ?', (key,))
        else:
            self.execute('INSERT OR REPLACE INTO setting (key, value) VALUES (?, ?)', (key, value))

    # A failed job's log

    LOG_DAYS = 14

    def save_log(self, item_id, episode_id, text, now=None):
        now = now or time.time()
        self.execute('INSERT OR REPLACE INTO job_log (item_id, episode_id, at, text) VALUES (?, ?, ?, ?)',
                     (item_id, episode_id, now, text))
        self.execute('DELETE FROM job_log WHERE at < ?', (now - self.LOG_DAYS * 86400,))

    def job_log(self, item_id, episode_id, now=None):
        rows = self.execute('SELECT * FROM job_log WHERE item_id = ? AND episode_id = ? AND at >= ?',
                            (item_id, episode_id, (now or time.time()) - self.LOG_DAYS * 86400))
        return dict(rows[0]) if rows else None

    def record(self, user, action, detail, now=None):
        self.execute('INSERT INTO audit (at, user, action, detail) VALUES (?, ?, ?, ?)',
                     (now or time.time(), user, action, detail))

    def changes(self, limit=10):
        return [dict(row) for row in self.execute('SELECT * FROM audit ORDER BY at DESC LIMIT ?', (limit,))]

    @property
    def paused(self):
        """Stop after this one: no new job starts; the running one finishes."""
        return self.meta('paused') == '1'

    def set_paused(self, paused):
        self.set_meta('paused', '1' if paused else '0')

    def job(self, item_id, episode_id):
        rows = self.execute('SELECT * FROM job WHERE item_id = ? AND episode_id = ?', (item_id, episode_id))
        return dict(rows[0]) if rows else None

    def queue(self):
        """Running and queued jobs in the order they'll run."""
        return [dict(row) for row in self.execute(
            f"SELECT * FROM job WHERE state IN ('running', 'queued') ORDER BY state = 'queued', {ORDER}")]

    def position(self, item_id, episode_id):
        """0 for the running job, 1 for the next one…; None if it's not waiting."""
        for index, job in enumerate(self.queue()):
            if (job['item_id'], job['episode_id']) == (item_id, episode_id):
                return index
        return None

    def counts(self):
        return {row['state']: row['n'] for row in self.execute('SELECT state, COUNT(*) AS n FROM job GROUP BY state')}

    def library_counts(self):
        """Each library's jobs by state, and when it last finished one: {library_id: {'counts', 'last'}}."""
        stats = {}
        for row in self.execute(
                "SELECT library_id, state, COUNT(*) AS n, MAX(CASE WHEN state = 'done' THEN finished_at END) AS last "
                'FROM job GROUP BY library_id, state'):
            entry = stats.setdefault(row['library_id'], {'counts': {}, 'last': None})
            entry['counts'][row['state']] = row['n']
            if row['last'] is not None:
                entry['last'] = row['last']
        return stats

    def average_seconds(self, limit=20):
        """How long the last `limit` finished jobs took, on average; None before any."""
        rows = self.execute(
            "SELECT finished_at - started_at AS took FROM job WHERE state = 'done' AND started_at IS NOT NULL "
            'AND finished_at > started_at ORDER BY finished_at DESC LIMIT ?', (limit,))
        return sum(row['took'] for row in rows) / len(rows) if rows else None

    def failed(self, limit=20):
        return [dict(row) for row in self.execute(
            "SELECT * FROM job WHERE state = 'failed' ORDER BY finished_at DESC LIMIT ?", (limit,))]

    # Transcripts

    def transcript(self, item_id, episode_id):
        """None too when its file is gone."""
        rows = self.execute('SELECT * FROM transcript WHERE item_id = ? AND episode_id = ?', (item_id, episode_id))
        return dict(rows[0]) if rows and os.path.isfile(rows[0]['path']) else None

    # Meta

    def set_meta(self, key, value):
        self.execute('INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)', (key, str(value)))

    def meta(self, key):
        rows = self.execute('SELECT value FROM meta WHERE key = ?', (key,))
        return rows[0]['value'] if rows else None
