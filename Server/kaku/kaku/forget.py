"""Forgets the transcripts whose file is really gone, so the next check queues those episodes again:
`python3 -m kaku.forget [--dry-run]` inside the container. Kaku itself never does that when many are
missing at once: the folder may just be away."""
from __future__ import annotations

import argparse
import os
import sqlite3

from .config import Config


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dry-run', action='store_true', help='count them, change nothing')
    arguments = parser.parse_args()
    connection = sqlite3.connect(os.path.join(Config.from_env().data_dir, 'kaku.db'), timeout=30)
    rows = connection.execute('SELECT item_id, episode_id, path FROM transcript').fetchall()
    gone = [row[:2] for row in rows if not os.path.isfile(row[2])]
    if not arguments.dry_run:
        with connection:
            connection.executemany('DELETE FROM transcript WHERE item_id = ? AND episode_id = ?', gone)
    connection.close()
    print(f'{len(gone)} of {len(rows)} transcripts {"have no file" if arguments.dry_run else "forgotten"}')


if __name__ == '__main__':
    main()
