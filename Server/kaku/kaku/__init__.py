"""Kaku (書く): keeps Japanese Audiobookshelf libraries transcribed, and Jellyfin episodes on
request. See docs/kaku.md."""

VERSION = '1.14.0'
# Bumped when the pipeline's output changes, so earlier transcripts are made again.
PIPELINE = 2


def model_key(model):
    """What a transcript is "by": the model and the pipeline version (kept per transcript, so the
    apps can say what made it)."""
    return f'{model}/p{PIPELINE}'


def same_audio(one, other):
    """Whether two fingerprints are of the same audio. Audiobookshelf's carry each file's inode
    (`ino:size:duration`), which changes when the file only moves to another disk and Audiobookshelf
    scans it again: a file of the same size and duration is the same one (1.12.1). Except when a
    book's files only changed places, which equal parts don't show by size and duration."""
    if one == other:
        return True
    ones, others = one.split('+'), other.split('+')
    places = {file.split(':')[0]: place for place, file in enumerate(ones)}
    if any(places.get(file.split(':')[0], place) != place for place, file in enumerate(others)):
        return False
    return len(ones) == len(others) and all(map(_same_file, ones, others))


def _same_file(one, other):
    one, other = one.split(':'), other.split(':')
    # Without a size (0) there's only the inode to go by; Jellyfin's have four parts and no inode.
    return len(one) == len(other) == 3 and one[1:] == other[1:] and one[1] != '0'


def is_current(saved_key, saved_fingerprint, fingerprint):
    """A saved transcript still serves when its audio is unchanged and it came from this pipeline
    version. Another model doesn't make it stale: changing `KAKU_MODEL` affects new jobs and
    Transcribe Again only, so a library isn't transcribed again for it."""
    return same_audio(saved_fingerprint, fingerprint) and saved_key.endswith(f'/p{PIPELINE}')
