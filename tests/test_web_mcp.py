"""Offline checks for the web tools: no request leaves the PC.   python -I tests/test_web_mcp.py"""
import importlib.util
import json
import os
import subprocess
import sys

PATH = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'tools', 'web-mcp.py')
spec = importlib.util.spec_from_file_location('web_mcp', PATH)
w = importlib.util.module_from_spec(spec)
spec.loader.exec_module(w)
bad = 0


def check(name, ok, detail=''):
    global bad
    bad += not ok
    print(('PASS  ' if ok else 'FAIL  ') + name + ('' if ok else f'  [{str(detail)[:300]}]'))


def refused(fn, *a):
    try:
        fn(*a)
        return False
    except w.Refused:
        return True


for host in ('127.0.0.1', 'localhost', '::1', '10.0.0.1', '192.168.1.1', '169.254.169.254'):
    check(f'private address refused: {host}', refused(w.vetted_addresses, host, 80))
for url in ('file:///c:/windows/win.ini', 'ftp://example.com/', 'http://user:pw@example.com/'):
    check(f'link refused: {url}', refused(w.normalize_url, url))
check('plain name gets https', w.normalize_url('example.com/a b') == 'https://example.com/a%20b', w.normalize_url('example.com/a b'))
text, title, _, _ = w.extract('<title>T</title><script>bad()</script><h1>Head</h1><p>Body <a href="/x">link</a></p>', 'https://example.com/', True)
check('page becomes text', title == 'T' and '# Head' in text and 'bad()' not in text and '[link](https://example.com/x)' in text, text)

msgs = [{'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {}}, {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
        {'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call', 'params': {'name': 'fetch', 'arguments': {'url': 'http://127.0.0.1/'}}}]
p = subprocess.run([sys.executable, '-I', '-X', 'utf8', PATH], input=''.join(json.dumps(m) + '\n' for m in msgs).encode(), capture_output=True, timeout=60)
out = [json.loads(line) for line in p.stdout.splitlines()]
check('speaks MCP', len(out) == 3 and [t['name'] for t in out[1]['result']['tools']] == ['search', 'fetch'], p.stdout[:300])
check('will not fetch from this PC', len(out) == 3 and out[2]['result']['isError'] and 'private' in out[2]['result']['content'][0]['text'], out[-1:])
sys.exit(1 if bad else 0)
