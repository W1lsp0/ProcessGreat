"""模拟模块安装，硬件路径、模块路径及原生程序均在临时目录中替换。"""
from pathlib import Path
from tempfile import TemporaryDirectory
import json,shutil,subprocess
root=Path(__file__).resolve().parents[1]
with TemporaryDirectory() as sandbox:
    t=Path(sandbox)
    m=t/'stage'
    shutil.copytree(root/'module',m)
    for f in m.rglob('*.sh'):
        f.write_text(f.read_text().replace('/data/adb/modules',sandbox+'/modules').replace('/sys/',sandbox+'/sys/'))
    (m/'bin/arm64-v8a/AppOpt').write_text('#!/bin/sh\nexit 0\n')
    base=t/'sys/devices/system/cpu'
    base.mkdir(parents=True)
    (base/'present').write_text('0-7\n')
    for i in range(8):
        freq=3628800 if i<6 else 4608000
        path=base/f'cpu{i}/cpufreq'
        path.mkdir(parents=True)
        (path/'cpuinfo_max_freq').write_text(f'{freq}\n')
        (path/'cpuinfo_min_freq').write_text('384000\n')
        (path/'scaling_available_frequencies').write_text(f'384000 2361600 2668800 {freq}\n')
    gpu=t/'sys/class/kgsl/kgsl-3d0'
    gpu.mkdir(parents=True)
    (gpu/'max_gpuclk').touch()
    (gpu/'gpu_available_frequencies').write_text('500000000 578000000 726000000\n')
    a=t/'modules/AppOpt'
    j=t/'modules/snapdragon_full_arch'
    a.mkdir(parents=True)
    j.mkdir()
    (a/'applist.conf').write_text('com.example.reader=0-2\n')
    (a/'AppOpt.json').write_text('{"config_file":"/data/adb/modules/AppOpt/applist.conf","mode":2}')
    (a/'apptype.json').write_text('{"com.example.reader":"app"}')
    (j/'module.conf').write_text('CLUSTER_COUNT=2\nCLUSTER_0_CORES="0 1 2 3 4 5"\nCLUSTER_1_CORES="6 7"\nCLUSTER_0_MAX=2361600\nCLUSTER_1_MAX=2668800\nGPU_MAX=500000000\n')
    (j/'game_list.conf').write_text('com.example.game\n')
    (j/'game_custom.conf').write_text('com.example.reader 2361600 0 0 0 0\n')
    subprocess.run(['busybox','sh','-c','''
MODPATH=$PWD/stage
TMPDIR=$PWD
ARCH=arm64
MAGISK_VER_CODE=27000
abort(){ echo "$*" >&2; exit 1; }
set_perm_recursive(){ :; }
set_perm(){ chmod "$4" "$1" || exit 1; }
chcon(){ :; }
ui_print(){ :; }
grep_prop(){ :; }
. "$MODPATH/customize.sh"
'''],cwd=t,check=True,timeout=15)
    for f in m.rglob('*.sh'):
        subprocess.run(['busybox','sh','-n',f],check=True)
    for old in (a,j):
        for f in old.iterdir():
            if f.name not in ('AppOpt.json','module.conf'):
                assert f.read_bytes()==(m/f.name).read_bytes()
    assert 'GPU_MAX=500000000' in (m/'module.conf').read_text()
    cfg=json.loads((m/'AppOpt.json').read_text())
    assert cfg['config_file'].endswith('/ProcessGreat/applist.conf') and cfg['mode']==2
    for name in ('service.sh','frequency.sh','post-fs-data.sh','AppOpt','AppOpt-pce'):
        assert (m/name).stat().st_mode & 0o111
    print('Merged install, migration and generated scripts OK')
