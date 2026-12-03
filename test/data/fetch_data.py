#!/usr/bin/env python3
# Downloads the data of MANIFEST.toml, never redistribute it: it may be unlicensed or hold patient
# information. Layout: <datadir>/dcm/<repo>, <datadir>/issues/{attach,ext}/<issue>. Tiers: core
# (~2.5 GB, for --full), extra, issues (local test/private only), public. Resumable; Drive needs
# `pip install gdown`, timeout per call $DRIVE_TIMEOUT (120 s)
import os
import re
import sys
import json
import fnmatch
import tarfile
import tomllib
import zipfile
import argparse
import threading
import subprocess
import collections
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
HOST_SLOTS = collections.defaultdict(lambda: threading.Semaphore(2))
LOCK = threading.Lock()


def log(msg):
    with LOCK:
        print(msg, flush=True)


def host(url):
    return urllib.parse.urlparse(url).netloc.lower()


def head_size(url):
    try:
        r = urllib.request.urlopen(urllib.request.Request(url, method='HEAD'), timeout=30)
        return int(r.headers.get('Content-Length') or -1)
    except Exception:
        return -1


def curl(url, out):
    part = out + '.part'
    ok = subprocess.run(['curl', '-sfL', '--max-time', '900', '-o', part,
                         url]).returncode == 0 and os.path.exists(part) and os.path.getsize(part) > 0
    if ok:
        with open(part, 'rb') as f:
            if f.read(256).lstrip().lower().startswith((b'<!doctype html', b'<html')):
                os.remove(part)
                return 'fail: got an HTML page (private/expired link)'
        os.replace(part, out)
        return 'ok'
    if os.path.exists(part):
        os.remove(part)
    return 'fail: download'


def osf(node, dest, budget):
    got = [0]

    def walk(url, sub):
        while url:
            j = json.load(urllib.request.urlopen(url, timeout=60))
            for it in j['data']:
                a = it['attributes']
                if a['kind'] == 'folder':
                    walk(it['relationships']['files']['links']['related']['href'],
                         os.path.join(sub, a['name']))
                elif got[0] + a['size'] <= budget and not a['name'].lower().endswith(('.pdf', '.txt', '.json', '.md')):
                    os.makedirs(os.path.join(dest, sub), exist_ok=True)
                    f = os.path.join(dest, sub, a['name'])
                    if not os.path.exists(f):
                        curl(it['links']['download'], f)
                    got[0] += a['size']
            url = j['links'].get('next')
    walk(f'https://api.osf.io/v2/nodes/{node}/files/osfstorage/', '')
    return 'ok'


def gdrive(url, dest):
    m = re.search(r'/folders/([\w-]+)', url) or re.search(r'/d/([\w-]+)|[?&]id=([\w-]+)', url)
    fid = next((g for g in m.groups() if g), None) if m else None
    if not fid:
        return 'fail: no Drive id in url'
    code = ('import sys,gdown\ni,d,fo=sys.argv[1:4]\n'
            'r=gdown.download_folder(id=i,output=d,quiet=True) if fo=="1" else '
            'gdown.download(id=i,output=d+"/",quiet=True)\n'
            'sys.exit(0 if r else 1)')
    try:
        r = subprocess.run([sys.executable, '-c', code, fid, dest,
                            '1' if '/folders/' in url else '0'],
                           timeout=int(os.environ.get('DRIVE_TIMEOUT', '120')), capture_output=True)
    except subprocess.TimeoutExpired:
        return 'fail: Drive timeout'
    if r.returncode == 0:
        return 'ok'
    err = r.stderr.decode(errors='replace')
    return 'fail: pip install gdown' if 'No module named' in err else 'fail: Drive refused (quota/permission)'


def has_files(d):
    return os.path.isdir(d) and any(f for _, _, fs in os.walk(d) for f in fs if not f.endswith('.part'))


