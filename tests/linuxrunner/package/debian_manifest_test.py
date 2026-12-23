#!/usr/bin/env python3
"""The bundled Debian manifest is consistent and every package can be downloaded.

  debian_manifest_test.py            offline: pins, URLs and signed release agree
  debian_manifest_test.py --online   also ask the mirror, then the snapshot archive,
                                     for every package (what the installer does)
"""
import concurrent.futures, hashlib, json, pathlib, re, sys, time, urllib.error, urllib.request

bundle = pathlib.Path(__file__).resolve().parents[3] / 'app/LinuxRunner/DebianSupport.bundle'
data = (bundle / 'manifest.json').read_bytes()
manifest = json.loads(data)
assert hashlib.sha256(data).hexdigest() == (bundle / 'manifest.sha256').read_text().strip(), 'manifest.sha256 is stale'
assert hashlib.sha256((bundle / 'InRelease').read_bytes()).hexdigest() == manifest['releaseSHA256'], 'InRelease does not match'
assert manifest['repository'] == 'https://deb.debian.org/debian/'
# DebianInstaller.swift refuses anything else.
assert re.fullmatch(r'https://snapshot\.debian\.org/archive/debian/\d{8}T\d{6}Z/', manifest['snapshot']), 'bad snapshot URL'
assert manifest['downloadBytes'] == sum(int(p['Size']) for p in manifest['packages'])
print('DEBIAN_MANIFEST_PASS', manifest['version'], len(manifest['packages']), 'packages')

def available(url, size):
    for attempt in range(4):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, method='HEAD'), timeout=60) as r:
                return int(r.headers['Content-Length']) == size
        except urllib.error.HTTPError as e:
            if e.code in (403, 404, 410): return False
        except OSError: pass
        time.sleep(2 ** attempt)
    return False

def where(p):
    for source in ('repository', 'snapshot'):
        if available(manifest[source] + p['Filename'], int(p['Size'])): return source
    return 'missing'

if '--online' in sys.argv:
    with concurrent.futures.ThreadPoolExecutor(4) as pool: found = list(pool.map(where, manifest['packages']))
    missing = [p['Package'] for p, f in zip(manifest['packages'], found) if f == 'missing']
    assert not missing, f'not downloadable: {missing}'
    print('DEBIAN_DOWNLOAD_PASS mirror', found.count('repository'), 'snapshot', found.count('snapshot'))
    if 'snapshot' in found: print('NOTE: a newer point release is out; run scripts/debian/prepare-manifest.py --download')
