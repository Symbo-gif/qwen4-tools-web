#!/usr/bin/env python3
"""Web access for the local model: a small MCP server (stdio, one JSON-RPC message per line).

Tools: fetch (a public page -> text) and search. llama-server puts the server name from
mcp-servers.json in front, so the model sees them as web_fetch and web_search.

Search uses documented public APIs that need no account: Stack Overflow, GitHub, MDN, Wikipedia,
Hacker News, npm, crates.io. For general web search put a Brave Search API key in
brave-search-key.txt next to this file (that path has never been run with a real key). Public search
pages such as DuckDuckGo and Bing turn automated requests away, and this tool does not try to get
around that.

Standard library only; nothing to install. Started by llama-server when the model is launched
with start-qwen4-tools.ps1.

Where fetch may go: public http(s) addresses only. Loopback, private and link-local ranges, this
PC's own addresses (including its public IPv6 ones) and the rest of its IPv6 home network are
refused. The address is checked on the connection itself, so a redirect or a second DNS answer
cannot get around it. Exception: when Windows or the environment has a proxy configured, the proxy
makes the connections and only the first check applies.

One call is bounded: 3 MB downloaded, 3 MB after decompression, and 24 seconds in all. Each call
runs in a worker thread; if it is not done in time the main loop answers "gave up", closes the
call's connections and moves on, so one slow or hostile site cannot block later calls.
(llama-server itself gives up on an MCP call after 30 s.)
"""
import concurrent.futures
import html
import http.client
import ipaddress
import json
import os
import re
import codecs
import socket
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from html.parser import HTMLParser

UA = 'qwen4-tools-web/1.0 (local assistant on a personal PC; requests are started by its user)'
BRAVE_KEY_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'brave-search-key.txt')   # optional: a Brave Search API key, alone on the first line
MAX_BYTES = 3_000_000          # most we download from one page, and most we keep after decompression
DEFAULT_CHARS = 12_000         # most text returned per call unless asked otherwise
SOCKET_TIMEOUT = 6             # seconds for one connect or one read
CALL_SECONDS = 15              # seconds of network time one tool call may use
HARD_SECONDS = 24              # after this the main loop answers for the call, whatever it is doing
TEXT_BUDGET = 2 * MAX_BYTES    # most characters of extracted text kept from one page


class Call:
    """What one tool call may use: a deadline, and the connections to close if it overruns."""
    def __init__(self):
        self.deadline = time.monotonic() + CALL_SECONDS
        self.socks = []


_tl = threading.local()
_active = Call()               # the call the main loop is waiting for


def current():
    return getattr(_tl, 'call', None) or _active


class Refused(Exception):
    pass


def remaining():
    return current().deadline - time.monotonic()


def step_timeout():
    left = remaining()
    if left <= 0:
        raise Refused(f'gave up after {CALL_SECONDS} seconds')
    return min(SOCKET_TIMEOUT, left)


# ---------------------------------------------------------------------------------------------
# Which addresses may be contacted
# ---------------------------------------------------------------------------------------------
def own_addresses():
    out = set()
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None):
            out.add(ipaddress.ip_address(info[4][0].split('%')[0]))
    except (OSError, ValueError):
        pass
    # Second source, in case the name lookup fails: the addresses Windows would send from.
    # (A UDP "connect" only picks a route; nothing is sent.)
    for family, target in ((socket.AF_INET, '192.0.2.1'), (socket.AF_INET6, '2001:db8::1')):
        try:
            with socket.socket(family, socket.SOCK_DGRAM) as probe:
                probe.connect((target, 9))
                out.add(ipaddress.ip_address(probe.getsockname()[0].split('%')[0]))
        except (OSError, ValueError):
            pass
    return out


def is_public(ip, own):
    if getattr(ip, 'ipv4_mapped', None):
        ip = ip.ipv4_mapped
    if not ip.is_global or ip in own:
        return False
    if ip.version == 6:
        if ip.sixtofour is not None and not is_public(ip.sixtofour, own):
            return False
        if ip in ipaddress.ip_network('64:ff9b::/96') and not is_public(ipaddress.ip_address(int(ip) & 0xFFFFFFFF), own):
            return False
        for mine in own:                                           # the home network's own IPv6 prefix
            if mine.version == 6 and mine.is_global and (int(ip) >> 64) == (int(mine) >> 64):
                return False
    return True