def fetch_set(s, datadir, limit, retry_bad):
    dest = os.path.join(datadir, s['dir'])
    src = s['source']
    url = s.get('url', '')
    if src == 'manual':
        return 'manual: ' + s.get('note', url)
    if s.get('bad') and not retry_bad:
        return 'skip: known bad (' + s['bad'] + ')'
    if src == 'git':
        if os.path.isdir(os.path.join(dest, '.git')):
            return 'have'
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        r = subprocess.run(['git', 'clone', '-q', '--depth', '1', url, dest], capture_output=True)
        return 'ok' if r.returncode == 0 else 'fail: git ' + r.stderr.decode(errors='replace').strip()[:60]
    os.makedirs(dest, exist_ok=True)
    with HOST_SLOTS[host(url)]:
        if src == 'gdrive':
            if has_files(dest):
                return 'have'
            return gdrive(url, dest)
        if src == 'osf':
            if has_files(dest):
                return 'have'
            try:
                return osf(re.search(r'osf\.io/([a-z0-9]{5})', url).group(1), dest,
                           min(limit, int(s.get('max_gb', 2) * 2**30)))
            except Exception as e:
                return f'fail: osf {str(e)[:50]}'
        u = url
        if src == 'dropbox':
            u = re.sub(r'[?&]dl=0', '', u)
            u += ('&' if '?' in u else '?') + 'dl=1'
        name = s.get('file') or os.path.basename(urllib.parse.urlparse(url).path) or 'file'
        if src == 'dropbox' and '.' not in name:
            name += '.zip'
        out = os.path.join(dest, name)
        if os.path.exists(out) and os.path.getsize(out) > 0:
            return 'have'
        sz = head_size(u)
        if sz > limit:
            return f'skip: {sz >> 20} MB over the size limit'
        return curl(u, out)


def is_dicom(p):
    try:
        with open(p, 'rb') as h:
            return h.read(132)[128:132] == b'DICM'
    except OSError:
        return False


def unpack_and_count(dest):
    for dp, dn, fs in os.walk(dest):  # nothing is executed
        dn[:] = [d for d in dn if not d.endswith('.x')]
        for f in fs:
            p = os.path.join(dp, f)
            out = p + '.x'
            if os.path.exists(out) or is_dicom(p):
                continue
            try:
                if f.endswith('.zip') and zipfile.is_zipfile(p):
                    with zipfile.ZipFile(p) as z:
                        if sum(i.file_size for i in z.infolist()) < 8e9:
                            z.extractall(out)
                elif f.endswith(('.tgz', '.tar.gz', '.tar', '.tar.bz2', '.tbz2')):
                    with tarfile.open(p) as t:
                        t.extractall(out, filter='data')
            except Exception:
                pass
    n = collections.Counter()
    for dp, _, fs in os.walk(dest):
        for f in fs:
            if f.endswith('.part'):
                continue
            if is_dicom(os.path.join(dp, f)):
                n['dcm'] += 1
            elif f.endswith(('.nii', '.nii.gz', '.nii.zst')):
                n['nii'] += 1
            elif f.lower().endswith(('.par', '.rec')):
                n['parrec'] += 1
    return dict(n)


def main():
    ap = argparse.ArgumentParser(description='Download the niio test data of MANIFEST.toml')
    ap.add_argument('datadir')
    ap.add_argument('--manifest', default=os.path.join(HERE, 'MANIFEST.toml'))
    ap.add_argument('--tier', default='core')
    ap.add_argument('--only', default='')
    ap.add_argument('--max-gb', type=float, default=200)
    ap.add_argument('--jobs', type=int, default=4)
    ap.add_argument('--list', action='store_true')
    ap.add_argument('--retry-bad', action='store_true')
    a = ap.parse_args()
    sets = tomllib.load(open(a.manifest, 'rb'))['set']
    private = os.path.join(HERE, '..', 'private', 'MANIFEST.issues.toml')
    if os.path.exists(private):
        sets += tomllib.load(open(private, 'rb'))['set']
    tiers = {'core', 'extra', 'issues', 'public'} if a.tier == 'all' else set(a.tier.split(','))
    pats = [p for p in a.only.split(',') if p]
    sets = [s for s in sets if s['tier'] in tiers and (not pats or any(fnmatch.fnmatch(s['id'], p) for p in pats))]
    if a.list:
        for s in sets:
            print(f"{s['id']:28} {s['tier']:7} {s['source']:8} "
                  f"{'BAD ' if s.get('bad') else ''}{s['url'][:70] if s.get('url') else ''}  "
                  f"{' '.join(s.get('tags', []))}")
        print(len(sets), 'sets')
        return
    limit = int(a.max_gb * 2**30)
    res = {}

    def work(s):
        r = fetch_set(s, a.datadir, limit, a.retry_bad)
        info = ''
        if r in ('ok', 'have') and s['source'] != 'git':
            c = unpack_and_count(os.path.join(a.datadir, s['dir']))
            info = ' ' + ' '.join(f'{k}={v}' for k, v in c.items())
        log(f"{s['id']:28} {r[:70]}{info}")
        res[s['id']] = r

    with ThreadPoolExecutor(a.jobs) as ex:
        list(ex.map(work, sets))
    c = collections.Counter(r.split(':')[0].split(' ')[0] for r in res.values())
    print('\nsummary:', dict(c))
    for k, r in res.items():
        if r.startswith(('fail', 'manual')):
            print('  ', k, r)


if __name__ == '__main__':
    main()
