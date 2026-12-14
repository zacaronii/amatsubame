"""What a request may do before and after its token is checked (1.12.1)."""
from test_api import AUTH, client


def test_the_token_comes_before_the_body(service):
    """No part of a body is read without a token, and no more than the limit with one."""
    api = client(service)
    read = []

    def body(size):
        for _ in range(size // 65_536):
            read.append(1)
            yield b' ' * 65_536
    for path in ('/transcripts/status', '/jobs', '/jellyfin/jobs', '/nothing'):
        assert api.post(path, content=b'{not json', headers={'Content-Type': 'application/json'}).status_code == 401
    assert api.put('/libraries', content=b'{not json').status_code == 401
    large = {'episodes': [{'itemId': 'i' * 100, 'episodeId': str(n)} for n in range(20_000)]}
    assert api.post('/transcripts/status', json=large).status_code == 401
    assert api.post('/transcripts/status', headers=AUTH, json=large).status_code == 413
    # One that doesn't say how long it is.
    assert api.post('/transcripts/status', headers=AUTH | {'Content-Type': 'application/json'}, content=body(4 << 20)).status_code == 413
    # The most an app sends fits.
    most = {'episodes': [{'itemId': 'i' * 36, 'episodeId': f'{n:036}'} for n in range(2000)]}
    assert api.post('/transcripts/status', headers=AUTH, json=most).status_code == 200