def vetted_addresses(host, port):
    """Resolve host once; return its addresses, or raise Refused if any of them is not public."""
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except (socket.gaierror, UnicodeError) as e:
        raise Refused(f'host {host} could not be found ({e})')
    own, out = own_addresses(), []
    for info in infos:
        ip = ipaddress.ip_address(info[4][0].split('%')[0])
        if not is_public(ip, own):
            raise Refused(f'{host} is an address on this PC or a private network ({ip}); web_fetch only reaches public sites')
        if str(ip) not in out:
            out.append(str(ip))
    if not out:
        raise Refused(f'host {host} has no address')
    return out


def connect_vetted(host, port):
    last = None
    for ip in vetted_addresses(host, port):
        try:
            sock = socket.create_connection((ip, port), timeout=step_timeout())
            current().socks.append(sock)
            return sock
        except OSError as e:
            last = e
    raise last or OSError(f'could not connect to {host}')


class PinnedHTTPConnection(http.client.HTTPConnection):
    """Connects only to an address that passed the check, so the check and the connection agree."""
    def connect(self):
        self.sock = connect_vetted(self.host, self.port)


class PinnedHTTPSConnection(http.client.HTTPSConnection):
    def connect(self):
        sock = connect_vetted(self.host, self.port)
        self.sock = self._context.wrap_socket(sock, server_hostname=self.host)
        current().socks.append(self.sock)


class PinnedHTTPHandler(urllib.request.HTTPHandler):
    def http_open(self, req):
        return self.do_open(PinnedHTTPConnection, req)


class PinnedHTTPSHandler(urllib.request.HTTPSHandler):
    def https_open(self, req):
        return self.do_open(PinnedHTTPSConnection, req, context=self._context)


def normalize_url(url):
    """Return a clean absolute http(s) URL (spaces and non-English letters encoded), or raise Refused."""
    url = str(url).strip()
    if not re.match(r'^[a-zA-Z][a-zA-Z0-9+.-]*://', url):
        url = 'https://' + url
    p = urllib.parse.urlsplit(url)
    scheme = p.scheme.lower()
    if scheme not in ('http', 'https'):
        raise Refused(f'only http and https links can be fetched, not {scheme}')
    if '@' in p.netloc:
        raise Refused('links with a user name or password in them are not fetched')
    host, port = p.hostname, p.port                                # .port raises ValueError if it is not a number
    if not host:
        raise Refused('the link has no host name')
    if any(ch in host for ch in '\u00df\u03c2\u200c\u200d'):
        raise Refused('this host name contains a letter that programs translate in different ways; use its xn-- form')
    if ':' in host:
        netloc = f'[{host}]'
    else:
        try:
            netloc = host if host.isascii() else host.encode('idna').decode('ascii')
        except UnicodeError:
            raise Refused(f'{host} is not a valid host name')
    if port is not None:
        netloc += f':{port}'
    path = urllib.parse.quote(p.path or '/', safe="/%:@!$&'()*+,;=~-._")
    query = urllib.parse.quote(p.query, safe="=&%/:@!$'()*+,;?~-._[]")
    return urllib.parse.urlunsplit((scheme, netloc, path, query, ''))


def check_public(url):
    """First check, before any connection. With a proxy this is the only check."""
    p = urllib.parse.urlsplit(url)
    if p.scheme not in ('http', 'https') or not p.hostname:
        raise Refused('only http and https links can be fetched')
    try:
        vetted_addresses(p.hostname, p.port or (443 if p.scheme == 'https' else 80))
    except Refused:
        if not (PROXIED and 'could not be found' in str(sys.exc_info()[1])):
            raise                                                  # behind a proxy, names may only resolve there


class CheckedRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        try:
            step_timeout()
            if len(newurl) > 4000:
                raise Refused('the site redirected to an unreasonably long address')
            check_public(newurl)
            return super().redirect_request(req, fp, code, msg, headers, newurl)
        finally:
            fp.close()                                             # otherwise urllib reads the redirect's whole body, unbounded


class NoRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise Refused('the search service answered with a redirect, which is not followed for a request that carries the key')


_proxies = urllib.request.getproxies()
PROXIED = any(k in _proxies for k in ('http', 'https', 'all'))    # a "no proxy" list alone is not a proxy
_pinned = [] if PROXIED else [PinnedHTTPHandler(), PinnedHTTPSHandler()]
OPENER = urllib.request.build_opener(CheckedRedirects(), *_pinned)
OPENER_NO_REDIRECT = urllib.request.build_opener(NoRedirects(), *_pinned)


def inflate(raw, encoding):
    """Undo gzip/deflate, keeping at most MAX_BYTES. Returns (bytes, was_cut)."""
    for wbits in ((16 + zlib.MAX_WBITS,) if encoding == 'gzip' else (zlib.MAX_WBITS, -zlib.MAX_WBITS)):
        try:
            d = zlib.decompressobj(wbits)
            out = d.decompress(raw, MAX_BYTES)
            return out, bool(d.unconsumed_tail)
        except zlib.error:
            continue
    return raw, False


def http_get(url, headers=None, opener=None):
    check_public(url)
    req = urllib.request.Request(url, headers={
        'User-Agent': UA, 'Accept': 'text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.5',
        'Accept-Language': 'en-US,en;q=0.8', 'Accept-Encoding': 'gzip, deflate', **(headers or {})})
    with (opener or OPENER).open(req, timeout=step_timeout()) as r:
        chunks, size, cut = [], 0, False
        while size <= MAX_BYTES:
            if remaining() <= 0:
                cut = True
                break
            try:
                chunk = r.read1(65536)
            except (socket.timeout, TimeoutError):
                cut = True
                break
            if not chunk:
                break
            chunks.append(chunk)
            size += len(chunk)
        raw = b''.join(chunks)
        if len(raw) > MAX_BYTES:
            raw, cut = raw[:MAX_BYTES], True
        enc = (r.headers.get('Content-Encoding') or '').lower()
        if enc in ('gzip', 'deflate'):
            raw, cut2 = inflate(raw, enc)
            cut = cut or cut2
        return r.geturl(), r.headers.get_content_type(), r.headers.get_content_charset(), raw, cut


WEB_CHARSETS = re.compile(r'^(utf[-_]?(8|16)([-_](le|be|sig))?|ascii|iso8859[-_]\d+|cp(125\d|866|874|932|949|950)|shift_jis|euc[-_](jp|kr)|'
                          r'iso2022[-_]jp|gbk|gb18030|gb2312|big5|koi8[-_][ru]|mac[-_]roman|tis[-_]620)$')


def decode(raw, charset):
    if not charset:
        m = re.search(rb'<meta[^>]{0,200}charset=["\']?([\w-]+)', raw[:4096], re.I)
        charset = m.group(1).decode('ascii', 'replace') if m else 'utf-8'
    try:
        name = codecs.lookup(charset).name
    except (LookupError, ValueError, TypeError):
        name = 'utf-8'
    if not WEB_CHARSETS.match(name):                               # Python knows codecs no web page should name (some are very slow)
        name = 'utf-8'
    try:
        text = raw.decode(name, 'replace')
    except (LookupError, ValueError, TypeError):
        text = raw.decode('utf-8', 'replace')
    if not isinstance(text, str):
        text = raw.decode('utf-8', 'replace')
    return text.encode('utf-8', 'replace').decode('utf-8')          # no lone surrogates


