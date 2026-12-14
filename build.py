from pathlib import Path
import hashlib, zipfile, shutil
base=Path(__file__).resolve().parent
src=base/'module'
out=base/'dist'
out.mkdir(exist_ok=True)
version=next(line.split('=')[1] for line in (src/'module.prop').read_text().splitlines() if line.startswith('version='))
target=out/f'ProcessGreat_{version}.zip'
with zipfile.ZipFile(target,'w',zipfile.ZIP_DEFLATED,compresslevel=9) as z:
    for f in sorted(src.rglob('*')):
        if f.is_file() and not f.name.startswith('.'):
            z.write(f,f.relative_to(src))
with zipfile.ZipFile(target) as z:
    assert not z.testzip()
    assert all('demoFiles' not in z.read(name).decode() for name in z.namelist() if name.endswith('.html'))
    for f in ('module.prop','customize.sh','service.sh','post-fs-data.sh','webroot/index.html','webroot/frequency.html'):
        assert f in z.namelist()
(out/'SHA256SUMS').write_text(''.join(hashlib.sha256(f.read_bytes()).hexdigest()+'  '+f.name+'\n' for f in sorted(out.glob('*.zip'))))
preview=base/'preview'
preview.mkdir(exist_ok=True)
for page in (src/'webroot').glob('*.html'):
    s=page.read_text().replace('</head>', '<script>'+(base/'tests/demo.js').read_text()+'</script></head>')
    s=s.replace('v1.0 预览','离线演示').replace('typeof ksu !== \'undefined\' ? `ksu://icon/${pkg}` : null','null')
    s=s.replace('<body class=', '<body data-preview="true" class=')
    (preview/page.name).write_text(s)
for asset in ('interface.js','processgreat.css'):
    shutil.copy(src/'webroot'/asset,preview)
print(target)
