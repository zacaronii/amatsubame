"""Downloads the podcast model (Cohere Transcribe 2, Apache-2.0) into the models folder, once:
`./get-podcast-model.sh` (docs/kaku.md ▸ The podcast model). One fixed revision, data files only,
and the weights are checked against their known SHA-256."""
from __future__ import annotations

import argparse
import hashlib
import os
import shutil

from .cohere import COHERE_FOLDER, DONE, FILES, REPOSITORY, REVISION, WEIGHTS_SHA256, check_downloaded


def sha256(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as file:
        while block := file.read(1 << 22):
            digest.update(block)
    return digest.hexdigest()


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--models', default=os.environ.get('KAKU_MODELS', '/models'))
    target = os.path.join(parser.parse_args(arguments).models, COHERE_FOLDER)
    try:
        check_downloaded(target)
        print(f'{target} is there already')
        return
    except RuntimeError:
        pass
    from huggingface_hub import snapshot_download
    # A download that stopped goes on where it was.
    work = target + '.tmp'
    snapshot_download(REPOSITORY, revision=REVISION, local_dir=work, allow_patterns=list(FILES))
    if sha256(os.path.join(work, 'model.safetensors')) != WEIGHTS_SHA256:
        raise SystemExit(f'The weights in {work} aren’t the ones expected: delete that folder and try again.')
    shutil.rmtree(os.path.join(work, '.cache'), ignore_errors=True)
    with open(os.path.join(work, DONE), 'w', encoding='utf-8') as file:
        file.write(REVISION + '\n')
    shutil.rmtree(target, ignore_errors=True)
    os.replace(work, target)
    print(f'downloaded {REPOSITORY}@{REVISION[:7]} into {target}')


if __name__ == '__main__':
    main()
