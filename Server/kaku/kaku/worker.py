"""The one GPU worker: takes jobs in priority order, runs the pipeline, and unloads the model
when there's been nothing to do for a while (Jellyfin shares the GPU)."""
from __future__ import annotations

import datetime
import errno
import json
import logging
import os
import shutil
import sqlite3
import threading
import time

from . import PIPELINE, VERSION, model_key
from .ffmpeg import Unreadable, is_short, run_ffmpeg, seconds
from .jellyfin import PREFIX, NoJapaneseAudio, is_jellyfin
from .logs import JobLog, Redactor
from .pipeline import ModelNotLoaded, ModelNotReady
from .pulse import Pulse
from .sources import Unanswered, Unreachable
from .transcript import document, loses_text, sentences, write

log = logging.getLogger('kaku.worker')


class Gone(Exception):
    """The episode or its file is no longer in Audiobookshelf (or Jellyfin)."""


class Cancelled(Exception):
    """Cancelled on the web page while it ran (1.9)."""


class Made(Exception):
    """The job's transcript is there already."""


class Worse(Exception):
    """The new transcript has clearly less in it than the one there is, which stays."""


# Waits before asking a server that didn't answer again: 1 minute, 2, 4, then every 5.
LONGEST_HOLD = 300
# Waits of the whole queue after trouble of Kaku's own: 1 minute, 2, 4… up to half an hour.
LONGEST_REST = 1800


class Missing(Exception):
    """So many transcripts have no file that the folder must be away."""


def is_kakus_trouble(error):
    """Whether a job failed on something of Kaku's own that would fail any job: a full or failing
    disk, the GPU's memory taken, a model that can't be downloaded."""
    if isinstance(error, (sqlite3.OperationalError, MemoryError, ModelNotLoaded, Missing)):
        return True
    if isinstance(error, OSError) and error.errno in (errno.ENOSPC, errno.EDQUOT, errno.EROFS, errno.EIO):
        return True
    return any(words in str(error).lower() for words in ('out of memory', 'no space left on device'))


