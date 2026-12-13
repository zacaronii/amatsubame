# Subtitle retiming in Kaku: plan

A design note for review before any code. Kaku gets a second kind of job: given a Japanese
subtitle file that is out of sync with a Jellyfin episode, hand back the file in sync, or refuse it
when it belongs to another episode. Nothing here is built yet.

## Where this comes from

- **The problem.** A Jimaku file is often made for another release of the episode: early or late,
  made for 25 fps, missing a cold open or an ad break, or for the next episode altogether. Miru's
  Auto-Sync (`PlayerKit/SubtitleSync`, alass's method in Swift, on the device) fixes a plain offset
  and most cuts. It can't tell which line is which, so it can't handle episode packs, karaoke-heavy
  scripts or a scene cut in the middle. It moves a file for the wrong episode as readily as the
  right one.
- **The approach** is the one described in the README and `docs/how-it-works.md` of
  [friedrich-de/subtitle-retimer](https://github.com/friedrich-de/subtitle-retimer). Lines are
  matched by what they say, with a multilingual embedding model. Deterministic code fits the timing
  from the matched pairs. A file that doesn't match is refused.
  - That project is AGPL-3.0, and the apps are GPL-3.0-only. Kaku is MIT. Only those two documents
    were read, for the idea. None of its code is read, copied or translated, and nothing here
    depends on it.
- **What's different here.** That project asks a hosted LLM about the cases its fixed pipeline
  leaves open, and uses hosted Whisper and embeddings. Kaku already has a GPU and Whisper on the
  server. It runs everything locally, with no model in the loop by default (see
  [No LLM by default](#no-llm-by-default)).

## What a job does

1. **The target.** The subtitle to fix: SRT or ASS, in any encoding Jimaku files come in (UTF-8,
   UTF-16, Shift-JIS). The parser keeps every line's original index and text.
2. **Dialogue only.** Each line is labelled dialogue, sign, song, sound description or credit.
   - ASS styles and override tags carry most of this: karaoke `\k` tags, `\pos` with a very short
     duration, and style names like OP/ED/Sign.
   - In SRT, a line in （）or【】is a sound description, and one with ♪ is a song.
   - Only dialogue is matched. Everything is moved.
3. **The reference**, in this order:
   1. **The episode's own Japanese text track**, from Jellyfin
      (`/Videos/{id}/{source}/Subtitles/{index}/0/Stream.srt`, the same call Miru uses). Picture
      tracks (PGS) are skipped.
   2. **Another-language text track**, often English. Embeddings work across languages.
   3. **Kaku's own transcript** of the episode. It already exists for any episode Miru asked
      Kaku to transcribe (`jf:<id>`). Otherwise it's made first, about 30 s for 24 minutes. A
      transcript's times are word-level, but wander more than a subtitle track's.

   With several text tracks, each one is reduced to its dialogue and matched against the target.
   The one with the most matched lines wins. A track with too little dialogue to judge (signs and
   songs only) is set aside, and the job says which track it used and why.
4. **Matching.**
   - Every dialogue line on both sides gets an embedding.
   - A pair is a candidate when its similarity stands well above that line's other candidates.
     Japanese against Japanese also gets a cheap character-bigram score, which catches exact
     matches faster than embeddings and without a GPU.
   - Candidates are kept only in a chain that keeps the order of both files (the longest
     increasing chain, the same idea as Yomu's read-along anchors). Those pairs are the anchors.
5. **Fitting.** The anchors' offsets are fitted as the simplest model that explains them:
   - one shift;
   - a frame-rate scale plus a shift (25 / 23.976 = 1.04271);
   - blocks with their own shifts, breaking only between anchors, where the order stays intact
     (cuts, ad breaks, a missing cold open);
   - a scale plus blocks.

   A simpler model wins unless the next one places clearly more anchors within 0.15 s. Every line
   then moves by the shift of the block it starts in. Durations are kept, except under a scale.
6. **Episode packs.** When the target is much longer than the reference and the anchors cluster
   in one stretch of it, that stretch is cut out and matched again on its own. That way a recap
   shared with the next episode doesn't pull lines to the wrong place.
7. **The verdict:**
   - **synced:** the plan is applied.
   - **already in sync:** the best fit moves nothing beyond 0.1 s, and the file is left alone.
   - **partial:** some blocks have too few anchors. Those lines keep the nearest block's shift,
     and the report names them.
   - **refused:** see [Refusing](#refusing).

   The original file is always kept.

### Refusing

Refusals are by rule, so the result doesn't depend on a model's mood:

- **Too few matched lines.** Under 30% of the target's dialogue has an anchor, or under 20
  anchors in all.
- **They cover too little.** The anchors span less than a third of the reference's length. A
  recap or a shared opening matches for a minute and then nothing does.
- **Implausible plan.** A scale other than the known frame-rate ratios (within 0.1%), more than 6
  blocks per 24 minutes, a block shorter than 20 s, or a shift over 10 minutes.

A refused job returns the original file unchanged, with the reason. Making these limits right is
the point of the benchmark (below).

### No LLM by default

The open cases another tool hands to a model (which line starts a block, where an episode pack's
episode ends) are handled here by the rules above. When the rules can't settle a case, the job
ends `partial` or `refused`. A later option could ask a model through any OpenAI-compatible URL
the owner sets, as an extra step that can only choose between plans the code built. It isn't in
this plan: the benchmark should show first how many cases it would change.

## The embedding model

- **Choice:** `intfloat/multilingual-e5-base` (MIT, 278 M parameters, about 1.1 GB in float16).
  - It handles Japanese against Japanese and Japanese against English.
  - It's small enough to sit next to anime-whisper (about 3.7 GB) on the 16 GB GPU with room for
    Jellyfin's transcoding.
- **Alternatives** for the benchmark: `BAAI/bge-m3` (MIT, 568 M, about 2.2 GB), which is better on
  some cross-language sets but twice the size; and `multilingual-e5-small` (MIT, 118 M), if the
  base model brings nothing extra.
- **Running it.**
  - Through `sentence-transformers` on the GPU, loaded on a retime job's first use and unloaded
    after 10 idle minutes, like Whisper.
  - A 24-minute episode is about 300 lines per side, which is well under a second to embed.
  - On the CPU it would be a few seconds, so a CPU fallback is fine when the GPU is busy or
    missing.
  - Embeddings are cached by the text's hash, so a second job for the same episode doesn't embed
    again.
- **Licences:** MIT, like Kaku. `THIRD_PARTY_NOTICES.md` gets the model and `sentence-transformers`
  (Apache-2.0).

## Queueing and the GPU

- **One worker, as today.** Retime jobs go through the same queue, at the `now` priority: they're
  always asked for by someone waiting.
- **A job without a transcript** queues the transcription first and waits for it, so the GPU
  still does one thing at a time.
- **Cost.** A retime job against a text track uses the GPU for about a second (the embeddings);
  the rest is CPU. Against a transcript, it costs one transcription, which is saved and reused
  (Miru gets it as subtitles too).
- **Jellyfin's transcoding** shares the GPU. Nothing changes there: models still unload when idle,
  and a retime job holds far less memory than a transcription.

## API (Kaku 1.13)

| Method | Path | What it does |
| --- | --- | --- |
| POST | `/retime/jobs` | Multipart: `file` (the target) and form fields `itemId` (the Jellyfin episode) and optionally `reference` (`auto`, `track:<index>` or `transcript`). Returns `202` with the job id. |
| GET | `/retime/jobs/{id}` | The job: `state` (queued, running, done, failed), and when done, `outcome` (synced, unchanged, partial, refused) with the report. |
| GET | `/retime/jobs/{id}/file` | The result in the target's own format (`?format=srt` converts). A refused job's original. |

The report has:
- which reference was used and why, with each candidate track's verdict and share of matched
  lines;
- the plan (scale, blocks with their ranges and shifts);
- how many lines were matched, removed (episode packs) or left as partial;
- how far the anchors land from their places after the plan (median and 95th percentile).

Files are kept under `/data/retime/<id>/` for 7 days, then deleted. Transcripts stay as they are
now.

## Benchmark and test set

Built before the alignment code is final: phase 2 isn't done until it beats alass on the set.

- **Real pairs:** episodes in the owner's library that have both an embedded Japanese text track
  and a Jimaku file. The embedded track is the truth for timing. The set lists only item ids and
  stays in `Private/`, never in the repository.
- **Made cases**, from each in-sync file:
  - offsets (±0.5 to ±90 s);
  - 25 fps scaling;
  - one to three cuts of 20–90 s (an ad break or a recap);
  - an added or a missing cold open;
  - two episodes joined (a pack);
  - drift (a slow scale over a stretch);
  - and for refusal: the next episode's file, another series' file, and a signs-and-songs-only
    track.
- **Score**, per case:
  - solved when 95% of the dialogue lines start within 250 ms of where they belong;
  - a wrong file is solved only by a refusal or no change.
- **Compared against:**
  - alass (the CLI, run in the benchmark only, never shipped);
  - Miru's own `SubtitleSync` on the same inputs, through a small command-line target in
    `Packages/Player`;
  - Kaku's retimer with each reference kind.
- **Real files without truth** (Jimaku files against episodes with no Japanese track) are judged
  against the voices instead: the share of dialogue lines that start within 0.5 s of speech in
  Kaku's transcript.
- **The tests** in `Server/kaku/tests` use small made-up subtitle files for every rule: each fit
  model, each refusal, episode packs and encodings. No real titles or text go in them.

## Phases

Each is its own PR and its own Kaku deploy, and each deploy needs the owner's OK.

1. **This plan.**
2. **Alignment, refusal and the benchmark,** as a module and a command (`python3 -m kaku.retime
   target.srt --reference ref.srt|--transcript id`) with no API. Results are reported against
   alass before going further.
3. **The job type, API and web page.** A Retime tab lists jobs with their outcome and a short
   summary (for example "Synced: 25 fps, 2 cuts, 412 of 430 lines" or "Refused: another
   episode"), and has a download link and the original.
4. **Hooks:**
   - Miru's Subtitles sheet gets **Retime with Kaku** next to Auto-Sync. It sends the episode's
     current Jimaku file, then uses the result like a synced file, and Reset still goes back to
     the download.
   - Optionally, a setting to send each new Jimaku download to Kaku first.

## Questions for the owner

- Should Miru keep its on-device Auto-Sync next to **Retime with Kaku**? It works offline and
  without Kaku. If the benchmark shows Kaku far ahead, Auto-Sync could become the fallback.
- Should the LLM option be planned at all, or dropped unless the benchmark shows a clear gap?
- Is it fine for the benchmark to read the embedded tracks and Jimaku files of the owner's
  library? It reads only, writes nothing to Jellyfin, and keeps the list in `Private/`.
