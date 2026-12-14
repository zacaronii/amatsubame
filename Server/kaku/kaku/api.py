"""Kaku's HTTP API (docs/kaku.md). Everything but /health needs `Authorization: Bearer <token>`."""
from __future__ import annotations

import hmac
import json
import os
import subprocess
import tempfile
import time

from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse, RedirectResponse, Response
from pydantic import BaseModel
from starlette.datastructures import Headers

from . import VERSION, model_key
from .db import NOW, PRIORITY_NAMES
from .jellyfin import NoJapaneseAudio, kaku_id
from .sources import Unanswered, Unreachable
from .transcript import srt


class JobRequest(BaseModel):
    itemId: str
    # Empty (or left out) for a book.
    episodeId: str = ''
    # Transcribe it again even though its transcript is current (1.6).
    force: bool = False


class LibrariesRequest(BaseModel):
    enabled: list[str]


class StatusRequest(BaseModel):
    episodes: list[JobRequest]


class JellyfinRequest(BaseModel):
    # Jellyfin item ids; jobs run in this order.
    itemIds: list[str]


# One status request covers a show page; more than this is a mistake.
MAX_STATUS = 2000
# One request queues a season at most.
MAX_JELLYFIN_JOBS = 100
# The largest request: 2000 episodes' ids are about 250 kB.
MAX_BODY = 1 << 20
# A clip is a line or a mark's few seconds, never a whole episode.
MAX_CLIP_SECONDS = 60


def key(item_id, episode_id):
    """The apps' key: "<item>/<episode>", or the item alone for a book."""
    return f'{item_id}/{episode_id}' if episode_id else item_id


def job_view(job, position=None):
    if job is None:
        return None
    return {
        'itemId': job['item_id'], 'episodeId': job['episode_id'], 'libraryId': job['library_id'], 'title': job['title'],
        'state': job['state'], 'priority': PRIORITY_NAMES.get(job['priority'], 'backlog'),
        'progress': job['progress'], 'error': job['error'], 'attempts': job['attempts'],
        **({'position': position} if position is not None else {}),
    }


def has_token(headers, config):
    header = headers.get('authorization', '')
    token = header[7:] if header.lower().startswith('bearer ') else ''
    return bool(token) and hmac.compare_digest(token.encode(), config.api_token.encode())


class Guard:
    """Before anything of a request's body is read (FastAPI reads and parses all of it before it
    checks the token, 1.12.1): the token, except for the web page, which has its own gate, and
    /health; and the body's size."""

    def __init__(self, app, service):
        self.app = app
        self.service = service

    async def __call__(self, scope, receive, send):
        if scope['type'] != 'http':
            return await self.app(scope, receive, send)
        headers, path = Headers(scope=scope), scope['path']
        if not (path in ('/', '/health', '/ui') or path.startswith('/ui/') or has_token(headers, self.service.config)):
            return await JSONResponse({'detail': 'A valid bearer token is required.'}, status_code=401,
                                      headers={'WWW-Authenticate': 'Bearer'})(scope, receive, send)
        too_large = f'A request is at most {MAX_BODY} bytes.'
        length = headers.get('content-length', '0')
        if not length.isdigit() or int(length) > MAX_BODY:
            return await JSONResponse({'detail': too_large}, status_code=413)(scope, receive, send)
        received = 0

        async def limited():
            """For a body that doesn't say how long it is."""
            nonlocal received
            message = await receive()
            received += len(message.get('body', b''))
            if received > MAX_BODY:
                raise HTTPException(413, too_large)
            return message
        await self.app(scope, limited, send)