# ---------------------------------------------------------------------------------------------
# HTML -> text
# ---------------------------------------------------------------------------------------------
class TextExtractor(HTMLParser):
    SKIP = frozenset({'script', 'style', 'noscript', 'svg', 'template', 'iframe', 'canvas', 'select', 'button', 'nav', 'footer'})
    BLOCK = frozenset({'p', 'div', 'section', 'article', 'main', 'header', 'aside', 'br', 'hr', 'tr', 'table', 'ul', 'ol',
                       'blockquote', 'dl', 'dt', 'dd', 'figure', 'figcaption', 'details', 'summary', 'form'})
    HEAD = frozenset({'h1', 'h2', 'h3', 'h4', 'h5', 'h6'})

    def __init__(self, base, links, skip=None):
        super().__init__(convert_charrefs=True)
        self.base, self.links, self.skip_tags = base, links, self.SKIP if skip is None else skip
        self.parts = [[False, []]]                                 # [is_code, pieces]
        self.skip, self.pre, self.title, self.in_title, self.href = 0, 0, '', False, None
        self.size, self.full = 0, False

    def add(self, s):
        if self.full:
            return
        self.size += len(s)
        if self.size > TEXT_BUDGET:
            self.full = True
            return
        self.parts[-1][1].append(s)

    def handle_starttag(self, tag, attrs):
        if tag in self.skip_tags:
            self.skip += 1
            return
        if self.skip:
            return
        if tag == 'title':
            self.in_title = True
        elif tag == 'pre':
            self.pre += 1
            if self.pre == 1:
                self.parts.append([True, []])
        elif tag in self.HEAD:
            self.add('\n\n' + '#' * int(tag[1]) + ' ')
        elif tag == 'li':
            self.add('\n- ')
        elif tag in ('td', 'th'):
            self.add(' | ')
        elif tag == 'a' and self.links:
            self.href = dict(attrs).get('href')
            if self.href:
                self.add('[')
        elif tag in self.BLOCK:
            self.add('\n')

    def handle_endtag(self, tag):
        if tag in self.skip_tags:
            self.skip = max(0, self.skip - 1)
            return
        if self.skip:
            return
        if tag == 'title':
            self.in_title = False
        elif tag == 'pre':
            if self.pre == 1:
                self.parts.append([False, []])
            self.pre = max(0, self.pre - 1)
        elif tag == 'a' and self.links and self.href:
            try:
                target = urllib.parse.urljoin(self.base, self.href)
            except ValueError:
                target = ''
            self.add(f']({target})' if 0 < len(target) <= 2000 else ']')
            self.href = None
        elif tag in self.BLOCK or tag in self.HEAD:
            self.add('\n')

    def handle_data(self, data):
        if self.in_title:
            if len(self.title) < 300:
                self.title = (self.title + data)[:300]
        elif not self.skip:
            self.add(data)

    def text(self):
        out = []
        for is_code, pieces in self.parts:
            s = ''.join(pieces)
            if is_code:
                if s.strip():
                    out.append('\n```\n' + s.strip('\r\n') + '\n```\n')
                continue
            s = re.sub(r'[ \t\r\f\v\u00a0]+', ' ', s)             # every step here is linear in the page size
            s = '\n'.join(line.strip() for line in s.split('\n'))
            out.append(re.sub(r'\n{3,}', '\n\n', s))
        return ''.join(out).strip()


def extract(page, base, links, skip=None):
    """Returns (text, title, a skipped element was never closed, text budget reached)."""
    ex = TextExtractor(base, links, skip)
    ex.feed(page)
    ex.close()
    return ex.text(), re.sub(r'\s+', ' ', ex.title).strip(), ex.skip > 0 or ex.in_title, ex.full


TEXT_TYPES = ('application/json', 'application/xml', 'application/javascript', 'application/x-yaml', 'application/toml', 'application/x-sh')


