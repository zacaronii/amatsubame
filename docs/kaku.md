# Kaku (the transcriber): working notes

`Server/kaku`, a Python 3.12 service in one Docker container on a machine with an NVIDIA GPU. It keeps the Japanese podcast and audiobook libraries in Audiobookshelf transcribed with anime-whisper (a Japanese Whisper fine-tune; [Model](#model)) and serves the transcripts to the apps (Kiku, Yomu's read-along, and Miru's subtitles). The design is in [AUDIO_PLAN.md](AUDIO_PLAN.md). Kaku is MIT licensed (`Server/kaku/LICENSE`).

## Pieces (`Server/kaku/kaku/`)
- `audiobookshelf.py`: a GET-only client. Kaku never writes to Audiobookshelf. A poll refetches an item only when its `updatedAt` changed.
  - **Books** (1.3): a book is one job with an empty episode id. Its tracks (`media.tracks`, with `startOffset`) make Audiobookshelf's single timeline; the fingerprint joins every track's `ino:size:duration` with `+` (a podcast keeps the one-file form, so 1.2 transcripts weren't redone).
- `db.py`: SQLite (`/data/kaku.db`) with libraries (on/off), jobs and transcripts.
  - **Job priorities:** `now` (asked for with `POST /jobs`, in the order asked), then `new` (added in the last 7 days, oldest first), then `backlog` (newest first).
  - **Duplicates:** a job is keyed by item and episode, so an episode is never queued twice.
  - **Re-transcribing:** a changed audio file (fingerprint `ino:size:duration`, per track for books) or a newer pipeline version queues the episode again, and the new transcript replaces the old one. A different model doesn't (1.7): changing `KAKU_MODEL` keeps every transcript, and only new jobs and Transcribe Again use the new model. Each transcript still records its model (`source.model`, and the model key in the database).
  - **The same audio** (1.12.1): a file whose inode changed but not its size and duration is the same file. Audiobookshelf's scan takes over a file's new inode when it has moved to another disk (a mover, a migration), and the episode used to be transcribed a second time. Two exceptions, for files of exactly the same size and duration: a book's parts that changed places, and an episode that has got another one's file, are transcribed again.
  - **Failures:** a failed job is retried after 10, then 20 minutes. After 3 attempts it stays failed until asked for again.
  - **Trouble that isn't the job's own** (1.12.1) doesn't use up its attempts. The job's `error` says why it waits, in `/jobs` and on the web page.
    - *A server that isn't answering* (no connection, a 5xx, a refused key, or a proxy's 404: the server must still list its libraries for a 404 to count): its jobs keep their place, and Kaku asks the server itself (not with a job) after 1 minute, then 2, 4 and every 5. The other server's jobs go on. `/health` names it in `waitingFor`.
    - *A server that stops during a job* it had answered for: the job is put off by 10 minutes, so the others go first, and it's counted (the `drops` column). After the third time it's this file that does it, and the job fails. While the server stays away nothing more is counted.
    - *A server that answers, but not for this file* (a 500, say), or a download cut off: the job is put off by 10 minutes, then 20, 30… up to 6 hours (the `troubles` column), and never fails.
    - *Kaku's own trouble*, which would meet every job (a full disk, no GPU memory left, a model that can't be downloaded): the job is put off in the same way, and the whole queue rests for 1 minute, then 2, 4… up to half an hour. `/health` says why in `trouble`, and the web page too.
    - Jobs that an older version gave up on for such a reason are queued again once, when 1.12.1 first starts.
  - **Restarts:** a stop (`docker stop`, an update) puts the running job back, to go first. A crash counts as a try, with the usual wait before the next one, so a file that kills Kaku fails after 3 and the queue goes on (1.12.1). A wait set while the clock was wrong ends at once.
  - **Restarts and lost files** (1.12.1): one transcript whose file is gone is made again. When more than 3 and a twentieth of them are gone (or all), the folder is taken to be away (not mounted, being restored): nothing is queued, `lastPollError` says so, and Kaku goes on when it's back. If they really are lost, `docker compose exec kaku python3 -m kaku.forget` (`--dry-run` counts them) lets the next check queue them again. A job whose transcript turns out to be there ends without a run.
  - **Libraries:** switching one off removes its waiting and failed jobs, except those asked for (1.12.1). An empty list of libraries or shows from Audiobookshelf is ignored.
- `poller.py`: every 5 minutes, and straight away when libraries are switched, it queues what's missing from the enabled podcast and book libraries. A library that can't be read is named in `lastPollError`, and the others are still checked (1.12.1). Libraries start off; switch on only the Japanese ones.
- `worker.py`: the one GPU worker, one job at a time.
  - **Steps:** download, FFmpeg to 16 kHz mono, transcribe, write `<episodeId>.json` and `.vtt` (`book.json` for a book) under `/data/transcripts/<itemId>/`, delete the audio.
  - **Nothing cut off** (1.12.1): a download must have the length the server announced, and the converted audio the length Audiobookshelf or Jellyfin gives (a little less is fine: 1%, or up to 30 s in a short file); FFmpeg takes a file that stops early for a finished one. A book's files are measured one by one, before padding. The exception is a download known to be complete (of the size Audiobookshelf has): then there is no more of it, and its header was wrong or only guessed from, so what there is is transcribed. Transcripts from before aren't checked: use Transcribe Again for one that stops early.
  - **The old transcript stays** (1.12.1) when the new one is empty, or has nothing in a quarter or more of the minutes the old one has text in (cut off, a hole, only its last lines). The job fails and says so. What you ask for yourself, with Transcribe Again or Try Again, always replaces it. The replaced one is kept beside it as `<episodeId>.json.old` and `.vtt.old`, and stays there when a worse one is replaced later. An episode that had no text before may come out empty: it's done.
  - **Nothing hangs** (1.12.1): FFmpeg (`ffmpeg.py`) is stopped when nothing has come for 3 minutes, and Cancel Now stops it at once.
  - **Both threads go on** when the database can't be written (a full disk): how the job ended is written once it can be, without transcribing it again.
  - **Books of several files:** each file is converted and padded or trimmed to its track's length, then joined with FFmpeg's concat, so times match Audiobookshelf's timeline. A 6.6 h single-file book took about 25 minutes on a mid-range consumer GPU.
  - **GPU memory:** the model loads on the first job (about 6 s, about 3.7 GB) and unloads after 10 idle minutes, giving the memory back to anything else on the GPU (Jellyfin's transcoding, say).
- `jellyfin.py` (1.4): a GET-only Jellyfin client, for Miru's subtitles when Jimaku has none. Jellyfin episodes are transcribed only on request (`POST /jellyfin/jobs`); nothing is polled.
  - **Keys:** a Jellyfin episode is the job `jf:<item id>` with an empty episode and library `jellyfin`, so the queue and storage are shared with Audiobookshelf's (`/data/transcripts/jf:<id>/video.json`).
  - **Audio:** the first audio track tagged Japanese (`jpn`/`ja`), else an untagged one. An episode whose audio is all in other languages is refused. FFmpeg reads the original file over HTTP (`/Videos/{id}/stream?static=true`, `-map 0:a:<n>`), with the key only in `-headers`; errors pass on only FFmpeg's last line.
  - **Fingerprint:** `<media source>:<size>:<ticks>:a<track>`.
  - **Lookup:** `/Items?ids=<id>&fields=MediaSources`, since Jellyfin 12.3's `/Items/{id}` needs a user with an API key.
  - **Prompt:** none with anime-whisper. With large-v3, a plain conversational one instead of the podcast prompt (still punctuated, so 。、 come out).
  - **Settings:** `JELLYFIN_URL` and `JELLYFIN_API_KEY`, both optional (make a key for Kaku in Dashboard ▸ API Keys). Without them the routes answer `503`.
- `pipeline.py`: faster-whisper 1.2.1 in batched mode (batch size 8), with beam 5, voice detection, word timestamps, 15 s chunks and no prompt (anime-whisper; see [Model](#model)).
  - **Why batched:** it cuts the audio at speech pauses into independent chunks (and gives each chunk the prompt, for a model that takes one).
  - **With the speech gate off** it hears everything instead (see [Speech gate](#speech-gate)).
  - **Why not sequential (milestone 0's mode, large-v3):** with conditioning off, it used the prompt only for the first 30 s, so long episodes came out almost without 。. Batched is also 3–5× faster (30–45× real time).
  - **Why not `hotwords`:** it repeats the prompt every window, but it leaked the prompt's words into the text and lost speech.
  - **Pipeline version:** `PIPELINE` in `kaku/__init__.py` is part of a transcript's model key. Bumping it re-transcribes everything.
- `cohere.py` (1.14): podcasts' own model, optional ([The podcast model](#the-podcast-model)); `fetch.py` downloads it.
- `split.py`: sentences end at 。！？ (and half-width !?) and at pauses over 0.8 s.
  - **Closing marks** (1.7): marks right after an ender stay on its line (anime-whisper writes "!?" as two tokens, and 」 after it), so there's no lone "?" or "」" line.
  - **Long lines:** a line over 15 s is cut at its longest pause, where a clause ending (、, けど, よね, から…) counts as half a second of pause. Cuts fall only between words, and each part is at least 2 s.
  - **Whole words** (1.4.1): Whisper's Japanese "words" are its tokens, so a rare compound comes one kanji at a time (容 / 赦なく). A pause between two kanji, or after a number (94 / 円), doesn't split unless it's over 10 s, and a long line is cut there only if nothing else fits. Transcripts made before it can be split again with `kaku.resplit` (below). Since 1.4.2 the same goes for a pause before something no line starts with (を, small kana, ー, closing punctuation): a narrator's pause in 目 / を奪われた.
  - **Fragments:** a one-word fragment joins the nearer neighbour.
- `transcript.py`: drops hallucinations and writes the files.
  - **Dropped:** runs of 3 or more identical lines (the first is kept), sentences starting in a segment the model marks as no speech, and sentences that are one of the prompt's own.
  - **Kept with lower confidence:** a repetitive segment (compression ratio over 2.4) halves its sentences' confidence.
- `api.py`: FastAPI. `main.py` runs the poller and worker threads and serves on port 8000.

## Model
Kaku transcribes with **anime-whisper** ([litagin/anime-whisper](https://huggingface.co/litagin/anime-whisper), MIT): a Japanese Whisper fine-tune with large-v3's encoder and a 2-layer decoder, made for anime and game voice acting. It replaced large-v3 in 1.7 (2026-11-24) after a comparison on anime episodes, audiobook stretches and podcast stretches, where it won all three: character error rate 19.6% against 28.4% on anime and 6.3% against 13.4% on audiobooks, and on podcasts the best 30-second CER with almost no dropped speech (large-v3 with its prompt dropped about 4% of minutes and invented stock phrases).

- **Settings:** batched like large-v3 (voice detection, beam 5, Japanese, word timestamps), with 15 s chunks (`KAKU_CHUNK_LENGTH`) and **no prompt**: its authors advise against prompting it, and it punctuates without one.
- **Quirks:** it sometimes leaves off the final 。 (the 0.8 s pause split still ends those lines: in the comparison 72–81% of lines ended in punctuation), writes half-width !? (sentence enders too; "!?" stays one ending), and uses some visual-novel spellings (〜, …, っ at the end of a cry). The apps show its text as it is.
- **Getting it:** there's no ready faster-whisper build, so `./convert-model.sh` (in `Server/kaku`) converts it once into `./models/anime-whisper-ct2`, in a throwaway CPU container (`kaku/convert.py`; transformers 4.56 or later, CTranslate2 4.6 or later, torch, about 5 GB of downloads kept out of `./models`). It pins the model's revision, quantizes to float16, writes the `tokenizer.json` the repository lacks (without it faster-whisper falls back to another model's tokenizer), and sets `alignment_heads` to the last decoder layer's 20 heads (`[[1,0]…[1,19]]`): the converted config carries large-v3's heads, and with a 2-layer decoder word timestamps crash. Kaku loads the folder and checks those three things first. While the conversion is missing or wrong, the queue waits (no job fails), `/health`'s `modelError` says why, and existing transcripts keep serving.
- **Switching back:** `KAKU_MODEL=large-v3` downloads large-v3 into the Hugging Face cache on its first job and uses its punctuated prompts again (`KAKU_PROMPT` empty means each model's default). Neither direction transcribes the library again. Since 1.11 the web page's Settings can switch it too; a model (or prompt, chunk length…) saved there wins over `.env`, even after a restart, so to go back through `.env` choose **Use the environment's** on that setting first.

## Speech gate
Since 1.13. By default voice detection (Silero, at faster-whisper's 0.5) decides what the model hears. It also throws away real lines: under music, shouted, whispered. **Off** (`KAKU_SPEECH_GATE=off`, or **Speech gate** on the Settings page, from the next job), the model hears the whole file. Nothing already transcribed is made again.

- **Cuts (`cuts.py`):** the audio goes in pieces end to end, none longer than the chunk length. Each is cut in its second half where speech is least likely, then quietest, so times are the file's own.
- **Stuck repetitions:** over music and noise the model can write the same thing dozens of times (るるるる…). Within a piece, a repeat of one or two characters past 12 times, or of something longer past 8 and faster than two a second (or past 20), is cut to its first 5. はいはいはい, ははは, オラオラ, a chant and a refrain stay.
- **The same line again:** in a run of three or more identical lines, those that come after more than 5 s of waiting go, and all past the eighth. With the gate on, such a run keeps one line, as before.
- **Noises where nobody speaks:** over music and effects the model also writes kissing and swallowing. A line made only of such sounds (a fixed list: ちゅっ, じゅる, れろ, ごくっ…) goes when voice detection hears speech in under a fifth of it too. The same sound where speech is heard stays (someone saying ちゅー!), and so does a bare んっ or anything with another word in it. This uses the values the cuts are made from, so the detection runs once.
- **The price:** it takes longer, and some words are still made up where nobody speaks (breaths, short cries).

## The podcast model
Since 1.14 podcasts can have a model of their own, **Cohere Transcribe 2** ([CohereLabs/cohere-transcribe-2.0](https://huggingface.co/CohereLabs/cohere-transcribe-2.0), Apache-2.0). Off by default: then nothing is different. On nine whole episodes of five shows (8.3 h, 2026-12-13), against the text two other models agreed on, it made 0.9% errors where anime-whisper without the gate made 3.6%, at 92× real time against 53×.

**Turning it on:**
1. Build the image with `KAKU_PODCASTS=on` in `.env` (`docker compose up -d --build`). PyTorch, transformers and their CUDA libraries take it from 5.4 to 12.5 GB, so the plain build and the published image don't have them.
2. `./get-podcast-model.sh` once: 4.3 GB into `./models/cohere-transcribe-2`, one fixed revision, the weights checked by SHA-256 (`fetch.py`). Only data files: the model's code is transformers' own, at a fixed version, and nothing is fetched at run time.
3. **Podcast model** on the Settings page, or `KAKU_PODCAST_MODEL=cohere-transcribe-2`. From the next job.

- **Which jobs:** every podcast episode (a job with an episode id). Audiobooks and Jellyfin's episodes keep `KAKU_MODEL`. Nothing already transcribed is made again, by turning it on or off, and each transcript says what made it (`source.model`). Transcribe Again uses the model of the moment.
- **One model at a time:** the other is unloaded first, and both after the idle time. Cohere takes about 5 GB of GPU memory at peak, however long the file (anime-whisper about 3), and loads in 6 to 12 s. It wants more of the server's memory: about 8 GB for a 3-hour file, against 6. Out of GPU memory, it gives back what it has and the queue rests, as for any of Kaku's own trouble.
- **Until it's there** (no download, or an image without PyTorch) only the podcasts wait, and `modelError` in `/health` says why.
- **What it hears:** always the whole file, in the pieces `cuts.py` makes, up to 15 s (30 s pieces made more mistakes). A piece in which it gets stuck on one word (about once in 3 hours) loses what's said after it, so that piece is heard again in two halves. The protections of [Speech gate](#speech-gate) apply: stuck repetitions, the same line again, noises where nobody speaks. It takes no prompt, and chunk length and speech gate don't apply to it.
- **Times (`cohere.py`):** the model's own, word by word. Asked for Japanese, its processor leaves out kanji that are several tokens (革 in 革命), so the text is given to it as words, and every one gets a time. Should the model fail to time some, they get a place between their neighbours: no text is ever dropped for want of a time.
- **Lines** are shorter than anime-whisper's, as it writes more 。. It also ends nearly every piece with one, also in the middle of a sentence. So where a piece ends in 。 after a word that leads on (て, の, を, なんか…, but not から, けど, し or ので), the 5 s before and after the cut are heard again as one, and the 。 goes when the model ends no sentence there; the line rules decide the rest. No other word, mark or time changes, and when that hearing fails or says something else, the 。 stays.
- **How well that works:** of 300 cuts read in nine episodes, 82 of 110 false 。 went, and 6 of 113 true ones. That's 5.3 % lost where the limit set beforehand was 5 %: it missed by one, and was taken anyway, after seeing the result, for the 82. It makes a job about a fifth longer (136 s instead of 114 for a 3.2-hour episode).
- **Confidence** is per piece (the mean of its tokens), not per word.

## API
Everything except `/health` needs `Authorization: Bearer <KAKU_API_TOKEN>`. Since 1.12.1 it's checked before any of the request's body is read, a body is at most 1 MiB (`413`), and a request that needs Audiobookshelf or Jellyfin while it isn't answering gets `503`.

| Method | Path | Answer |
| --- | --- | --- |
| GET | `/health` | Version, model, whether it's loaded, why it can't load (`modelError`, 1.7), GPU memory, job counts, last poll and its error, whether Jellyfin is set up (1.4), and `paused` (1.9: stopped after the current job on the web page). Since 1.12.1 `worker` and `poller` (`state`: starting, ok, failing, stuck or dead, and the last `error`), `ok` (false when one is stuck, an hour without a sign of life, or dead: only a restart helps) `waitingFor` (servers that aren't answering) and `trouble` (why the whole queue rests, or null). Since 1.14 `podcastModel` (null when podcasts have none of their own). It's always `200` |
| GET | `/transcripts/{itemId}/{episodeId}` | The transcript JSON (`?format=vtt` for WebVTT); `202` with the job (`state`, `priority`, `position`, `progress`) while waiting; `404` when Kaku knows nothing of it |
| GET | `/transcripts/{itemId}` | The same for a book (1.3) |
| POST | `/jobs` `{itemId, episodeId, force?}` | Queues the episode first (`202` with its position), or `200` `{state: "done"}` when its transcript is current; `force: true` (1.6) queues it anyway (Kiku's Transcribe Again), and the old transcript serves until the new one replaces it; `404` if Audiobookshelf has no such episode. Leave out `episodeId` for a book |
| POST | `/transcripts/status` `{episodes: [{itemId, episodeId}]}` | `{statuses: {"<item>/<episode>": done/queued/running/failed/missing}}` for badges, up to 2000 at a time (Kaku 1.2); a book (no `episodeId`) is keyed by its item id |
| GET | `/clips/{itemId}[/{episodeId}]?start=&end=` | A part of the audio as AAC `.m4a`, at most 60 s, for card audio while streaming (1.3). FFmpeg reads just that part of the file from Audiobookshelf (`-ss` with range requests; checked to the millisecond against the whole file). A clip stays within one file. About 0.5 s, even at hour 5 of a book |
| POST | `/jellyfin/jobs` `{itemIds: [...]}` | Queues Jellyfin episodes first, in the order given (1.4, at most 100). `{jobs: [{itemId, state, position?, progress?, error?}]}`, where `state` is done, queued, running or unavailable (not in Jellyfin, or no Japanese audio) |
| POST | `/jellyfin/transcripts/status` `{itemIds: [...]}` | `{statuses: {"<id>": done/queued/running/failed/missing}}` |
| GET | `/jellyfin/transcripts/{id}` | The transcript JSON, `?format=vtt` or `?format=srt` (SubRip, for Miru); `202` with the job while waiting; `404` when Kaku knows nothing of it |
| GET | `/jobs` | The running job with its progress, the queue (`?limit=`), counts and recent failures (each with its title, library and error); since 1.5 `averageSeconds` (the last 20 jobs) and `estimatedSeconds` (that times what's left) |
| GET, PUT | `/libraries` | Audiobookshelf's libraries (`id`, `name`, `mediaType`, `enabled`, and since 1.5 `counts` of done/queued/running/failed jobs and `lastTranscribed`), plus `jellyfin` (the same counts for Miru's episodes, null without Jellyfin); PUT `{enabled: [ids]}` sets them all (the ones left out are switched off) and refuses unknown ids (`400`) |

**Transcript JSON:** the format from [AUDIO_PLAN.md](AUDIO_PLAN.md).
- `item`: `libraryItemId`, `episodeId`, `libraryId`.
- `source`: `fingerprint`, `duration`, `model`, `modelVersion`, `kaku`, `createdAt`.
- `sentences[]`: `start`, `end`, `text`, `confidence` and `words[]` (`text`, `start`, `end`, `confidence`), with times in seconds on the episode's timeline.

## Web page
Since 1.8, Kaku can serve a page at `/ui` for a browser: its status (model, GPU memory, the last
Audiobookshelf check, Jellyfin), the job being transcribed and the queue, recent problems, and the
libraries with their counts. It refreshes itself every few seconds.

Since 1.9 it changes things too:
- **Queue:** Next (a queued job goes to the front), Cancel (out of the queue; the poller doesn't
  queue it again until its audio changes, and the apps see it as missing, so asking for it from an
  app queues it again), and Try Again for a problem.
- **Libraries:** turn each on or off (off removes its waiting and failed jobs, except ones asked for;
  transcripts stay).
- **Cancel now** for the running job: it stops at its next step (between files, or the next stretch
  transcribed), is marked cancelled, and what it had done is dropped.
- **Check Audiobookshelf now**, and **Stop after this one**: the running job finishes and nothing new
  starts until Resume (`/health` says `paused`).
- **Rules (1.10):** each library's **Shows** (or **Books**) page sets a mode per show or book:
  **High** (first among new episodes, and its backlog too), **Low** (with the backlog), **Pause** (its
  jobs wait until it's back to Normal; one asked for still runs) or **Skip** (never queued; its
  waiting jobs go; an app asking for an episode still queues it). A library can be **New only**:
  episodes older than `new_days` aren't queued and its waiting backlog goes. The show list comes from
  Audiobookshelf's listing at each check (the `show` table); the modes are in `rule`.
- **Settings (1.11):** the model, chunk length, speech gate, prompt, new-for days, how often Audiobookshelf is
  checked and the idle unload time can be changed on the Settings page; they're kept in the `setting`
  table and win over the environment from then on (also after a restart), with **Use the
  environment's** to go back. The check interval and idle time apply at once, new-for days at the
  next check, and the model, chunk length, speech gate and prompt from the next job: a model switch unloads the
  old one between jobs, and nothing already transcribed is made again (new jobs and Transcribe Again
  use the new one). **Check** says whether a model can be used (anime-whisper needs its conversion;
  large-v3 and large-v3-turbo download on first use). Addresses, keys and folders stay in the
  environment.
- **Stats (1.12):** hours of audio transcribed per day for the last 30 days, per library (all time and
  the last 30 days), and speed per model (times real time, and minutes per hour of audio, over the last
  20 timed transcripts). From the `history` table: a line per transcript made (when, library, audio
  duration, seconds taken, model). Transcripts made before 1.12 are added once at start from their
  JSON (without times, so they don't count for speed). Days follow the container's time zone (`TZ`).
- **Logs:** a failed job keeps its last 50 lines and traceback for 14 days (the `job_log` table, a
  **Log** button on the problem), and **Kaku's log** shows the last 500 lines since it started
  (kept in memory). The API token, the server keys and the UI secret are taken out of both.
- Each change needs the page's own CSRF token and Origin, and is listed under Recent changes with
  who made it (the `audit` table).

It's meant for a reverse proxy that signs you in (Authentik, say) and is off by default:
- Set `KAKU_UI_SECRET` to a long random string. Without it, `/ui` answers 404.
- Route the address's `/ui` paths through the sign-in, and have the proxy add the header
  `X-Kaku-UI: <KAKU_UI_SECRET>` to those requests. Without that header the page answers 403, so going
  around the proxy to Kaku's port doesn't open it.
- The rest of the address keeps the API as it is (bearer token, for the apps).
- Since 1.12 a browser opening the bare address (`GET /` asking for `text/html`) is sent to the page
  (`302` to the relative `ui`). Without `KAKU_UI_SECRET`, for other `Accept` values (the apps, `curl`)
  and for `HEAD`, `/` answers `404` as before.
- The page never sees `KAKU_API_TOKEN`: it reads Kaku's database itself. Who's signed in comes from
  the proxy's `X-authentik-username`.

## Running it
Kaku needs a machine with an NVIDIA GPU and Docker with the NVIDIA Container Toolkit (the `nvidia` runtime). anime-whisper, with large-v3's encoder, needs about as much GPU memory as large-v3 did (about 3.7 GB loaded, 5 GB at peak) or a little less. The image is built on `nvidia/cuda:12.8.1-cudnn-runtime` (RTX 50-series, Blackwell, cards need CUDA 12.8 or later), so the host's NVIDIA driver must support CUDA 12.8. It needs Audiobookshelf 2.26.0 or later (API keys).

1. In `Server/kaku`, copy `env.example` to `.env` (it's gitignored; keep it private) and fill it in:
   - `AUDIOBOOKSHELF_URL` as Kaku reaches it, and `AUDIOBOOKSHELF_API_KEY` (Audiobookshelf ▸ Settings ▸ API Keys).
   - `KAKU_API_TOKEN`: any long random string (`openssl rand -hex 32`); the apps send it with every request.
   - Optional: `JELLYFIN_URL` and `JELLYFIN_API_KEY` (an API key made for Kaku in Dashboard ▸ API Keys), for Miru's subtitles.
   - `KAKU_PORT` (default 8000) and `TZ`.
2. `./convert-model.sh` once (it needs Docker, not the GPU), which puts the converted model in `./models/anime-whisper-ct2` ([Model](#model)).
3. `docker compose up -d --build`. The database and transcripts go in `./data`, the model in `./models`.
4. Switch on your Japanese libraries: libraries start off, so English ones are never transcribed by accident. `GET /libraries` lists them; `PUT /libraries` with `{"enabled": [ids]}` sets them. Kaku then queues their backlog.
5. In each app, Kaku's address and the token, in Settings ▸ Connections ▸ Kaku (`KakuSettingsView`; setup's Kaku step is `KakuConnectionView`). Once it's set up, that screen is Kaku's status: what's running, the queue with a rough time left, failures with **Try Again**, each library's progress with its on/off switch, and the server (version, model, GPU memory). The address and token move to **Connection** at its end, with Test Connection and Remove Server. The Settings row itself (`KakuSettingsRow`) says what Kaku is doing ("Idle · 155 transcribed", "Transcribing · 9 waiting"), from one `/health` when the list shows. Yomu's Read-Along and Miru's Subtitles pages link to the same screen.

- **Reaching it:** the compose file only publishes a plain-HTTP port. Before using it away from home, put it behind HTTPS (a reverse proxy) or a VPN such as Tailscale: the token is sent with every request, and nothing else protects the API.
- **Health check:** the image's Docker health check calls `/health` every minute and only asks whether Kaku answers, so a proxy that waits for healthy containers routes Kaku about a minute after it starts. It doesn't look at `ok`: such a proxy would drop the web page and every finished transcript along with a stuck worker, and Docker doesn't restart an unhealthy container by itself. To hear of it or to restart Kaku, let a monitor read `/health`: `ok` is false when the worker or the poller has ended, or gave no sign of life for an hour. A long job gives one all the time; downloading a model for over an hour doesn't.
- **Model settings** (in the compose file, from `.env`): `KAKU_MODEL` (default `anime-whisper`; `large-v3` or another faster-whisper name downloads itself), `KAKU_CHUNK_LENGTH` (15), `KAKU_SPEECH_GATE` (`on`; `off`: the model hears everything), `KAKU_PODCAST_MODEL` (empty; see [The podcast model](#the-podcast-model)), `KAKU_PROMPT` (empty: each model's default; `none`: no prompt; any other text primes every job). A value saved on the web page's Settings (1.11) wins over these until **Use the environment's** is chosen there.
- **Other settings** (not in the compose file by default; add them under `environment:` to use them): `KAKU_POLL_SECONDS` (300), `KAKU_IDLE_UNLOAD_SECONDS` (600), `KAKU_MODELS` (`/models`, where the converted model is looked for).
- **Tests** (no GPU needed): `python3 -m pytest -q tests` in `Server/kaku`, with fastapi, httpx and pytest installed. The tests use recorded Audiobookshelf and Jellyfin fixtures with every value replaced. Inside the image: `docker compose run --rm --no-deps kaku python3 -m pytest -q -p no:cacheprovider tests`.
- **Updating:** pull the new code, then `docker compose up -d --build` again. `./data` and `./models` are kept. From 1.6 to 1.7, run `./convert-model.sh` first (or set `KAKU_MODEL=large-v3` to stay on it).
- **Published images** (instead of building): each release publishes `ghcr.io/zacaronii/amatsubame-kaku`, tagged with the suite version (`0.4.0`, the one that goes with those apps), Kaku's own (`kaku-1.4.2`) and `latest` (`.github/workflows/kaku-image.yml`; run by hand it pushes `edge`). To use it, replace `image: kaku:1` and `build: .` in the compose file with `image: ghcr.io/zacaronii/amatsubame-kaku:0.4.0`, then `docker compose pull && docker compose up -d`. A pull request touching Kaku builds the image and runs its tests, without publishing.
- **After the splitting rules change:** `docker compose exec kaku python3 -m kaku.resplit [--dry-run]` splits the saved transcripts again from their stored words (no GPU; changed ones get `source.resplit`). Back up `data/transcripts` first. Kiku replaces a saved transcript when an episode opens and Kaku's lines differ; Yomu's alignment keeps times, so it's unaffected; a Kaku subtitle Miru already saved stays as it was.

## Known limits
- **Speaker names:** some shows' transcripts get speaker names written into the text with no punctuation (for example `山田 いいね`), from Whisper's training data. Those lines split only at pauses.
- **Word timings:** these are faster-whisper's own. Forced alignment (wav2vec2, WhisperX-style) was compared on 10 clips cut both ways; there was no audible difference in most, so it isn't used. Aligned starts were 0.3–0.6 s later on average.
