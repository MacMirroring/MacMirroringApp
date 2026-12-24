#!/usr/bin/env python3
"""Package the already-built, signed MacMirroring app; does not publish or build."""
from pathlib import Path
import hashlib
import html
import plistlib
import subprocess
import tempfile
import urllib.parse

root = Path(__file__).resolve().parents[1]
app = root / 'build/MacMirroringClient/Build/Products/Debug-iphoneos/MacMirroring.app'
out = root / 'dist/macmirroring-ota'
out.mkdir(exist_ok=True)
subprocess.run(['codesign', '--verify', '--deep', '--strict', str(app)], check=True)
info = plistlib.loads((app / 'Info.plist').read_bytes())
assert info['CFBundleIdentifier'] == 'com.macmirroring.app'
version, build = info['CFBundleShortVersionString'], info['CFBundleVersion']
stem = f'MacMirroring-{version}-{build}'
ipa = out / (stem + '.ipa')
if ipa.exists():
    ipa.unlink()
with tempfile.TemporaryDirectory() as tmp:
    payload = Path(tmp) / 'Payload'
    payload.mkdir()
    subprocess.run(['ditto', str(app), str(payload / 'MacMirroring.app')], check=True)
    subprocess.run(['zip', '-qry', str(ipa), 'Payload'], cwd=tmp, check=True)
base = 'https://my-mac.example.ts.net:8443/macmirroring/'
manifest = {'items': [{'assets': [{'kind': 'software-package', 'url': base + ipa.name}],
    'metadata': {'bundle-identifier': info['CFBundleIdentifier'], 'bundle-version': build,
                 'kind': 'software', 'title': 'MacMirroring'}}]}
(out / (stem + '.plist')).write_bytes(plistlib.dumps(manifest))
link = 'itms-services://?action=download-manifest&url=' + urllib.parse.quote(base + stem + '.plist', safe='')
(out / 'index.html').write_text(f'''<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
<title>MacMirroring update</title><body style="font:20px -apple-system;padding:30px;max-width:600px;margin:auto">
<h1>MacMirroring {html.escape(version)} · Build {html.escape(build)}</h1>
<p>New: dedicated encrypted audio connection with 16-bit stereo, and an ⓘ panel in the settings list showing ping, traffic, frame rates, codecs, buffering and hardware details.</p>
<p>Open in Safari with Tailscale connected. Keep the existing MacMirroring app installed to preserve pairing.</p>
<p><a href="{html.escape(link, quote=True)}">Install updated MacMirroring</a></p>
<p>After updating, check the version on the connection screen.</p></body>''')
(out / (ipa.name + '.sha256')).write_text(hashlib.sha256(ipa.read_bytes()).hexdigest() + '\n')
print(f'Prepared {ipa.name}')
