// 本地预览用内存和会话存储模拟读写，绝不执行 shell 命令。
const samples = {
    "com.google.android.gms":"Google Play 服务",
    "com.google.ar.core":"Google Play Services for AR",
    "gr.nikolasspyr.integritycheck":"Play Integrity API Checker",
    "com.example.game":"示例游戏",
    "com.miui.home":"系统桌面",
    "com.example.reader":"阅读",
    "com.example.music":"音乐"
};
const demoFiles = {
    'applist.conf':Object.keys(samples).slice(0,4).map((p,i)=>i===3?p+'{UnityMain}=6-7\n'+p+'=0-5':p+'{Thread*}=3-5\n'+p+'=0-2').join('\n')+'\n',
    'game_list.conf':'com.example.game #示例游戏',
    'module.conf':`CLUSTER_COUNT=2
CLUSTER_0_CORES="0 1 2 3 4 5"
CLUSTER_0_MAX=2361600
CLUSTER_0_MIN=0
CLUSTER_1_CORES="6 7"
CLUSTER_1_MAX=2668800
CLUSTER_1_MIN=0
SCHED_PROFILE=balance
SCHED_AVAILABLE=1
SCHED_ZERO_BASE=1
SCHED_TYPE=walt
SCHED_TRACK=WALT
SCHED_PARAM_MODE=dual
CLUSTER_0_SCHED_PATH=/sys/devices/system/cpu/cpufreq/policy0/walt
CLUSTER_1_SCHED_PATH=/sys/devices/system/cpu/cpufreq/policy6/walt
GPU_MAX=500000000
TIER_GAME_MODE=balance`,
    'hardware_freqs.conf':`CLUSTER_0_AVAIL_FREQS="3628800 3398400 2899200 2361600 1900800 1440000 998400 384000"
CLUSTER_1_AVAIL_FREQS="4608000 4070400 3398400 2668800 2227200 1747200 1267200 768000"
GPU_AVAIL_FREQS="1200000000 902000000 726000000 578000000 500000000 222000000"`,
    'current_state':'normal'
};
window.ksu={getPackagesInfo:pkgs=>JSON.stringify(JSON.parse(pkgs).map(pkg=>({packageName:pkg,appLabel:samples[pkg]})))};
const demoRead = k => sessionStorage.getItem('pg.'+k) ?? demoFiles[k] ?? '';
window.kernelsu={exec: async cmd=>{
    let stdout='';
    if (cmd.includes("sed 's/^/A:/'")) stdout=Object.keys(samples).map(p=>'A:package:'+p).concat(['S:package:com.miui.home']).join('\n');
    else if (cmd.startsWith('pm list packages')) stdout=(cmd.includes(' -s')?['com.miui.home']:Object.keys(samples)).join('\n');
    else if(cmd.startsWith('cat /sys/devices/system/cpu/present')) stdout='0-7';
    else if(cmd.startsWith('cat ')) stdout=demoRead(cmd.split(' ')[1].replaceAll("'","").split('/').pop());
    else if(cmd.startsWith('pgrep ')) stdout='1001';
    else if(cmd.startsWith('test -f ')) stdout='ok';
    else if(cmd.startsWith("printf '%s' ") && cmd.includes(' >> ')) {
        const [_,data,k]=cmd.match(/^printf '%s' '([\s\S]*)' >> '.*\/([^/]+)'$/);
        sessionStorage.setItem('pg.'+k,demoRead(k)+data.replaceAll("'\\''","'"));
    } else if (cmd.startsWith('chmod 644 ') && cmd.includes(' && mv -f ')) {
        const [,tmp,dest]=cmd.match(/mv -f '.*?\/([^/]+)' '.*?\/([^/]+)'$/);
        sessionStorage.setItem('pg.'+dest,demoRead(tmp));
        sessionStorage.removeItem('pg.'+tmp);
    }
    return {stdout,errno:0};
}};