def web_fetch(url, start=0, max_chars=DEFAULT_CHARS, links=False):
    url = normalize_url(url)
    start, max_chars = max(0, int(start)), max(500, min(int(max_chars), 60_000))
    final, ctype, charset, raw, cut = http_get(url)
    title = ''
    looks_html = raw[:300].lstrip().lower().startswith((b'<!doctype html', b'<html'))
    if ctype in ('text/html', 'application/xhtml+xml') or (ctype == 'text/plain' and looks_html):
        page = decode(raw, charset)
        base = final if len(final) <= 2000 else url
        text, title, unclosed, full = extract(page, base, bool(links))
        if (unclosed or (len(text) < 200 and len(raw) > 5000)) and remaining() > -5:
            # e.g. a <nav> that is never closed swallowed the article: read again without skipping those
            wider, _, _, full2 = extract(page, base, bool(links), TextExtractor.SKIP - {'nav', 'footer'})
            if len(wider) > len(text):
                text, full = wider, full2
        cut = cut or full
        if len(text) < 200 and len(raw) > 5000:
            text += '\n\n(Almost no readable text was found on this page. It may be built by scripts in the browser, which web_fetch does not run.)'
    elif ctype.startswith('text/') or ctype in TEXT_TYPES or ctype.endswith(('+json', '+xml')):
        text = decode(raw, charset)
    else:
        return f'URL: {final}\nThis is a {ctype} file ({len(raw):,} bytes{"+" if cut else ""}), not text. web_fetch only reads web pages and text files.'
    total = len(text)
    piece = text[start:start + max_chars]
    end = start + len(piece)
    head = [f'URL: {final}' if len(final) <= 500 else f'URL: {final[:500]}... (long address shortened)']
    if title:
        head.append(f'Title: {title}')
    head.append(f'Characters {start}-{end} of {total}' + (' (the page was cut off: size or time limit reached)' if cut else ''))
    if end < total:
        head.append(f'More text follows: call web_fetch again with start={end}.')
    return '\n'.join(head) + '\n\n' + piece


# ---------------------------------------------------------------------------------------------
# Search
# ---------------------------------------------------------------------------------------------
def strip_tags(s):
    return re.sub(r'\s+', ' ', html.unescape(re.sub(r'<[^>]{0,2000}>', '', str(s)))).strip()


def get_json(url, headers=None, opener=None):
    _, _, _, raw, cut = http_get(url, {'Accept': 'application/json', 'Accept-Encoding': 'gzip', **(headers or {})}, opener)
    if cut:
        raise ValueError('the answer was too large or too slow')
    return json.loads(raw.decode('utf-8', 'replace'))


def q(text):
    return urllib.parse.quote_plus(text)


def brave_key():
    """Returns (key, problem). No file -> (None, None)."""
    try:
        with open(BRAVE_KEY_FILE, encoding='utf-8-sig') as f:
            lines = [line.strip() for line in f.read(4096).splitlines() if line.strip()]
    except FileNotFoundError:
        return None, None
    except (OSError, UnicodeError):
        return None, f'the key file {BRAVE_KEY_FILE} could not be read as text; save it as plain UTF-8 with the key alone on the first line'
    if not lines:
        return None, None
    key = lines[0]
    if not re.fullmatch(r'[\x21-\x7e]{8,200}', key):
        return None, f'the first line of {BRAVE_KEY_FILE} does not look like a key (it must be one word of plain characters)'
    return key, None


def src_web(query, n):
    key, problem = brave_key()
    if not key:
        raise Refused(problem or f'general web search needs a Brave Search API key in {BRAVE_KEY_FILE}')
    d = get_json(f'https://api.search.brave.com/res/v1/web/search?count={n}&q={q(query)}', {'X-Subscription-Token': key}, OPENER_NO_REDIRECT)
    return [(strip_tags(r.get('title', '')), r.get('url', ''), strip_tags(r.get('description', ''))) for r in (d.get('web') or {}).get('results', [])]


def src_stackoverflow(query, n):
    d = get_json(f'https://api.stackexchange.com/2.3/search/advanced?order=desc&sort=relevance&site=stackoverflow&pagesize={n}&q={q(query)}')
    return [(html.unescape(i.get('title', '')), i.get('link', ''),
             f"score {i.get('score', 0)}, {i.get('answer_count', 0)} answers{', accepted answer' if i.get('accepted_answer_id') else ''}; tags: {', '.join(i.get('tags', [])[:5])}")
            for i in d.get('items', [])]