def create_app(service):
    """`service` holds config, db, audiobookshelf, jellyfin (or None), worker, poller and
    transcriber (see main.py)."""
    app = FastAPI(title='Kaku', version=VERSION, docs_url=None, redoc_url=None, openapi_url=None)
    app.add_middleware(Guard, service=service)
    db = service.db

    @app.exception_handler(Unreachable)
    @app.exception_handler(Unanswered)
    def server_away(request: Request, error: Exception):
        return JSONResponse({'detail': str(error)}, status_code=503)

    def authorized(request: Request):
        if not has_token(request.headers, service.config):
            raise HTTPException(401, 'A valid bearer token is required.', headers={'WWW-Authenticate': 'Bearer'})

    def waiting(item_id, episode_id):
        job = db.job(item_id, episode_id)
        return job_view(job, db.position(item_id, episode_id))

    @app.api_route('/', methods=['GET', 'HEAD'], include_in_schema=False)
    def root(request: Request):
        """A browser opening the bare address goes to the web page (1.12; relative, so it works under
        any proxy path). Anything else, and with no page set up, answers 404 as before."""
        if request.method == 'GET' and service.config.ui_secret and 'text/html' in request.headers.get('accept', ''):
            return RedirectResponse('ui', status_code=302)
        raise HTTPException(404, 'Not Found')

    @app.get('/health')
    def health():
        from .pipeline import gpu_memory
        memory = gpu_memory()
        last_poll = db.meta('last_poll')
        worker, poller = service.worker, service.poller
        trouble = worker.trouble
        return {
            # False when a background thread is dead or stuck, so that only a restart helps (1.12.1;
            # for a monitor: the image's health check only asks whether Kaku answers).
            'ok': worker.pulse.running and poller.pulse.running,
            'worker': worker.pulse.view(), 'poller': poller.pulse.view(),
            # Servers that aren't answering: their jobs wait (1.12.1).
            'waitingFor': sorted(worker.held),
            # Trouble of Kaku's own that keeps every job waiting (no GPU memory, a full disk; 1.12.1).
            'trouble': trouble[2] if trouble else None,
            'version': VERSION, 'model': service.transcriber.name, 'modelLoaded': bool(worker.loaded),
            # Podcasts' own model, when they have one (1.14).
            'podcastModel': worker.podcast_model or None,
            'modelError': worker.model_error,
            'gpu': {'usedMB': memory[0], 'totalMB': memory[1]} if memory else None,
            'jobs': db.counts(), 'lastPoll': float(last_poll) if last_poll else None,
            'lastPollError': db.meta('last_poll_error') or None,
            # Stopped after the current job on the web page (1.9): nothing new starts until resumed.
            'paused': db.paused,
            'jellyfin': service.jellyfin is not None,
        }

    @app.get('/transcripts/{item_id}', dependencies=[Depends(authorized)])
    def book_transcript(item_id: str, format: str = 'json'):
        return transcript(item_id, '', format)

    @app.get('/transcripts/{item_id}/{episode_id}', dependencies=[Depends(authorized)])
    def transcript(item_id: str, episode_id: str, format: str = 'json'):
        saved = db.transcript(item_id, episode_id)
        job = db.job(item_id, episode_id)
        # A newer job (changed audio, another model) is waiting, but the old transcript still serves.
        if saved:
            path = saved['path'] if format == 'json' else saved['path'][:-len('json')] + 'vtt'
            return FileResponse(path, media_type='application/json' if format == 'json' else 'text/vtt; charset=utf-8')
        # A job cancelled on the web page counts as none: asking for it (POST /jobs) queues it again.
        if job and job['state'] != 'cancelled':
            return JSONResponse(waiting(item_id, episode_id), status_code=202)
        raise HTTPException(404, f'Kaku has no transcript or job for this {"book" if not episode_id else "episode"}. POST /jobs to ask for one.')

    @app.post('/transcripts/status', dependencies=[Depends(authorized)])
    def statuses(request: StatusRequest):
        """Each episode's state for badges: done (a transcript is ready), queued, running,
        failed, or missing. A transcript being redone still counts as done."""
        if len(request.episodes) > MAX_STATUS:
            raise HTTPException(400, f'Ask for at most {MAX_STATUS} episodes at a time.')
        answer = {}
        for episode in request.episodes:
            name = key(episode.itemId, episode.episodeId)
            if db.transcript(episode.itemId, episode.episodeId):
                answer[name] = 'done'
            else:
                job = db.job(episode.itemId, episode.episodeId)
                answer[name] = job['state'] if job and job['state'] in ('queued', 'running', 'failed') else 'missing'
        return {'statuses': answer}

    @app.post('/jobs', dependencies=[Depends(authorized)])
    def ask(request: JobRequest):
        with service.audiobookshelf.answering():
            episode = service.audiobookshelf.episode(request.itemId, request.episodeId)
        if episode is None:
            raise HTTPException(404, f'Audiobookshelf has no such {"book" if not request.episodeId else "episode"}.')
        if db.is_made(episode) and not request.force:
            return JSONResponse({'itemId': request.itemId, 'episodeId': request.episodeId, 'state': 'done'})
        # Forced: the old transcript keeps serving until the new one replaces it.
        db.offer(episode, NOW, model_key(service.transcriber.name), force=request.force)
        service.worker.wake.set()
        return JSONResponse(waiting(request.itemId, request.episodeId), status_code=202)

    @app.get('/jobs', dependencies=[Depends(authorized)])
    def jobs(limit: int = 50):
        queue = db.queue()
        running = next((job for job in queue if job['state'] == 'running'), None)
        queued = [job for job in queue if job['state'] == 'queued']
        average = db.average_seconds()
        # A rough time to the end of the queue: the recent average per job (1.5).
        left = len(queued) + (1 - running['progress'] if running else 0)
        return {
            'running': job_view(running),
            'queued': [job_view(job, index) for index, job in enumerate(queued)][:limit],
            'counts': db.counts(),
            'failed': [job_view(job) for job in db.failed()],
            'averageSeconds': average,
            'estimatedSeconds': average * left if average is not None and left else None,
        }

    def library_view(library_id, stats):
        entry = stats.get(library_id, {'counts': {}, 'last': None})
        counts = {state: entry['counts'].get(state, 0) for state in ('done', 'queued', 'running', 'failed')}
        return {'counts': counts, 'lastTranscribed': entry['last']}

    @app.get('/libraries', dependencies=[Depends(authorized)])
    def libraries():
        if not db.libraries():
            db.sync_libraries(service.audiobookshelf.libraries())
        stats = db.library_counts()
        return {
            'libraries': [{'id': l['id'], 'name': l['name'], 'mediaType': l['media_type'], 'enabled': l['enabled'],
                           **library_view(l['id'], stats)} for l in db.libraries()],
            # Jellyfin episodes asked for by Miru (1.4), counted the same way; null when it isn't set up.
            'jellyfin': library_view('jellyfin', stats) if service.jellyfin is not None else None,
        }

    @app.put('/libraries', dependencies=[Depends(authorized)])
    def set_libraries(request: LibrariesRequest):
        known = {l['id']: l for l in db.libraries()} or None
        if known is None:
            db.sync_libraries(service.audiobookshelf.libraries())
            known = {l['id']: l for l in db.libraries()}
        unknown = [library_id for library_id in request.enabled if library_id not in known]
        if unknown:
            raise HTTPException(400, f'No such library: {", ".join(unknown)}')
        for library_id in known:
            db.set_enabled(library_id, library_id in request.enabled)  # does nothing to one that stays as it is
        service.poller.wake.set()
        return libraries()

    @app.get('/clips/{item_id}', dependencies=[Depends(authorized)])
    def book_clip(item_id: str, start: float, end: float):
        return clip(item_id, '', start, end)

    @app.get('/clips/{item_id}/{episode_id}', dependencies=[Depends(authorized)])
    def clip(item_id: str, episode_id: str, start: float, end: float):
        """A part of the audio as AAC in .m4a, for card audio when the app streams: ffmpeg reads
        just that part of the file from Audiobookshelf. A clip stays inside one file."""
        if not 0 <= start < end or end - start > MAX_CLIP_SECONDS:
            raise HTTPException(400, f'Ask for 0 < length ≤ {MAX_CLIP_SECONDS} s, from start ≥ 0.')
        with service.audiobookshelf.answering():
            episode = service.audiobookshelf.episode(item_id, episode_id)
        if episode is None:
            raise HTTPException(404, 'Audiobookshelf has no such episode or book.')
        if start >= episode.duration:
            raise HTTPException(400, 'The clip starts after the end of the audio.')
        track, offset = episode.track_at(start)
        length = min(end - start, track.duration - offset)
        handle, output = tempfile.mkstemp(suffix='.m4a')
        os.close(handle)
        try:
            subprocess.run(['ffmpeg', '-v', 'error', '-y', '-headers', service.audiobookshelf.auth_header,
                            '-ss', f'{offset:.3f}', '-t', f'{length:.3f}', '-i', service.audiobookshelf.stream_url(episode, track),
                            '-vn', '-c:a', 'aac', '-b:a', '128k', '-movflags', '+faststart', output],
                           check=True, timeout=60, capture_output=True)
            with open(output, 'rb') as file:
                data = file.read()
        except subprocess.TimeoutExpired:
            raise HTTPException(504, 'Cutting the clip from Audiobookshelf took too long.') from None
        except subprocess.CalledProcessError as error:
            # Only ffmpeg's message: the command line carries the Audiobookshelf key.
            message = (error.stderr or b'').decode(errors='replace').strip().splitlines()[-1:] or ['ffmpeg failed']
            raise HTTPException(502, f'Couldn’t cut the clip from Audiobookshelf: {message[0][:200]}') from None
        finally:
            os.remove(output)
        return Response(data, media_type='audio/mp4')

    # Jellyfin: subtitles for episodes Jimaku lacks, on request only.

    def jellyfin():
        if service.jellyfin is None:
            raise HTTPException(503, 'Kaku isn’t connected to Jellyfin (JELLYFIN_URL and JELLYFIN_API_KEY).')
        return service.jellyfin

    def jellyfin_job(jellyfin_id):
        """(state, the job if that's what the state is of)."""
        item_id = kaku_id(jellyfin_id)
        if db.transcript(item_id, ''):
            return 'done', None
        job = db.job(item_id, '')
        return ('missing', None) if job is None or job['state'] == 'cancelled' else (job['state'], job)

    def jellyfin_state(jellyfin_id):
        state, job = jellyfin_job(jellyfin_id)
        if job is None:
            return {'itemId': jellyfin_id, 'state': state}
        position = db.position(job['item_id'], '')
        return {'itemId': jellyfin_id, 'state': state, 'progress': job['progress'], 'error': job['error'],
                **({'position': position} if position is not None else {})}

    @app.post('/jellyfin/jobs', dependencies=[Depends(authorized)])
    def ask_jellyfin(request: JellyfinRequest):
        """Queues episodes at the front, in the order given; each answer is done, queued,
        running, or unavailable (not in Jellyfin, or no Japanese audio)."""
        if not 0 < len(request.itemIds) <= MAX_JELLYFIN_JOBS:
            raise HTTPException(400, f'Ask for 1 to {MAX_JELLYFIN_JOBS} episodes.')
        server = jellyfin()
        answers, now, model = [], time.time(), model_key(service.transcriber.name)
        for index, jellyfin_id in enumerate(request.itemIds):
            try:
                with server.answering():
                    episode = server.episode(jellyfin_id)
            except NoJapaneseAudio as error:
                answers.append({'itemId': jellyfin_id, 'state': 'unavailable', 'error': str(error)})
                continue
            if episode is None:
                answers.append({'itemId': jellyfin_id, 'state': 'unavailable', 'error': 'Jellyfin has no such episode.'})
                continue
            db.offer(episode, NOW, model, now=now + index / 1000)  # nothing when it's made
            answers.append(jellyfin_state(jellyfin_id))
        service.worker.wake.set()
        return {'jobs': answers}

    @app.post('/jellyfin/transcripts/status', dependencies=[Depends(authorized)])
    def jellyfin_statuses(request: JellyfinRequest):
        if len(request.itemIds) > MAX_STATUS:
            raise HTTPException(400, f'Ask for at most {MAX_STATUS} episodes at a time.')
        return {'statuses': {jellyfin_id: jellyfin_job(jellyfin_id)[0] for jellyfin_id in request.itemIds}}

    @app.get('/jellyfin/transcripts/{jellyfin_id}', dependencies=[Depends(authorized)])
    def jellyfin_transcript(jellyfin_id: str, format: str = 'json'):
        """The transcript as JSON, WebVTT or SubRip; 202 with the job while it's waiting."""
        if format not in ('json', 'vtt', 'srt'):
            raise HTTPException(400, 'format is json, vtt or srt.')
        saved = db.transcript(kaku_id(jellyfin_id), '')
        if saved:
            if format == 'srt':
                with open(saved['path'], encoding='utf-8') as file:
                    return Response(srt(json.load(file)), media_type='application/x-subrip; charset=utf-8')
            path = saved['path'] if format == 'json' else saved['path'][:-len('json')] + 'vtt'
            return FileResponse(path, media_type='application/json' if format == 'json' else 'text/vtt; charset=utf-8')
        if jellyfin_state(jellyfin_id)['state'] != 'missing':
            return JSONResponse(jellyfin_state(jellyfin_id), status_code=202)
        raise HTTPException(404, 'Kaku has no transcript or job for this episode. POST /jellyfin/jobs to ask for one.')

    from .ui import add_ui
    add_ui(app, service)
    return app