class Worker:
    def __init__(self, db, audiobookshelf, transcriber, data_dir, idle_unload_seconds=600, jellyfin=None,
                 podcast_transcriber=None, podcast_model=''):
        self.db = db
        self.audiobookshelf = audiobookshelf
        self.jellyfin = jellyfin
        self.transcriber = transcriber
        # Podcasts' own model (docs/kaku.md ▸ The podcast model), used while `podcast_model` names it.
        self.podcast_transcriber = podcast_transcriber
        self.podcast_model = podcast_model
        self.data_dir = data_dir
        self.idle_unload_seconds = idle_unload_seconds
        self.wake = threading.Event()
        self.last_work = time.monotonic()
        self.current = None
        # Why no job can run (the model isn't converted yet), for /health; None when ready.
        self.model_error = None
        # The web page's Cancel Now for the running job: checked between steps and as it transcribes.
        self.cancelling = threading.Event()
        # Takes keys out of a failed job's lines (logs.Redactor; main.build gives it the secrets).
        self.redact = Redactor()
        # A model chosen on the web page (1.11), loaded from the next job on.
        self.next_model = None
        # Servers that aren't answering: {name: (when to ask again, how often it hasn't, why)}. Their
        # jobs wait; the other server's go on.
        self.held = {}
        # The servers that have answered since this round began: one that stops then stopped during the job.
        self.spoke = set()
        # Trouble of Kaku's own (no GPU memory, a full disk): (when to go on, how often, why), or None.
        self.trouble = None
        # How the last job ended, when the database couldn't be written: written before the next one.
        self.unwritten = None
        self.pulse = Pulse()

    def transcript_folder(self, item_id):
        return os.path.join(self.data_dir, 'transcripts', item_id)

    def switch_model(self, name):
        """From the next job on, `name` transcribes (the running job keeps its model)."""
        self.next_model = name
        self.wake.set()

    @property
    def loaded(self):
        return [transcriber for transcriber in (self.transcriber, self.podcast_transcriber) if transcriber and transcriber.loaded]

    def transcriber_for(self, job):
        """The model for this job, the only one left loaded. Only podcasts have an episode id: books and
        Jellyfin's episodes don't."""
        chosen = self.podcast_transcriber if self.podcast_model and job['episode_id'] else self.transcriber
        for other in self.loaded:
            if other is not chosen:
                log.info('unloading %s for %s', other.name, chosen.name)
                other.unload()
        return chosen

    def run_once(self):
        """Runs the next job; False when there was none (or the model isn't ready: the queue waits
        rather than failing every job)."""
        if self.unwritten is not None:
            self.write_end(self.unwritten)
        if self.next_model is not None:
            name, self.next_model = self.next_model, None
            if name != self.transcriber.name:
                log.info('switching the model to %s', name)
                self.transcriber.unload()
                self.transcriber.name = name
        try:
            getattr(self.transcriber, 'check', lambda: None)()
        except ModelNotReady as error:
            if str(error) != self.model_error:
                log.error('%s', error)
            self.model_error = str(error)
            return False
        self.model_error = None
        podcasts = True
        if self.podcast_model:
            try:
                self.podcast_transcriber.check()
            except ModelNotReady as error:
                # Only the podcasts wait for it.
                self.model_error, podcasts = str(error), False
        if self.db.paused or self.trouble and time.monotonic() < self.trouble[0]:
            return False
        self.spoke = set()
        self.ask_servers()
        job = self.db.claim(audiobookshelf=self.is_due('Audiobookshelf'), jellyfin=self.is_due('Jellyfin'),
                            podcasts=podcasts)
        if job is None:
            return False
        self.cancelling.clear()
        self.current = job
        started = time.monotonic()
        with JobLog(self.redact) as lines:
            try:
                transcriber = self.transcriber_for(job)
                path = self.process(job, transcriber)
                took, model = time.monotonic() - started, model_key(transcriber.name)
                self.write_end(lambda: self.db.finish(job, path, model, duration=job.get('duration'), seconds=took))
                self.trouble = None
                log.info('transcribed %s/%s in %.0f s', job['item_id'], job['episode_id'], took)
            except Made:
                log.info('%s/%s is transcribed already', job['item_id'], job['episode_id'])
                self.write_end(lambda: self.db.settle(job))
            except Cancelled:
                log.info('cancelled %s/%s', job['item_id'], job['episode_id'])
                self.write_end(lambda: self.db.cancel_running(job['item_id'], job['episode_id']))
            except Exception as error:
                if self.unwritten is not None:
                    raise  # done, but not written down: `run` waits and writes it
                self.end_badly(job, error, lines)
            finally:
                self.current = None
                self.cancelling.clear()
                self.last_work = time.monotonic()
        if self.trouble and self.podcast_transcriber:
            # Out of GPU memory, say: PyTorch would keep what it has through the wait.
            self.podcast_transcriber.unload()
        return True

    def end_badly(self, job, error, lines):
        """What becomes of a job that didn't finish: that depends on whose fault it was."""
        name = f"{job['item_id']}/{job['episode_id']}"
        message = self.redact(str(error) or type(error).__name__)
        if isinstance(error, Unreachable):
            self.hold(error.server, message)
            if error.server in self.spoke:
                log.warning('%s stopped answering during job %s', error.server, name)
                self.write_end(lambda: self.db.drop(job, message))
            else:
                self.write_end(lambda: self.db.release(job, message))
            return
        if isinstance(error, (Gone, Worse)):
            log.warning('job %s: %s', name, message)
            self.write_end(lambda: self.db.fail(job, message, permanent=True))
        elif isinstance(error, Unanswered) or is_kakus_trouble(error):
            log.warning('job %s is put off: %s', name, message)
            if not isinstance(error, Unanswered):
                self.rest(message)
            self.write_end(lambda: self.db.postpone(job, message))
        else:
            log.error('job %s failed', name, exc_info=error)
            self.write_end(lambda: self.db.fail(job, message))
        self.db.save_log(job['item_id'], job['episode_id'], lines.text())

    def write_end(self, write):
        """Writes how a job ended. If the database can't be written now it's kept, and written before
        the next job, so the job doesn't stay running for ever and finished work isn't lost."""
        self.unwritten = write
        write()
        self.unwritten = None

    def hold(self, server, reason):
        _, times, _ = self.held.get(server, (0, 0, ''))
        wait = min(60 * 2 ** times, LONGEST_HOLD)
        if not times:
            log.warning('%s Its jobs wait.', reason.rstrip('.') + '.')
        self.held[server] = (time.monotonic() + wait, times + 1, reason)

    def rest(self, reason):
        """Trouble that would meet every job: they all wait."""
        times = self.trouble[1] if self.trouble else 0
        self.trouble = (time.monotonic() + min(60 * 2 ** times, LONGEST_REST), times + 1, reason)

    def is_due(self, server):
        return server not in self.held

    def ask_servers(self):
        """Whether the ones that weren't answering do again, before a job goes to one."""
        for server in (self.audiobookshelf, self.jellyfin):
            if server is not None and server.name in self.held and time.monotonic() >= self.held[server.name][0]:
                try:
                    server.must_answer()
                    self.answered(server.name)
                except Unreachable as error:
                    self.hold(server.name, self.redact(str(error)))

    def answered(self, server):
        self.spoke.add(server)
        if self.held.pop(server, None):
            log.info('%s answers again', server)

    def cancel_running(self, item_id, episode_id):
        """Asks the running job to stop, if it's this one; it stops at its next step."""
        current = self.current
        if current is None or (current['item_id'], current['episode_id']) != (item_id, episode_id):
            return False
        self.cancelling.set()
        return True

    def progress(self, job, part):
        """For show: a database that can't be written just now doesn't end the job."""
        try:
            self.db.set_progress(job, part)
        except sqlite3.OperationalError as error:
            log.warning('no progress written: %s', error)

    def check_cancelled(self):
        self.pulse.beat()
        if self.cancelling.is_set():
            raise Cancelled()

    def episode(self, job):
        if is_jellyfin(job['item_id']):
            if self.jellyfin is None:
                raise Gone('Kaku isn’t connected to Jellyfin.')
            try:
                with self.jellyfin.answering():
                    episode = self.jellyfin.episode(job['item_id'][len(PREFIX):])
            except NoJapaneseAudio as error:
                raise Gone(str(error)) from None
            self.answered('Jellyfin')
            if episode is None:
                raise Gone('The episode is no longer in Jellyfin.')
            return episode
        with self.audiobookshelf.answering():
            episode = self.audiobookshelf.episode(job['item_id'], job['episode_id'])
        self.answered('Audiobookshelf')
        if episode is None:
            raise Gone('The episode is no longer in Audiobookshelf.')
        return episode

    def process(self, job, transcriber):
        episode = self.episode(job)
        # The file may have been replaced since it was queued: the transcript is of what's there now.
        if job['fingerprint'] != episode.fingerprint and not is_jellyfin(job['item_id']):
            # The poller still has the old one, and would queue the episode again at every poll.
            self.audiobookshelf.forget(job['item_id'])
        job['fingerprint'] = episode.fingerprint
        job['duration'] = episode.duration
        if not self.db.is_forced(job):
            # Queued while the transcripts' folder was away, say.
            if self.db.is_made(episode):
                raise Made()
            missing = self.db.is_recorded(episode) and self.db.missing_transcripts()
            if missing:
                raise Missing(missing)
        work = os.path.join(self.data_dir, 'tmp', f"{job['item_id']}-{job['episode_id']}")
        os.makedirs(work, exist_ok=True)
        try:
            wav = os.path.join(work, 'audio.wav')
            self.check_cancelled()
            self.prepare(job, episode, work, wav)
            self.check_cancelled()
            self.progress(job, 0.05)

            def progress(seconds):
                self.check_cancelled()
                if episode.duration > 0:
                    self.progress(job, round(0.05 + 0.95 * min(seconds / episode.duration, 1), 3))

            # The model's prompt, if it takes one (pipeline.default_prompt; KAKU_PROMPT overrides).
            prompt = transcriber.prompt_for(jellyfin=is_jellyfin(episode.item_id))
            segments = transcriber.transcribe(wav, progress, prompt=prompt)
            transcript = document(
                item={'libraryItemId': episode.item_id, 'episodeId': episode.episode_id, 'libraryId': episode.library_id},
                source={'fingerprint': episode.fingerprint, 'duration': episode.duration, 'model': transcriber.name,
                        'modelVersion': transcriber.version, 'kaku': VERSION, 'pipeline': PIPELINE,
                        'createdAt': datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='seconds')},
                sentence_list=sentences(segments, prompt=prompt))
            lost = loses_text(self.saved(job), transcript)
            if lost and not self.db.is_forced(job):
                raise Worse(lost)
            name = 'video' if is_jellyfin(episode.item_id) else episode.episode_id or 'book'
            return write(self.transcript_folder(episode.item_id), name, transcript, keep=True)
        finally:
            shutil.rmtree(work, ignore_errors=True)

    def saved(self, job):
        """The transcript there is already, or None."""
        row = self.db.transcript(job['item_id'], job['episode_id'])
        try:
            with open(row['path'], encoding='utf-8') as file:
                return json.load(file)
        except (TypeError, OSError, ValueError):  # none, or not readable
            return None

    def convert(self, arguments, wav, expected, problem, complete=False):
        """ffmpeg's `arguments` to a 16 kHz mono WAV, refused when it's clearly shorter than
        `expected` seconds: ffmpeg takes a file that stops early for a finished one. `complete` says
        the whole file is known to be here: then there is no more, and its length was a guess or
        its header is wrong."""
        run_ffmpeg(['ffmpeg', '-nostdin', '-nostats', '-hide_banner', '-v', 'warning', '-y', *arguments,
                    '-ac', '1', '-ar', '16000', wav], problem, self.check_cancelled)
        got = seconds(wav)
        if is_short(got, expected):
            if complete and got > 0:
                log.warning('the file has %.1f minutes, not %.1f', got / 60, expected / 60)
                return
            raise Unreadable(f'{problem}: only {got / 60:.1f} of its {expected / 60:.1f} minutes could be read')

    def prepare(self, job, episode, work, wav):
        """The audio as one 16 kHz mono WAV. A book's files are joined in track order, each
        padded or trimmed to its length in Audiobookshelf, so times match its timeline. A Jellyfin
        episode's Japanese track is read straight from its file over HTTP."""
        if is_jellyfin(episode.item_id):
            try:
                self.convert(['-rw_timeout', '60000000', '-headers', self.jellyfin.auth_header,
                              '-i', self.jellyfin.stream_url(episode), '-map', f'0:a:{episode.audio_track}', '-vn'],
                             wav, episode.duration, 'Couldn’t read the audio from Jellyfin')
            except Unreadable:
                self.jellyfin.must_answer()  # if it stopped, that's why
                raise
            return
        problem = 'Couldn’t read the audio file'
        if len(episode.tracks) == 1:
            source = os.path.join(work, 'source')
            complete = self.download(episode, episode.tracks[0], source)
            self.progress(job, 0.02)
            self.convert(['-i', source], wav, episode.duration, problem, complete)
            os.remove(source)
            return
        parts = []
        for index, track in enumerate(episode.tracks):
            self.check_cancelled()
            source, part = os.path.join(work, f'source-{index}'), os.path.join(work, f'part-{index:04d}.wav')
            whole = os.path.join(work, 'whole.wav')
            complete = self.download(episode, track, source)
            # Measured before it's padded: the padding would hide that the end is missing.
            self.convert(['-i', source], whole, track.duration, f'{problem} {index + 1} of {len(episode.tracks)}', complete)
            os.remove(source)
            run_ffmpeg(['ffmpeg', '-nostdin', '-v', 'error', '-y', '-i', whole, '-af', 'apad', '-t', f'{track.duration:.3f}', part],
                       problem, self.check_cancelled)
            os.remove(whole)
            parts.append(part)
            self.progress(job, round(0.04 * (index + 1) / len(episode.tracks), 3))
        listing = os.path.join(work, 'parts.txt')
        with open(listing, 'w', encoding='utf-8') as file:
            file.writelines(f"file '{part}'\n" for part in parts)
        run_ffmpeg(['ffmpeg', '-nostdin', '-v', 'error', '-y', '-f', 'concat', '-safe', '0', '-i', listing, '-c', 'copy', wav],
                   'Couldn’t join the book’s files', self.check_cancelled)
        for part in parts:
            os.remove(part)

    def download(self, episode, track, destination):
        with self.audiobookshelf.answering():
            return self.audiobookshelf.download(episode, track, destination, self.check_cancelled)

    def run(self, stop):
        """For as long as Kaku runs: nothing that goes wrong in a round ends it."""
        self.pulse.start()
        while not stop.is_set():
            try:
                worked = self.run_once()
                if not worked and self.loaded and time.monotonic() - self.last_work > self.idle_unload_seconds:
                    log.info('idle: unloading the model')
                    for transcriber in self.loaded:
                        transcriber.unload()
                self.pulse.error = None
            except Exception as error:
                log.exception('the worker tries again in a moment')
                self.pulse.error = self.redact(str(error) or type(error).__name__)[:200]
                worked = False
            self.pulse.beat()
            if worked:
                continue
            self.wake.wait(30)
            self.wake.clear()