def src_github(query, n):
    d = get_json(f'https://api.github.com/search/repositories?per_page={n}&q={q(query)}', {'Accept': 'application/vnd.github+json'})
    return [(i.get('full_name', ''), i.get('html_url', ''), f"{i.get('stargazers_count', 0)} stars. {i.get('description') or ''}".strip()) for i in d.get('items', [])]


def src_github_issues(query, n):
    d = get_json(f'https://api.github.com/search/issues?per_page={n}&q={q(query)}', {'Accept': 'application/vnd.github+json'})
    return [(i.get('title', ''), i.get('html_url', ''), f"{'pull request' if 'pull_request' in i else 'issue'}, {i.get('state')}, {i.get('comments', 0)} comments") for i in d.get('items', [])]


def src_mdn(query, n):
    d = get_json(f'https://developer.mozilla.org/api/v1/search?size={n}&q={q(query)}')
    return [(i.get('title', ''), 'https://developer.mozilla.org' + i.get('mdn_url', ''), i.get('summary', '')) for i in d.get('documents', [])]


def src_wikipedia(query, n):
    d = get_json(f'https://en.wikipedia.org/w/api.php?action=query&list=search&format=json&srlimit={n}&srsearch={q(query)}')
    return [(i.get('title', ''), 'https://en.wikipedia.org/wiki/' + urllib.parse.quote(i.get('title', '').replace(' ', '_')), strip_tags(i.get('snippet', '')))
            for i in d.get('query', {}).get('search', [])]


def src_hackernews(query, n):
    d = get_json(f'https://hn.algolia.com/api/v1/search?hitsPerPage={n}&query={q(query)}')
    return [(i.get('title') or i.get('story_title') or '(comment)', i.get('url') or f"https://news.ycombinator.com/item?id={i.get('objectID')}",
             f"{i.get('points') or 0} points, {i.get('num_comments') or 0} comments; discussion: https://news.ycombinator.com/item?id={i.get('objectID')}")
            for i in d.get('hits', [])]


def src_npm(query, n):
    d = get_json(f'https://registry.npmjs.org/-/v1/search?size={n}&text={q(query)}')
    return [(f"{p.get('name', '')} {p.get('version', '')}", (p.get('links') or {}).get('npm', ''), p.get('description', ''))
            for p in (o.get('package') or {} for o in d.get('objects', []))]


def src_crates(query, n):
    d = get_json(f'https://crates.io/api/v1/crates?per_page={n}&q={q(query)}')
    return [(f"{c.get('name', '')} {c.get('max_version', '')}", f"https://crates.io/crates/{c.get('name', '')}", c.get('description') or '') for c in d.get('crates', [])]


SOURCES = {'web': src_web, 'stackoverflow': src_stackoverflow, 'github': src_github, 'github_issues': src_github_issues, 'mdn': src_mdn,
           'wikipedia': src_wikipedia, 'hackernews': src_hackernews, 'npm': src_npm, 'crates': src_crates}
AUTO_WITHOUT_KEY = ('stackoverflow', 'github', 'mdn', 'wikipedia')


def run_source(name, query, n):
    try:
        return name, list(SOURCES[name](query, n))[:n], None       # some services ignore the size asked for
    except Refused as e:
        return name, [], str(e)
    except urllib.error.HTTPError as e:
        return name, [], f'HTTP {e.code} {e.reason}' + (' (rate limit; wait a minute)' if e.code in (403, 429) else '')
    except Exception as e:
        return name, [], f'{type(e).__name__}: {e}'


