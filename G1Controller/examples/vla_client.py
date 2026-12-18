"""Standalone Python 3.8+ client. The command-line entry point only reads status.

Use an authenticated SSH local forward on 127.0.0.1. No proxy discovery,
redirects, automatic retries, Mac credentials, or joint-order conversion.
"""
import argparse
import http.client
import json
import math
import os
import re
import stat


class BridgeError(RuntimeError):
    """A rejection or transport failure. A lost response does not mean rejection."""


def _credential(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        s = os.fstat(fd)
        if (not stat.S_ISREG(s.st_mode) or s.st_uid != os.geteuid() or
                s.st_nlink != 1 or stat.S_IMODE(s.st_mode) not in (0o400, 0o600)):
            raise ValueError('Expected an owner-only API token file')
        data = os.read(fd, 256)
    finally:
        os.close(fd)
    if not re.fullmatch(rb'[a-zA-Z0-9._~+/-]{32,128}={0,2}\n?', data):
        raise ValueError('Invalid API token')
    return data.strip().decode('ascii')


class VLAClient:
    def __init__(self, token_file, port=8765, timeout=1.0):
        if type(port) is not int or not 1 <= port <= 65535:
            raise ValueError('Invalid local port')
        if not 0 < timeout <= 10:
            raise ValueError('Invalid timeout')
        self.port = port
        self.timeout = timeout
        self._token = _credential(token_file)

    def _request(self, path, body=None):
        headers = {'Authorization': 'Bearer ' + self._token, 'Connection': 'close'}
        payload = None
        if body is not None:
            payload = json.dumps(body, allow_nan=False, separators=(',', ':')).encode('ascii')
            headers['Content-Type'] = 'application/json'
        conn = http.client.HTTPConnection('127.0.0.1', self.port, timeout=self.timeout)
        try:
            conn.request('GET' if body is None else 'POST', path, payload, headers)
            response = conn.getresponse()
            data = response.read(65537)
            if len(data) > 65536:
                raise BridgeError('Oversized response')
            obj = json.loads(data.decode('utf-8'))
            if not isinstance(obj, dict):
                raise BridgeError('Malformed response')
            if response.status != 200:
                code = obj.get('error')
                if not isinstance(code, str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,64}', code):
                    code = 'request_failed'
                raise BridgeError('HTTP %d %s' % (response.status, code))
            return obj
        except (OSError, http.client.HTTPException, ValueError, RecursionError):
            raise BridgeError('Connection or response error. Outcome unknown. Read status again.') from None
        finally:
            conn.close()

    def status(self):
        """Read only. This cannot keep the supervising Mac session alive."""
        return self._request('/v1/status')

    def submit(self, observed, seq, q):
        """One API submission from an existing observation. Never invoked by main.

        observed is the unmodified status used at inference time. Do not use a
        new sample or epoch to revive a stale prediction.
        """
        automatic = observed.get('mac_stop_only') is True
        available = (observed.get('api_available') is True and observed.get('mode') in ('vision', 'api')
                     if automatic else observed.get('mode') == 'api' and observed.get('mac_online') is True)
        if not (available and observed.get('ready') is True and observed.get('locked') is False):
            raise BridgeError('API control unavailable in this observation')
        if type(seq) is not int or seq < 1:
            raise ValueError('Positive integer seq required')
        values = list(q)
        if len(values) != 14 or not all(type(x) in (int, float) and math.isfinite(x) for x in values):
            raise ValueError('Expected 14 finite joint values in bridge order')
        return self._request('/v1/api/target', {
            'epoch': observed['epoch'], 'sample': observed['sample'], 'seq': seq, 'q': values,
        })


def main():
    parser = argparse.ArgumentParser(description='Read the local G1 bridge status once')
    parser.add_argument('--token-file', required=True, help='Private api.token file')
    parser.add_argument('--port', type=int, default=8765, help='Local SSH-forward port')
    args = parser.parse_args()
    try:
        status = VLAClient(args.token_file, args.port).status()
    except (OSError, ValueError, BridgeError) as exc:
        parser.exit(1, '%s\n' % exc)
    fields = ('simulation', 'mode', 'locked', 'reason', 'ready', 'mac_online', 'api_available',
              'feedback_age_ms', 'sample', 'epoch')
    print(json.dumps({k: status.get(k) for k in fields}, indent=2, allow_nan=False))


if __name__ == '__main__':
    main()
