"""Telling a server that isn't there from a file that's no good (1.12.1). Audiobookshelf or Jellyfin
restarting, or a proxy answering for them, says nothing about the job that met it: the queue waits
for the server, and the job keeps its attempts."""
from __future__ import annotations

import contextlib
import http.client
import json
import ssl
import urllib.error


class Unreachable(Exception):
    """The server isn't answering (or something else answers in its place): everything from it waits."""

    def __init__(self, server, reason):
        super().__init__(f'{server} isn’t answering: {reason}')
        self.server = server


class Unanswered(Exception):
    """The server is up, but this one request failed on its side: that job is tried again later."""


class CutOff(Exception):
    """A file that ended before the length its server announced."""


def is_servers_fault(error):
    """Whether a request's error may be the server's (or its proxy's) rather than the file's."""
    if isinstance(error, urllib.error.HTTPError):
        return error.code in (401, 403, 404, 408, 429) or error.code >= 500
    return isinstance(error, (urllib.error.URLError, TimeoutError, ConnectionError, http.client.HTTPException,
                              ssl.SSLError, json.JSONDecodeError, CutOff))


class Source:
    """What the Audiobookshelf and Jellyfin clients share. `name` is the server's, for messages."""
    name = 'The server'

    def probe(self):
        """Raises unless the server itself answers right now."""
        raise NotImplementedError

    def must_answer(self):
        """Raises Unreachable unless the server itself answers right now."""
        try:
            self.probe()
        except Exception as error:
            raise Unreachable(self.name, str(error) or type(error).__name__) from error

    @contextlib.contextmanager
    def answering(self):
        """Around requests: a failure that may be the server's becomes Unreachable when the server
        doesn't answer anything else either, and Unanswered when it does."""
        try:
            yield
        except Exception as error:
            if not is_servers_fault(error):
                raise
            self.must_answer()
            raise Unanswered(f'{self.name}: {str(error) or type(error).__name__}') from error