def search_many(names, query, n):
    """Ask every source at the same time, then keep n results, taking them from the sources in turn."""
    per = max(1, -(-n // len(names)))
    call = current()

    def work(name):
        _tl.call = call                                            # the pool's threads share this call's deadline
        return run_source(name, query, per)

    with concurrent.futures.ThreadPoolExecutor(max_workers=len(names)) as pool:
        results = list(pool.map(work, names))
    keep, total, turn = {name: 0 for name in names}, 0, 0
    while total < n:
        took = False
        for name, hits, _ in results:
            if total < n and keep[name] == turn and turn < len(hits):
                keep[name] += 1
                total += 1
                took = True
        if not took:
            break
        turn += 1
    return [(name, hits[:keep[name]], err) for name, hits, err in results]


def web_search(query, source='auto', max_results=8):
    query = ' '.join(str(query).split())[:400]
    if not query:
        raise Refused('the search query is empty')
    n = max(1, min(int(max_results), 20))
    source = str(source or 'auto').lower()
    notes, results, whole_web = [], None, False
    if source == 'auto':
        key, problem = brave_key()
        if problem:
            notes.append(f'General web search is off: {problem}.')
        if key:
            results = search_many(('web',), query, n)
            if results[0][1]:
                whole_web = True
            else:
                notes.append(f'General web search gave nothing ({results[0][2] or "no results"}); searched developer sites instead.')
                results = None
        if results is None:
            results = search_many(AUTO_WITHOUT_KEY, query, n)
    elif source in SOURCES:
        results = search_many((source,), query, n)
    else:
        raise Refused(f'unknown source "{source}"; use one of: auto, {", ".join(SOURCES)}')
    lines, found = [f'Search results for "{query}":'], 0
    for name, hits, err in results:
        lines.append(f'\n[{name}]' + (f' not available: {err}' if err else '' if hits else ' no results'))
        for title, href, note in hits:
            found += 1
            lines.append(f'{found}. {title}\n   {href}' + (f'\n   {note}' if note else ''))
    lines.append('')
    lines.extend(notes)
    if source == 'auto' and not whole_web:
        lines.append('Note: this was a search of developer sites, not the whole web. Other sources: github_issues, hackernews, npm, crates. '
                     'If you know a likely page, read it with web_fetch.')
    elif found:
        lines.append('Use web_fetch on a link to read the page.')
    return '\n'.join(lines).rstrip()


# ---------------------------------------------------------------------------------------------
# MCP plumbing
# ---------------------------------------------------------------------------------------------
TOOLS = [
    {'name': 'search',
     'description': 'Search for pages. With source "auto" it searches the whole web if a web-search key is set up, otherwise the '
                    'developer sites Stack Overflow, GitHub, MDN and Wikipedia. Returns titles, links and short notes; '
                    'read a result with web_fetch.',
     'inputSchema': {'type': 'object', 'required': ['query'], 'properties': {
         'query': {'type': 'string', 'description': 'What to search for. Short keyword queries work best.'},
         'source': {'type': 'string', 'enum': ['auto'] + list(SOURCES), 'description': 'Where to search (default auto).'},
         'max_results': {'type': 'integer', 'description': 'Most results to return (1-20, default 8).'}}}},
    {'name': 'fetch',
     'description': 'Download a public web page or text file and return it as plain text. Long pages come in parts: '
                    'pass the "start" value the previous call reported to read on. JavaScript is not run.',
     'inputSchema': {'type': 'object', 'required': ['url'], 'properties': {
         'url': {'type': 'string', 'description': 'The http(s) link to read.'},
         'start': {'type': 'integer', 'description': 'Character position to start from (default 0).'},
         'max_chars': {'type': 'integer', 'description': 'Most characters to return (500-60000, default 12000).'},
         'links': {'type': 'boolean', 'description': 'Keep the links in the text as [text](url). Default false.'}}}},
]


def call_tool(name, args):
    global _active
    _active = _tl.call = Call()
    if not isinstance(args, dict):
        return 'Bad arguments: the arguments must be an object.', True
    try:
        if name in ('search', 'web_search'):
            return web_search(args.get('query', ''), args.get('source', 'auto'), args.get('max_results', 8)), False
        if name in ('fetch', 'web_fetch'):
            return web_fetch(args.get('url', ''), args.get('start', 0), args.get('max_chars', DEFAULT_CHARS), args.get('links', False)), False
        return f'Unknown tool: {name!r}', True
    except Refused as e:
        return f'Refused: {e}', True
    except urllib.error.HTTPError as e:
        return f'The site answered HTTP {e.code} {e.reason}.', True
    except (urllib.error.URLError, socket.timeout, TimeoutError, OSError, http.client.HTTPException) as e:
        return f'Could not read from the site: {getattr(e, "reason", None) or e or type(e).__name__}', True
    except (ValueError, TypeError, OverflowError) as e:
        return f'Bad arguments: {e}', True
    except Exception as e:                                         # never let one page end the process
        return f'The web tool failed on this request ({type(e).__name__}: {e}).', True


def handle(msg):
    method, mid, params = msg.get('method'), msg.get('id'), msg.get('params')
    if method is None or mid is None:                              # a reply or a notification: nothing to answer
        return None
    if not isinstance(params, dict):
        params = {}
    if method == 'initialize':
        version = params.get('protocolVersion')
        result = {'protocolVersion': version if isinstance(version, str) else '2024-11-05', 'capabilities': {'tools': {}},
                  'serverInfo': {'name': 'local-web', 'version': '1.2'}}
    elif method == 'ping':
        result = {}
    elif method == 'tools/list':
        result = {'tools': TOOLS}
    elif method == 'tools/call':
        text, is_error = call_tool(params.get('name'), params.get('arguments') if 'arguments' in params else {})
        result = {'content': [{'type': 'text', 'text': text}], 'isError': is_error}
    elif method in ('resources/list', 'prompts/list'):
        result = {method.split('/')[0]: []}
    else:
        return {'jsonrpc': '2.0', 'id': mid, 'error': {'code': -32601, 'message': f'Method not found: {method}'}}
    return {'jsonrpc': '2.0', 'id': mid, 'result': result}


def handle_with_limit(msg):
    """Run one tools/call in a worker thread and answer for it if it overruns."""
    box = {}

    def work():
        try:
            box['reply'] = handle(msg)
        except Exception as e:
            box['reply'] = {'jsonrpc': '2.0', 'id': msg.get('id'), 'error': {'code': -32603, 'message': f'Internal error: {type(e).__name__}'}}

    before = _active
    worker = threading.Thread(target=work, daemon=True)
    worker.start()
    worker.join(HARD_SECONDS)
    if not worker.is_alive():
        return box.get('reply')
    if _active is not before:                                      # the call got as far as opening connections: close them
        for sock in list(_active.socks):
            for close in (lambda: sock.shutdown(socket.SHUT_RDWR), sock.close):
                try:
                    close()
                except OSError:
                    pass
    text = f'Gave up after {HARD_SECONDS} seconds: the site was too slow or sent too much. Try another source.'
    return {'jsonrpc': '2.0', 'id': msg.get('id'), 'result': {'content': [{'type': 'text', 'text': text}], 'isError': True}}


def main():
    for line in sys.stdin.buffer:
        mid = None
        try:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line.decode('utf-8'))
            except (ValueError, UnicodeDecodeError, RecursionError):
                reply = {'jsonrpc': '2.0', 'id': None, 'error': {'code': -32700, 'message': 'Parse error'}}
            else:
                if isinstance(msg, dict):
                    mid = msg.get('id')
                    is_call = msg.get('method') == 'tools/call' and mid is not None
                    reply = handle_with_limit(msg) if is_call else handle(msg)
                else:
                    reply = {'jsonrpc': '2.0', 'id': None, 'error': {'code': -32600, 'message': 'Expected one JSON object per line'}}
        except Exception as e:                                     # keep serving whatever one message did
            reply = {'jsonrpc': '2.0', 'id': mid, 'error': {'code': -32603, 'message': f'Internal error: {type(e).__name__}'}}
        if reply is not None:
            try:
                data = json.dumps(reply, ensure_ascii=False, allow_nan=False).encode('utf-8', 'replace')
            except Exception:
                data = json.dumps({'jsonrpc': '2.0', 'id': None, 'error': {'code': -32603, 'message': 'Internal error'}}).encode('ascii')
            sys.stdout.buffer.write(data + b'\n')
            sys.stdout.buffer.flush()


if __name__ == '__main__':
    main()
