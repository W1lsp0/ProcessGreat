#!/system/bin/sh
SKIPUNZIP=0
ASH_STANDALONE=1
REPLACE=""
MODULE_NAME="ProcessGreat 动态限频"
MODULE_VERSION="v1.0.0-preview.2"

# v14.1：默认最低/最高频率（刷入即生效）
# 小核最低 384000Hz(384MHz) / 大核最低 768000Hz(768MHz)；最高 小核 2362MHz / 大核 2669MHz；GPU 最高 726MHz
DEFAULT_CLUSTER_0_MIN=384000
DEFAULT_CLUSTER_1_MIN=768000
DEFAULT_CLUSTER_2_MIN=768000
DEFAULT_CLUSTER_3_MIN=
DEFAULT_CLUSTER_0_MAX=2362000
DEFAULT_CLUSTER_1_MAX=2669000
DEFAULT_CLUSTER_2_MAX=3200000
DEFAULT_CLUSTER_3_MAX=
DEFAULT_GPU_MAX=726000000
DEFAULT_GPU_PWR_LEVEL=0

# ==================== 调度参数档位（schedutil / walt rate_limit_us）====================
# 两套档位策略（由 detect_sched 自动判定 SCHED_ZERO_BASE）：
#   SCHED_ZERO_BASE=0：各集群原厂 up/down 均 > 0 -> 以原厂值为 100% 基准按百分比换算（250/50、100/100、50/200）
#   SCHED_ZERO_BASE=1：任一集群原厂 up/down 同时为 0（不限速）-> 改用绝对值档位（省电 3000/500、均衡 0/0、性能 0/3000）
# 注意：0 是合法写入值（= 不限速），任何环节都不得用数值大小判断把它当作无效值吞掉。
SCHED_FIXED_KEYS="power_save balance performance"
SCHED_ZERO_BASE=0
SCHED_UP_FALLBACK=1000
SCHED_DOWN_FALLBACK=2000
SCHED_UP_MIN=100
SCHED_UP_MAX=50000
SCHED_DOWN_MIN=200
SCHED_DOWN_MAX=100000
# ZERO_BASE=1 时的绝对值档位（up us / down us）
SCHED_ZERO_PS_UP=3000
SCHED_ZERO_PS_DOWN=500
SCHED_ZERO_BAL_UP=0
SCHED_ZERO_BAL_DOWN=0
SCHED_ZERO_PERF_UP=0
SCHED_ZERO_PERF_DOWN=3000
SCHED_ZERO_UP_MAX=50000
SCHED_ZERO_DOWN_MAX=100000

sched_pct_of() {
    case "$1" in
        power_save) echo "250 50" ;;
        balance) echo "100 100" ;;
        performance) echo "50 200" ;;
        *) echo "100 100" ;;
    esac
}

# ZERO_BASE=1 时某档位的绝对值（0 = 不限速，原样下发）
sched_zero_abs() {
    case "$1:$2" in
        power_save:up) echo "$SCHED_ZERO_PS_UP" ;;
        power_save:down) echo "$SCHED_ZERO_PS_DOWN" ;;
        balance:up) echo "$SCHED_ZERO_BAL_UP" ;;
        balance:down) echo "$SCHED_ZERO_BAL_DOWN" ;;
        performance:up) echo "$SCHED_ZERO_PERF_UP" ;;
        performance:down) echo "$SCHED_ZERO_PERF_DOWN" ;;
        *) echo "0" ;;
    esac
}

# 绝对值钳制（0 原样保留，不被吞掉）
sched_clamp_abs() {
    local skind="$1"
    local sv="$2"
    case "$sv" in ''|*[!0-9]*) sv=0 ;; esac
    if [ "$skind" = "up" ]; then
        [ "$sv" -gt $SCHED_ZERO_UP_MAX ] && sv=$SCHED_ZERO_UP_MAX
    else
        [ "$sv" -gt $SCHED_ZERO_DOWN_MAX ] && sv=$SCHED_ZERO_DOWN_MAX
    fi
    echo "$sv"
}

# ZERO_BASE=0：以各集群原厂值为基准的百分比换算（保留 v14.1 逻辑）
sched_calc() {
    local orig="$1"
    local pct="$2"
    local kind="$3"
    local base="$orig"
    case "$orig" in ''|*[!0-9]*) base=0 ;; esac
    if [ "$base" -le 0 ]; then
        if [ "$kind" = "up" ]; then
            base=$SCHED_UP_FALLBACK
        else
            base=$SCHED_DOWN_FALLBACK
        fi
    fi
    local v=$(( (base * pct + 50) / 100 ))
    if [ "$kind" = "up" ]; then
        [ $v -lt $SCHED_UP_MIN ] && v=$SCHED_UP_MIN
        [ $v -gt $SCHED_UP_MAX ] && v=$SCHED_UP_MAX
    else
        [ $v -lt $SCHED_DOWN_MIN ] && v=$SCHED_DOWN_MIN
        [ $v -gt $SCHED_DOWN_MAX ] && v=$SCHED_DOWN_MAX
    fi
    echo "$v"
}

# 统一取值入口：按当前模式返回「某档位 / 某集群 / 某方向」的目标值
sched_value_of() {
    local pkey="$1"
    local pi="$2"
    local kind="$3"
    if [ "$SCHED_ZERO_BASE" = "1" ]; then
        sched_zero_abs "$pkey" "$kind"
        return 0
    fi
    local orig=""
    if [ "$kind" = "up" ]; then
        eval "orig=\$CLUSTER_${pi}_UP_ORIG"
    else
        eval "orig=\$CLUSTER_${pi}_DOWN_ORIG"
    fi
    local pcts=$(sched_pct_of "$pkey")
    local pct=${pcts%% *}
    if [ "$kind" = "down" ]; then
        pct=${pcts##* }
    fi
    sched_calc "$orig" "$pct" "$kind"
}

# 目录是否可调：内部存在任一 rate_limit 节点
sched_dir_ok() {
    [ -d "$1" ] || return 1
    [ -f "$1/up_rate_limit_us" ] && return 0
    [ -f "$1/down_rate_limit_us" ] && return 0
    [ -f "$1/rate_limit_us" ] && return 0
    return 1
}

detect_sched() {
    SCHED_AVAILABLE=0
    SCHED_TYPE="unknown"
    SCHED_PARAM_MODE="none"
    SCHED_TRACK="PELT"
    SCHED_ZERO_BASE=0
    local gov=""
    gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)
    [ -z "$gov" ] && gov=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>/dev/null)
    [ -z "$gov" ] && gov="unknown"
    SCHED_TYPE="$gov"
    if [ -d /proc/sys/walt ] || [ -d /sys/kernel/walt ]; then
        SCHED_TRACK="WALT"
    else
        SCHED_TRACK="PELT"
    fi
    local gov_lc=$(echo "$gov" | tr 'A-Z' 'a-z' | tr -d ' \t\r\n')
    local i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "scores=\$CLUSTER_${i}_CORES"
        [ -z "$scores" ] && scores="$i"
        local fc=$(echo "$scores" | awk '{print $1}')
        [ -z "$fc" ] && fc="$i"
        # 先按 related_cpus / affected_cpus 反查本集群归属的 policy 目录：
        # 部分机型 policy 编号与集群首核心编号不一致（如集群核心 4-7 但节点在 policy6），
        # 必须先定位真实 policy 目录，否则 /walt 节点会探测不到
        local pdir=""
        for pd in /sys/devices/system/cpu/cpufreq/policy*; do
            [ -d "$pd" ] || continue
            local rcpus=$(cat "$pd/related_cpus" 2>/dev/null)
            [ -z "$rcpus" ] && rcpus=$(cat "$pd/affected_cpus" 2>/dev/null)
            [ -z "$rcpus" ] && continue
            local mc=0
            for cc in $scores; do
                case " $rcpus " in
                    *" $cc "*) mc=1; break ;;
                esac
            done
            if [ $mc -eq 1 ]; then
                pdir="$pd"
                break
            fi
        done
        # 候选路径（按序取第一个可用目录）：walt 优先，其次 schedutil；policy 优先，其次 cpu/cpufreq，最后全局共享
        local c0a=""
        local c0b=""
        [ -n "$pdir" ] && c0a="$pdir/walt"
        [ -n "$pdir" ] && c0b="$pdir/schedutil"
        local c1="/sys/devices/system/cpu/cpufreq/policy$fc/walt"
        local c2="/sys/devices/system/cpu/cpufreq/policy$fc/schedutil"
        local c3="/sys/devices/system/cpu/cpu$fc/cpufreq/walt"
        local c4="/sys/devices/system/cpu/cpu$fc/cpufreq/schedutil"
        local c5="/sys/devices/system/cpu/cpufreq/walt"
        local c6="/sys/devices/system/cpu/cpufreq/schedutil"
        local found=""
        for cand in "$c0a" "$c0b" "$c1" "$c2" "$c3" "$c4" "$c5" "$c6"; do
            if sched_dir_ok "$cand"; then
                found="$cand"
                break
            fi
        done
        eval "CLUSTER_${i}_SCHED_PATH=\"$found\""
        i=$((i+1))
    done
    local probe=""
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "sp=\$CLUSTER_${i}_SCHED_PATH"
        if [ -n "$sp" ]; then
            probe="$sp"
            break
        fi
        i=$((i+1))
    done
    if [ -n "$probe" ]; then
        if [ -f "$probe/up_rate_limit_us" ] && [ -f "$probe/down_rate_limit_us" ]; then
            SCHED_PARAM_MODE="dual"
        elif [ -f "$probe/rate_limit_us" ]; then
            SCHED_PARAM_MODE="single"
        else
            SCHED_PARAM_MODE="none"
        fi
    fi
    i=0
    local any_zero=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "snode=\$CLUSTER_${i}_SCHED_PATH"
        local sup=""
        local sdown=""
        if [ -n "$snode" ]; then
            case "$SCHED_PARAM_MODE" in
                dual)
                    sup=$(cat "$snode/up_rate_limit_us" 2>/dev/null)
                    sdown=$(cat "$snode/down_rate_limit_us" 2>/dev/null)
                    ;;
                single)
                    sup=$(cat "$snode/rate_limit_us" 2>/dev/null)
                    sdown="$sup"
                    ;;
            esac
        fi
        # 仅把「非数字 / 空」视为无效；0 是合法值（= 不限速），必须原样保留
        case "$sup" in ''|*[!0-9]*) sup=0 ;; esac
        case "$sdown" in ''|*[!0-9]*) sdown=0 ;; esac
        local czero=0
        if [ "$sup" -eq 0 ] && [ "$sdown" -eq 0 ]; then
            czero=1
            any_zero=1
        fi
        eval "CLUSTER_${i}_UP_ORIG=$sup"
        eval "CLUSTER_${i}_DOWN_ORIG=$sdown"
        eval "CLUSTER_${i}_UP_BAK=$czero"
        eval "CLUSTER_${i}_DOWN_BAK=$czero"
        i=$((i+1))
    done
    # 任一集群原厂 up/down 同时为 0（或探测不到有效数值）-> 全机改走绝对值档位，并不再设置兜底标记
    if [ $any_zero -eq 1 ]; then
        SCHED_ZERO_BASE=1
        i=0
        while [ $i -lt $CLUSTER_COUNT ]; do
            eval "CLUSTER_${i}_UP_BAK=0"
            eval "CLUSTER_${i}_DOWN_BAK=0"
            i=$((i+1))
        done
    fi
    case "$gov_lc" in
        schedutil|walt)
            [ "$SCHED_PARAM_MODE" != "none" ] && SCHED_AVAILABLE=1
            ;;
    esac
    return 0
}

generate_sched_profiles() {
    : > "$MODPATH/sched_profiles.conf"
    echo "# 调度参数档位（单位 us）" >> "$MODPATH/sched_profiles.conf"
    echo "# 模式：ZERO_BASE=$SCHED_ZERO_BASE  governor=$SCHED_TYPE" >> "$MODPATH/sched_profiles.conf"
    local base_line="# 原厂基准："
    local bi=0
    local bfirst=1
    while [ $bi -lt $CLUSTER_COUNT ]; do
        eval "buo=\$CLUSTER_${bi}_UP_ORIG"
        eval "bdo=\$CLUSTER_${bi}_DOWN_ORIG"
        if [ $bfirst -eq 0 ]; then
            base_line="$base_line | "
        fi
        base_line="${base_line}c${bi} up=${buo} down=${bdo}"
        bfirst=0
        bi=$((bi+1))
    done
    echo "$base_line" >> "$MODPATH/sched_profiles.conf"
    local pi=0
    while [ $pi -lt $CLUSTER_COUNT ]; do
        for pkey in $SCHED_FIXED_KEYS; do
            puv=$(sched_value_of "$pkey" "$pi" "up")
            pdv=$(sched_value_of "$pkey" "$pi" "down")
            echo "${pkey}_c${pi}_up=$puv" >> "$MODPATH/sched_profiles.conf"
            echo "${pkey}_c${pi}_down=$pdv" >> "$MODPATH/sched_profiles.conf"
        done
        pi=$((pi+1))
    done
    chmod 644 "$MODPATH/sched_profiles.conf" 2>/dev/null
}

GAME_PKG_LIST="
com.tencent.tmgp.sgame                # 王者荣耀
com.tencent.jkchess                   # 金铲铲
com.tencent.tmgp.pubgmhd              # 和平精英
com.miHoYo.Yuanshen                   # 原神
com.miHoYo.hkrpg                       # 崩坏：星穹铁道
com.netease.l22                        # 阴阳师
com.tencent.tmgp.cod                   # CODM
com.tencent.lolm                       # LOL手游
com.ChillyRoom.DungeonShooter          # 元气骑士
com.Sunborn.SnqxExilium                # 少女前线
com.baiyang.eet                        # 猫和老鼠
com.blizzard.wtcg.hearthstone          # 炉石传说
com.gameabc.sgspad                     # 世界online
com.hero.sm.bz                          # 暴走英雄坛
com.hypergryph.arknights                # 明日方舟
com.kurogame.mingchao                   # 鸣潮
com.levelinfinite.sgameGlobal.midaspay # 传说对决
com.lilithgames.hgame.cn                # 万国觉醒
com.miHoYo.Nap                          # 绝区零
com.neowizgames.game.browndust2          # 棕色尘埃2
com.netease.dwrg.nearme.gamecenter       # 猫和老鼠（官方）
com.netease.l22.nearme.gamecenter        # 阴阳师（官方）
com.netease.moba                          # 决战！平安京
com.netease.onmyoji.vivo                  # 阴阳师（vivo）
com.netease.party                          # 猫和老鼠（网易）
com.netease.sky                            # 光·遇
com.pi.czrxdfirst                          # 穿越火线
com.qqgame.hlddz                           # 欢乐斗地主
com.rekoo.pubgm                            # 绝地求生
com.soulgamechst.majsoul                   # 雀魂
com.tencent.KiHan                          # 穿越火线
com.tencent.fiftyone.yc                     # 五十一区
com.tencent.ig                              # 和平精英（国际）
com.tencent.letsgo                          # 一起来捉妖
com.tencent.mf.uam                          # 使命召唤手游
com.tencent.nfsonline                        # 穿越火线
com.tencent.nikke                            # 妮姬
com.tencent.tmgp.NBA                         # NBA2K
com.tencent.tmgp.WePop                       # 天天爱消除
com.tencent.tmgp.cf                          # 穿越火线
com.tencent.tmgp.codev                       # 代号：生机
com.tencent.tmgp.dfm                         # 火影忍者
com.tencent.tmgp.dnf                         # DNF
com.tencent.tmgp.speedmobile                  # QQ飞车
com.tencent.tmgp.supercell.brawlstars        # 荒野乱斗
com.tencent.tmgp.supercell.clashroyale       # 皇室战争
com.tungsten.fcl                              # FCL启动器
com.yingxiong.heroo.nearme.gamecenter         # 英雄联盟手游
com.ztgame.bob                                 # 战舰猎手
com.ztgame.yyzy                                # 战舰世界
com.happyelements.AndroidAnimal               #开心消消乐
"

write_install_log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $1" >> $MODPATH/运行日志.log
}

write_freq_with_verify() {
    local node_path="$1"
    local target_value="$2"
    local max_retry=3
    local retry_count=0
    local write_success=0
    [ ! -f "$node_path" ] && return 1
    chmod 644 "$node_path" 2>/dev/null
    while [ $retry_count -lt $max_retry ]; do
        echo "$target_value" > "$node_path" 2>/dev/null
        local current_value=$(cat "$node_path" 2>/dev/null)
        if [ "$current_value" = "$target_value" ]; then
            write_success=1
            break
        fi
        retry_count=$((retry_count+1))
        sleep 0.1
    done
    [ $write_success -eq 1 ] && chmod 644 "$node_path" 2>/dev/null
    return $((1-write_success))
}

# 兼容仅提供 policyN/cpufreq 的内核。related_cpus / affected_cpus
# 可能使用单核心或核心区间，统一解析后返回实际策略目录。
cpu_policy_path() {
    local core="$1" p list token lo hi
    local direct="/sys/devices/system/cpu/cpu$core/cpufreq"
    [ -d "$direct" ] && { echo "$direct"; return 0; }
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -d "$p" ] || continue
        for list in "$p/related_cpus" "$p/affected_cpus"; do
            [ -r "$list" ] || continue
            for token in $(cat "$list" 2>/dev/null); do
                case "$token" in
                    *-*)
                        lo=${token%-*}; hi=${token#*-}
                        case "$lo:$hi" in *[!0-9:]*|'') continue ;; esac
                        [ "$core" -ge "$lo" ] 2>/dev/null && [ "$core" -le "$hi" ] 2>/dev/null && { echo "$p"; return 0; }
                        ;;
                    "$core") echo "$p"; return 0 ;;
                esac
            done
        done
    done
    echo "$direct"
}

detect_cpu_clusters() {
    unset CORE_FREQ_LIST
    CORE_FREQ_LIST=""
    for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
        [ -f "$cpu/online" ] && echo 1 > "$cpu/online" 2>/dev/null
    done
    sleep 0.2
    for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
        cpu_num=$(basename "$cpu" | sed 's/cpu//')
        if [ -d "$cpu/cpufreq" ]; then
            max_freq=$(cat "$cpu/cpufreq/cpuinfo_max_freq" 2>/dev/null)
        else
            policy_path="/sys/devices/system/cpu/cpufreq/policy$cpu_num"
            if [ -d "$policy_path" ]; then
                max_freq=$(cat "$policy_path/cpuinfo_max_freq" 2>/dev/null)
            else
                continue
            fi
        fi
        [ -z "$max_freq" ] && continue
        CORE_FREQ_LIST="$CORE_FREQ_LIST $max_freq:$cpu_num"
    done
    SORTED_FREQS=$(echo "$CORE_FREQ_LIST" | tr ' ' '\n' | cut -d ':' -f1 | sort -n -u | tr '\n' ' ')
    CLUSTER_COUNT=0
    for freq in $SORTED_FREQS; do
        CLUSTER_COUNT=$((CLUSTER_COUNT+1))
    done
    CLUSTER_INDEX=0
    for freq in $SORTED_FREQS; do
        CORES=$(echo "$CORE_FREQ_LIST" | tr ' ' '\n' | grep "^$freq:" | cut -d ':' -f2 | tr '\n' ' ' | xargs)
        eval "CLUSTER_${CLUSTER_INDEX}_CORES=\"$CORES\""
        eval "CLUSTER_${CLUSTER_INDEX}_MAX_FREQ=$freq"
        CLUSTER_INDEX=$((CLUSTER_INDEX+1))
    done
    write_install_log "自动检测到CPU集群数量：$CLUSTER_COUNT 个"
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "cores=\$CLUSTER_${i}_CORES"
        eval "max=\$CLUSTER_${i}_MAX_FREQ"
        write_install_log "集群$i：核心$cores | 原生最大$max Hz"
        i=$((i+1))
    done
}

detect_gpu_path() {
    local gpu_paths="
    /sys/class/kgsl/kgsl-3d0
    /sys/class/kgsl/kgsl
    /sys/devices/platform/gpu
    /sys/devices/platform/13000000.mali
    /sys/devices/platform/soc/13000000.mali
    /sys/devices/platform/soc/*/gpu
    /sys/kernel/gpu
    /sys/class/misc/mali0/device
    /sys/devices/platform/11800000.mali
    /sys/devices/platform/12c00000.mali
    /sys/class/devfreq/3d00000.gpu
    /sys/class/devfreq/13000000.mali
    /sys/class/devfreq/gpu
    /sys/class/devfreq/3d0000.gpu
    "
    for path in $gpu_paths; do
        for expanded in $(ls -d $path 2>/dev/null); do
            if [ -d "$expanded" ]; then
                if [ -f "$expanded/max_gpuclk" ] || [ -f "$expanded/max_freq" ] || [ -f "$expanded/gpu_max_freq" ] || [ -f "$expanded/clock" ] || [ -f "$expanded/cur_freq" ]; then
                    echo "$expanded"
                    return
                fi
                if [[ "$expanded" == *"/devfreq/"* ]] && [ -f "$expanded/scaling_max_freq" ]; then
                    echo "$expanded"
                    return
                fi
            fi
        done
    done
    echo "/sys/class/kgsl/kgsl-3d0"
}

# ===== 默认最高频率对齐到该集群可用频率表 =====
# 取「不超过目标值的最大可用频率」；读不到可用列表时按原生最大值回退
align_freq_to_avail() {
    local cores="$1"
    local target="$2"
    local first_core=$(echo "$cores" | tr ',' ' ' | awk '{print $1}')
    [ -z "$first_core" ] && { echo "$target"; return; }
    local avail=""
    local cpu_path=$(cpu_policy_path "$first_core")
    avail=$(cat "$cpu_path/scaling_available_frequencies" 2>/dev/null)
    [ -z "$avail" ] && { echo "$target"; return; }
    local best=0
    for f in $avail; do
        case "$f" in ''|*[!0-9]*) continue ;; esac
        if [ "$f" -le "$target" ] && [ "$f" -gt "$best" ]; then best=$f; fi
    done
    if [ "$best" -eq 0 ]; then echo "$target"; else echo "$best"; fi
}

generate_config() {
    > "$MODPATH/运行日志.log"
    write_install_log "==================== 模块安装/更新启动 ===================="
    write_install_log "模块版本：$MODULE_VERSION"
    write_install_log "安装时间：$(date '+%Y-%m-%d %H:%M:%S')"
    ui_print "✅ 自动检测CPU架构与集群..."
    detect_cpu_clusters
    [ $CLUSTER_COUNT -eq 0 ] && { ui_print "❌ 未检测到有效CPU核心，安装失败"; abort; }
    # 升级时保留列表。频率参数只在集群布局一致时迁移。
    local previous="$PG_FREQ"
    local same_layout=1
    if [ -s "$previous/module.conf" ] && [ "$previous" != "$MODPATH" ]; then
        grep -qx "CLUSTER_COUNT=$CLUSTER_COUNT" "$previous/module.conf" || same_layout=0
        i=0
        while [ "$i" -lt "$CLUSTER_COUNT" ]; do
            eval "cores=\$CLUSTER_${i}_CORES"
            grep -Fxq "CLUSTER_${i}_CORES=\"$cores\"" "$previous/module.conf" || same_layout=0
            i=$((i+1))
        done
        if [ "$same_layout" = 1 ]; then
            cp "$previous/module.conf" "$MODPATH/module.conf" || abort "! 旧配置读取失败"
        fi
    fi
    OLD_CONFIG_EXIST=0
    if [ -s "$MODPATH/module.conf" ]; then
        OLD_CONFIG_EXIST=1
        write_install_log "检测到历史配置，保留用户手动修改的频率参数"
        OLD_GPU_MAX=$(grep "^GPU_MAX=" "$MODPATH/module.conf" | awk -F '=' '{print $2}')
        # 自定义调度档改为 per-cluster 键；旧全局键仅作为升级回退来源
        OLD_SCHED_CUSTOM_UP=$(grep "^SCHED_CUSTOM_UP=" "$MODPATH/module.conf" | awk -F '=' '{print $2}')
        OLD_SCHED_CUSTOM_DOWN=$(grep "^SCHED_CUSTOM_DOWN=" "$MODPATH/module.conf" | awk -F '=' '{print $2}')
        # v14.1：保留用户对「提频速率软化」的历史设置
        OLD_RATE_EN=$(grep "^SUPPRESS_RATE_EN=" "$MODPATH/module.conf" | awk -F '=' '{print $2}')
        OLD_RATE_UP=$(grep "^SUPPRESS_UP_RATE=" "$MODPATH/module.conf" | awk -F '=' '{print $2}')
        OLD_RATE_DN=$(grep "^SUPPRESS_DOWN_RATE=" "$MODPATH/module.conf" | awk -F '=' '{print $2}')
    fi
    case "$OLD_SCHED_CUSTOM_UP" in ''|*[!0-9]*) OLD_SCHED_CUSTOM_UP=0 ;; esac
    case "$OLD_SCHED_CUSTOM_DOWN" in ''|*[!0-9]*) OLD_SCHED_CUSTOM_DOWN=0 ;; esac
    # v14.1：提频速率软化默认值（首次安装 up=1000us / down=500us，参考若晴 v4.2）
    case "$OLD_RATE_EN" in 0|1) FINAL_RATE_EN="$OLD_RATE_EN" ;; *) FINAL_RATE_EN=1 ;; esac
    case "$OLD_RATE_UP" in ''|*[!0-9]*) FINAL_RATE_UP=1000 ;; *) FINAL_RATE_UP="$OLD_RATE_UP" ;; esac
    case "$OLD_RATE_DN" in ''|*[!0-9]*) FINAL_RATE_DN=500 ;; *) FINAL_RATE_DN="$OLD_RATE_DN" ;; esac
    [ "$FINAL_RATE_UP" -gt 50000 ] && FINAL_RATE_UP=50000
    [ "$FINAL_RATE_DN" -gt 100000 ] && FINAL_RATE_DN=100000
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        if [ $OLD_CONFIG_EXIST -eq 1 ]; then
            OLD_VAL=$(grep "^CLUSTER_${i}_MAX=" "$MODPATH/module.conf" | awk -F '=' '{print $2}')
        else
            OLD_VAL=""
        fi
        eval "DEFAULT_MAX=\$DEFAULT_CLUSTER_${i}_MAX"
        eval "NATIVE_MAX=\$CLUSTER_${i}_MAX_FREQ"
        eval "cores=\$CLUSTER_${i}_CORES"
        FINAL_MAX=${OLD_VAL:-${DEFAULT_MAX:-$((NATIVE_MAX * 8 / 10))}}
        if [ $FINAL_MAX -gt $NATIVE_MAX ]; then FINAL_MAX=$NATIVE_MAX; fi
        # 对齐到本集群可用频率表，避免默认值写入非法档位
        FINAL_MAX=$(align_freq_to_avail "$cores" "$FINAL_MAX")
        eval "FINAL_CLUSTER_${i}_MAX=$FINAL_MAX"
        # v14.1：最低频率默认值——优先读本集群原生最低频率，读不到用内置默认；不得高于本集群最高
        eval "DEFAULT_MIN=\$DEFAULT_CLUSTER_${i}_MIN"
        FIRST_CORE=$(echo "$cores" | awk '{print $1}')
        NATIVE_MIN=$(cat "$(cpu_policy_path "$FIRST_CORE")/cpuinfo_min_freq" 2>/dev/null)
        case "$NATIVE_MIN" in ''|*[!0-9]*) NATIVE_MIN=0 ;; esac
        FINAL_MIN=$NATIVE_MIN
        [ "$FINAL_MIN" -le 0 ] && FINAL_MIN=${DEFAULT_MIN:-0}
        case "$FINAL_MIN" in ''|*[!0-9]*) FINAL_MIN=0 ;; esac
        [ "$FINAL_MIN" -gt "$FINAL_MAX" ] && FINAL_MIN=$FINAL_MAX
        eval "FINAL_CLUSTER_${i}_MIN=$FINAL_MIN"
        # 自定义档改为 per-cluster，旧全局键回退
        if [ $OLD_CONFIG_EXIST -eq 1 ]; then
            OLD_CCU=$(grep "^CLUSTER_${i}_CUSTOM_UP=" "$MODPATH/module.conf" | awk -F '=' '{print $2}')
            OLD_CCD=$(grep "^CLUSTER_${i}_CUSTOM_DOWN=" "$MODPATH/module.conf" | awk -F '=' '{print $2}')
        else
            OLD_CCU=""
            OLD_CCD=""
        fi
        case "$OLD_CCU" in ''|*[!0-9]*) OLD_CCU=$OLD_SCHED_CUSTOM_UP ;; esac
        case "$OLD_CCD" in ''|*[!0-9]*) OLD_CCD=$OLD_SCHED_CUSTOM_DOWN ;; esac
        eval "FINAL_CLUSTER_${i}_CUSTOM_UP=$OLD_CCU"
        eval "FINAL_CLUSTER_${i}_CUSTOM_DOWN=$OLD_CCD"
        i=$((i+1))
    done
    eval "NATIVE_GPU_MAX=$(cat $(detect_gpu_path)/gpu_available_frequencies 2>/dev/null | tr ' ' '\n' | sort -nr | head -n1)"
    [ -z "$NATIVE_GPU_MAX" ] && NATIVE_GPU_MAX=$(cat $(detect_gpu_path)/available_frequencies 2>/dev/null | tr ' ' '\n' | sort -nr | head -n1)
    [ -z "$NATIVE_GPU_MAX" ] && NATIVE_GPU_MAX=$DEFAULT_GPU_MAX
    FINAL_GPU_MAX=${OLD_GPU_MAX:-$DEFAULT_GPU_MAX}
    [ $FINAL_GPU_MAX -gt $NATIVE_GPU_MAX ] && FINAL_GPU_MAX=$NATIVE_GPU_MAX
    FINAL_GPU_PWR_LEVEL=$DEFAULT_GPU_PWR_LEVEL

    if [ "$OLD_CONFIG_EXIST" = 1 ]; then
        cp "$MODPATH/module.conf" "$TMPDIR/pg-old.conf" || abort "! 读取原配置失败"
    fi
    > "$MODPATH/module.conf"
    > "$MODPATH/hardware_freqs.conf"
    echo "# 模块全局配置，手动修改请用频率管理工具，不要直接改本文件" >> "$MODPATH/module.conf"
    echo "# 模块版本：$MODULE_VERSION | 生成时间：$(date '+%Y-%m-%d %H:%M:%S')" >> "$MODPATH/module.conf"
    echo "CLUSTER_COUNT=$CLUSTER_COUNT" >> "$MODPATH/module.conf"
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "cores=\$CLUSTER_${i}_CORES"
        eval "max=\$FINAL_CLUSTER_${i}_MAX"
        eval "min=\$FINAL_CLUSTER_${i}_MIN"
        echo "CLUSTER_${i}_CORES=\"$cores\"" >> "$MODPATH/module.conf"
        echo "CLUSTER_${i}_MIN=$min" >> "$MODPATH/module.conf"
        echo "CLUSTER_${i}_MAX=$max" >> "$MODPATH/module.conf"
        i=$((i+1))
    done
    GPU_PATH=$(detect_gpu_path)
    echo "GPU_PATH=$GPU_PATH" >> "$MODPATH/module.conf"
    echo "GPU_MAX=$FINAL_GPU_MAX" >> "$MODPATH/module.conf"
    echo "GPU_PWR_LEVEL=$FINAL_GPU_PWR_LEVEL" >> "$MODPATH/module.conf"
    echo "CURRENT_PROFILE=custom" >> "$MODPATH/module.conf"
    # v14.1：一键默认档位模式记录（空 = 未设置），供 WebUI 状态显示与按钮高亮
    echo "TIER_DAY_MODE=" >> "$MODPATH/module.conf"
    echo "TIER_GAME_MODE=" >> "$MODPATH/module.conf"
    # v14.1：游戏白名单档 GPU 独立上限（空 / 0 = 不限制，游戏模式 GPU 写原厂最高）
    echo "GPU_GAME_MAX=" >> "$MODPATH/module.conf"
    # v14.1：性能压制（调度器页互斥项，仅 CPU）—— 默认关闭；负载/比例参数为纯脚本实现的默认档
    echo "PERF_SUPPRESS=0" >> "$MODPATH/module.conf"
    echo "SUPPRESS_LOAD_LOW=30" >> "$MODPATH/module.conf"
    echo "SUPPRESS_LOAD_MID=60" >> "$MODPATH/module.conf"
    echo "SUPPRESS_LOW_RATIO=60" >> "$MODPATH/module.conf"
    echo "SUPPRESS_MID_RATIO=80" >> "$MODPATH/module.conf"
    echo "SUPPRESS_SWEET_FREQ=" >> "$MODPATH/module.conf"
    # v14.1：压制生效期间的提频速率软化（借鉴若晴 v4.2；只调 rate_limit，不做任何控核）
    echo "SUPPRESS_RATE_EN=$FINAL_RATE_EN" >> "$MODPATH/module.conf"
    echo "SUPPRESS_UP_RATE=$FINAL_RATE_UP" >> "$MODPATH/module.conf"
    echo "SUPPRESS_DOWN_RATE=$FINAL_RATE_DN" >> "$MODPATH/module.conf"

    detect_sched
    case "$SCHED_PARAM_MODE" in
        dual) SCHED_MODE_TEXT="up/down 双参数" ;;
        single) SCHED_MODE_TEXT="单一 rate_limit" ;;
        *) SCHED_MODE_TEXT="未探测到可调参数" ;;
    esac
    echo "SCHED_AVAILABLE=$SCHED_AVAILABLE" >> "$MODPATH/module.conf"
    echo "SCHED_TYPE=$SCHED_TYPE" >> "$MODPATH/module.conf"
    echo "SCHED_ZERO_BASE=$SCHED_ZERO_BASE" >> "$MODPATH/module.conf"
    echo "SCHED_PARAM_MODE=$SCHED_PARAM_MODE" >> "$MODPATH/module.conf"
    echo "SCHED_TRACK=$SCHED_TRACK" >> "$MODPATH/module.conf"
    echo "SCHED_PROFILE=balance" >> "$MODPATH/module.conf"
    eval "legacy_cu=\$FINAL_CLUSTER_0_CUSTOM_UP"
    eval "legacy_cd=\$FINAL_CLUSTER_0_CUSTOM_DOWN"
    echo "SCHED_CUSTOM_UP=$legacy_cu" >> "$MODPATH/module.conf"
    echo "SCHED_CUSTOM_DOWN=$legacy_cd" >> "$MODPATH/module.conf"
    echo "SCHED_CUSTOM_UP_PCT=100" >> "$MODPATH/module.conf"
    echo "SCHED_CUSTOM_DOWN_PCT=100" >> "$MODPATH/module.conf"
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "ccu=\$FINAL_CLUSTER_${i}_CUSTOM_UP"
        eval "ccd=\$FINAL_CLUSTER_${i}_CUSTOM_DOWN"
        echo "CLUSTER_${i}_CUSTOM_UP=$ccu" >> "$MODPATH/module.conf"
        echo "CLUSTER_${i}_CUSTOM_DOWN=$ccd" >> "$MODPATH/module.conf"
        i=$((i+1))
    done
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "spn=\$CLUSTER_${i}_SCHED_PATH"
        eval "suo=\$CLUSTER_${i}_UP_ORIG"
        eval "sdo=\$CLUSTER_${i}_DOWN_ORIG"
        eval "sub_v=\$CLUSTER_${i}_UP_BAK"
        eval "sdb_v=\$CLUSTER_${i}_DOWN_BAK"
        suv=$(sched_value_of "balance" "$i" "up")
        sdv=$(sched_value_of "balance" "$i" "down")
        echo "CLUSTER_${i}_SCHED_PATH=\"$spn\"" >> "$MODPATH/module.conf"
        echo "CLUSTER_${i}_UP_ORIG=$suo" >> "$MODPATH/module.conf"
        echo "CLUSTER_${i}_DOWN_ORIG=$sdo" >> "$MODPATH/module.conf"
        echo "CLUSTER_${i}_UP_BAK=$sub_v" >> "$MODPATH/module.conf"
        echo "CLUSTER_${i}_DOWN_BAK=$sdb_v" >> "$MODPATH/module.conf"
        echo "CLUSTER_${i}_UP=$suv" >> "$MODPATH/module.conf"
        echo "CLUSTER_${i}_DOWN=$sdv" >> "$MODPATH/module.conf"
        i=$((i+1))
    done
    write_install_log "调度器探测：governor=$SCHED_TYPE | 参数模式=$SCHED_PARAM_MODE | 负载追踪=$SCHED_TRACK | 可用=$SCHED_AVAILABLE | ZERO_BASE=$SCHED_ZERO_BASE"
    if [ "$SCHED_AVAILABLE" = "1" ]; then
        ui_print "✅ 调度器探测：governor=$SCHED_TYPE | 参数模式=$SCHED_MODE_TEXT | 负载追踪=$SCHED_TRACK"
        node_line="✅ 调度节点："
        nfirst=1
        i=0
        while [ $i -lt $CLUSTER_COUNT ]; do
            eval "spn=\$CLUSTER_${i}_SCHED_PATH"
            eval "suo=\$CLUSTER_${i}_UP_ORIG"
            eval "sdo=\$CLUSTER_${i}_DOWN_ORIG"
            [ -z "$spn" ] && spn="未探测到节点"
            [ $nfirst -eq 0 ] && node_line="$node_line | "
            node_line="${node_line}集群$i=$spn（原厂 up=$suo down=$sdo）"
            nfirst=0
            i=$((i+1))
        done
        ui_print "$node_line"
        if [ "$SCHED_ZERO_BASE" = "1" ]; then
            ui_print "ℹ️ 原厂 up/down 均为 0（不限速），档位采用绝对值：省电 3000/500，均衡 0/0（=原厂），性能 0/3000"
        else
            ui_print "ℹ️ 档位以原厂值为 100% 基准换算：省电 250%/50%，均衡 100%/100%，性能 50%/200%"
        fi
        ui_print "ℹ️ 压制提频软化：开启性能压制后放慢提频速率（up=$FINAL_RATE_UP us / down=$FINAL_RATE_DN us），频率在被压低的最高频内平缓爬升；可关闭"
    else
        ui_print "⚠️ 未检测到 schedutil / walt 可调参数，调度器功能已跳过"
    fi

    write_install_log "检测到GPU路径: $GPU_PATH"
    ui_print "✅ 读取硬件频率档位（仅安装时执行1次）"
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "first_core=\${CLUSTER_${i}_CORES%% *}"
        CPU_POLICY=$(cpu_policy_path "$first_core")
        AVAIL_FREQS=$(cat "$CPU_POLICY/scaling_available_frequencies" 2>/dev/null | tr ' ' '\n' | sort -nr | tr '\n' ' ')
        echo "CLUSTER_${i}_CPU_PATH=\"$CPU_POLICY\"" >> "$MODPATH/hardware_freqs.conf"
        echo "CLUSTER_${i}_AVAIL_FREQS=\"$AVAIL_FREQS\"" >> "$MODPATH/hardware_freqs.conf"
        i=$((i+1))
    done
    GPU_AVAIL_FREQS=""
    if [ -f "$GPU_PATH/gpu_available_frequencies" ]; then
        GPU_AVAIL_FREQS=$(cat "$GPU_PATH/gpu_available_frequencies" 2>/dev/null | tr ' ' '\n' | sort -nr | tr '\n' ' ')
    elif [ -f "$GPU_PATH/available_frequencies" ]; then
        GPU_AVAIL_FREQS=$(cat "$GPU_PATH/available_frequencies" 2>/dev/null | tr ' ' '\n' | sort -nr | tr '\n' ' ')
    fi
    echo "GPU_AVAIL_FREQS=\"$GPU_AVAIL_FREQS\"" >> "$MODPATH/hardware_freqs.conf"

    generate_sched_profiles
    write_install_log "已生成调度参数档位配置：$SCHED_FIXED_KEYS（ZERO_BASE=$SCHED_ZERO_BASE）"
    if [ "$SCHED_ZERO_BASE" = "1" ]; then
        ui_print "✅ 已生成调度参数档位（绝对值：省电 3000/500 · 均衡 0/0 · 性能 0/3000）"
    else
        ui_print "✅ 已生成调度参数档位（省电/均衡/性能，以原厂值为 100% 基准）"
    fi

    if [ -f "$previous/game_list.conf" ] && [ "$previous" != "$MODPATH" ]; then
        cp "$previous/game_list.conf" "$MODPATH/game_list.conf" || abort "! 无法迁移游戏白名单"
    elif [ ! -f "$MODPATH/game_list.conf" ]; then
        echo "$GAME_PKG_LIST" | grep -v "^$" > "$MODPATH/game_list.conf"
    fi
    GAME_COUNT=$(cat "$MODPATH/game_list.conf" | wc -l | awk '{print $1}')
    write_install_log "初始游戏包名数量：$GAME_COUNT 个（带注释）"
    sed 's/#.*//; s/[[:space:]]*$//' "$MODPATH/game_list.conf" | grep -v "^$" | sort -u > "$MODPATH/game_list_clean.conf"
    write_install_log "已生成纯净游戏包名列表：$(cat "$MODPATH/game_list_clean.conf" | wc -l | awk '{print $1}') 个"

    if [ -f "$previous/game_custom.conf" ] && [ "$previous" != "$MODPATH" ]; then
        cp "$previous/game_custom.conf" "$MODPATH/game_custom.conf" || abort "! 无法迁移自定义列表"
    elif [ ! -f "$MODPATH/game_custom.conf" ]; then
        > "$MODPATH/game_custom.conf"
        echo "# 自定义游戏限频配置文件 | 格式：包名 集群0_MAX 集群1_MAX 集群2_MAX 集群3_MAX GPU_MAX #注释" >> "$MODPATH/game_custom.conf"
        echo "# 示例：com.tencent.tmgp.sgame 2000000 2500000 3000000 0 700000000 #王者荣耀自定义限频" >> "$MODPATH/game_custom.conf"
        echo "# 集群数量不足时，多余的集群参数填0即可，会自动忽略" >> "$MODPATH/game_custom.conf"
        echo "# 请勿手动修改，建议使用【4.自定义游戏限频工具】进行管理" >> "$MODPATH/game_custom.conf"
    fi
    if [ "$OLD_CONFIG_EXIST" = 1 ]; then
        # 仅迁移数值及档位。保留本次检测到的硬件路径和频率表。
        awk -F= '
            NR==FNR {
                if ($1 ~ /^(CLUSTER_[0-9]+_(MIN|GAME_MAX|UP|DOWN)|GPU_GAME_MAX|PERF_SUPPRESS|SUPPRESS_(LOAD_LOW|LOAD_MID|LOW_RATIO|MID_RATIO|SWEET_FREQ))$/ && $2 ~ /^[0-9]*$/) saved[$1]=$2
                if ($1 ~ /^(TIER_DAY_MODE|TIER_GAME_MODE|SCHED_PROFILE)$/ && $2 ~ /^[a-z_]*$/) saved[$1]=$2
                next
            }
            $1 in saved {print $1 "=" saved[$1]; delete saved[$1]; next}
            {print}
            END {for (k in saved) if (k ~ /^CLUSTER_[0-9]+_GAME_MAX$/) print k "=" saved[k]}
        ' "$TMPDIR/pg-old.conf" "$MODPATH/module.conf" > "$MODPATH/module.conf.tmp" &&
            mv "$MODPATH/module.conf.tmp" "$MODPATH/module.conf" || abort "! 旧配置迁移失败"
        ui_print "- 已迁移同机型限频参数，已刷新硬件路径"
    fi
    date +%s > "$MODPATH/config_update.lock"
    LOG_FREQ_CONTENT="最终生效频率："
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "max=\$FINAL_CLUSTER_${i}_MAX"
        LOG_FREQ_CONTENT="${LOG_FREQ_CONTENT}集群$i:${max}Hz | "
        i=$((i+1))
    done
    LOG_FREQ_CONTENT="${LOG_FREQ_CONTENT}GPU:${FINAL_GPU_MAX}Hz"
    write_install_log "$LOG_FREQ_CONTENT"
    write_install_log "==================== 模块安装/更新完成 ===================="
    ui_print "✅ 全局配置+硬件频率缓存生成完成"
    ui_print "✅ 检测到$CLUSTER_COUNT个CPU集群，已完成适配"
    ui_print "✅ 已修复全系统兼容问题，无cat -n报错"
}

generate_tools() {
    cat > "$MODPATH/【1.频率管理工具】.sh" << 'EOF'
#!/system/bin/sh
MODDIR=${0%/*}
MODULE_NAME="ProcessGreat 动态限频"
LOG_FILE="$MODDIR/运行日志.log"
STATE_FILE="$MODDIR/current_state"
[ -f "$MODDIR/module.conf" ] && . "$MODDIR/module.conf"
[ -f "$MODDIR/hardware_freqs.conf" ] && . "$MODDIR/hardware_freqs.conf"
CONFIG_LOCK_FILE="$MODDIR/config_update.lock"

write_freq_with_verify() {
    local node_path="$1"
    local target_value="$2"
    local max_retry=3
    local retry_count=0
    local write_success=0
    local current_value=""
    [ ! -f "$node_path" ] || [ ! -w "$node_path" ] && return 1
    current_value=$(cat "$node_path" 2>/dev/null)
    if [ "$current_value" = "$target_value" ]; then
        return 0
    fi
    chmod 644 "$node_path" 2>/dev/null
    while [ $retry_count -lt $max_retry ]; do
        echo "$target_value" > "$node_path" 2>/dev/null
        [ "$retry_count" -eq 0 ] || sleep 0.1
        current_value=$(cat "$node_path" 2>/dev/null)
        if [ "$current_value" = "$target_value" ]; then
            write_success=1
            break
        fi
        retry_count=$((retry_count+1))
        sleep 0.05
    done
    if [ $write_success -eq 1 ]; then
        return 0
    else
        return 1
    fi
}

cpu_policy_path() {
    local core="$1" p list token lo hi
    local direct="/sys/devices/system/cpu/cpu$core/cpufreq"
    [ -d "$direct" ] && { echo "$direct"; return 0; }
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -d "$p" ] || continue
        for list in "$p/related_cpus" "$p/affected_cpus"; do
            [ -r "$list" ] || continue
            for token in $(cat "$list" 2>/dev/null); do
                case "$token" in
                    *-*)
                        lo=${token%-*}; hi=${token#*-}
                        case "$lo:$hi" in *[!0-9:]*|'') continue ;; esac
                        [ "$core" -ge "$lo" ] 2>/dev/null && [ "$core" -le "$hi" ] 2>/dev/null && { echo "$p"; return 0; }
                        ;;
                    "$core") echo "$p"; return 0 ;;
                esac
            done
        done
    done
    echo "$direct"
}

write_operate_log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] 用户操作：$1" >> "$LOG_FILE"
}

if [ "$(id -u)" -ne 0 ]; then
    echo "❌ 请先输入su获取ROOT权限"
    sleep 2
    exit 1
fi

apply_freq() {
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "cores=\$CLUSTER_${i}_CORES"
        eval "max=\$CLUSTER_${i}_MAX"
        eval "avail_freqs=\$CLUSTER_${i}_AVAIL_FREQS"
        local final_max="$max"
        if [ -n "$avail_freqs" ]; then
            local best=0
            for freq in $avail_freqs; do
                if [ "$freq" -le "$final_max" ] && [ "$freq" -gt "$best" ]; then
                    best=$freq
                fi
            done
            [ "$best" -gt 0 ] && final_max=$best
        fi
        for core in $cores; do
            CPU_PATH=$(cpu_policy_path "$core")
            write_freq_with_verify "$CPU_PATH/scaling_max_freq" "$final_max"
        done
        i=$((i+1))
    done
    if [ -d "$GPU_PATH" ]; then
        GPU_MAX_NODE=""
        [ -f "$GPU_PATH/max_gpuclk" ] && GPU_MAX_NODE="max_gpuclk"
        [ -f "$GPU_PATH/max_freq" ] && GPU_MAX_NODE="max_freq"
        [ -f "$GPU_PATH/gpu_max_freq" ] && GPU_MAX_NODE="gpu_max_freq"
        [ -f "$GPU_PATH/clock" ] && GPU_MAX_NODE="clock"
        if [ -n "$GPU_MAX_NODE" ]; then
            write_freq_with_verify "$GPU_PATH/force_clk_level" 0
            write_freq_with_verify "$GPU_PATH/power_scale" 100
            write_freq_with_verify "$GPU_PATH/$GPU_MAX_NODE" "$GPU_MAX"
            write_freq_with_verify "$GPU_PATH/max_pwrlevel" "$GPU_PWR_LEVEL"
        fi
    fi
}

main_menu() {
    clear
    echo "============================================="
    echo "  全架构频率管理工具 | 原生调度无干扰版"
    echo "============================================="
    echo "📌 当前日常限频目标（仅限制最大频率）："
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "max=\$CLUSTER_${i}_MAX"
        echo "   集群$i: 最大 $max Hz"
        i=$((i+1))
    done
    echo "   GPU: 最大 $GPU_MAX Hz"
    if [ -f "$STATE_FILE" ]; then
        CURRENT_MODE=$(cat "$STATE_FILE")
        if [ "$CURRENT_MODE" = "normal" ]; then
            echo "✅ 当前模式: 日常限频 (正在运行)"
        elif [ "$CURRENT_MODE" = "game" ]; then
            echo "⚠️ 当前模式: 游戏模式 (限频已解除)"
        elif [ "$CURRENT_MODE" = "custom" ]; then
            echo "⚠️ 当前模式: 自定义限频"
        else
            echo "ℹ️ 当前模式: 未知"
        fi
    else
        echo "ℹ️ 无法读取状态文件"
    fi
    echo "============================================="
    echo "1. 查看当前频率状态"
    echo "2. 立即应用默认限频上限"
    echo "3. 立即解除限频（恢复原生全频率）"
    echo "4. 手动选择单集群频率上限"
    echo "5. 退出工具"
    echo "============================================="
    echo "检测到CPU集群数量：$CLUSTER_COUNT 个"
    echo "请输入选项数字："
    read -r MENU_CHOICE
    case $MENU_CHOICE in
        1)
            clear
            echo "📌 CPU集群状态（共$CLUSTER_COUNT个集群）"
            echo "============================================="
            i=0
            while [ $i -lt $CLUSTER_COUNT ]; do
                eval "cores=\$CLUSTER_${i}_CORES"
                eval "target_max=\$CLUSTER_${i}_MAX"
                echo "📌 集群$i（核心$cores） | 目标最大：$target_max Hz"
                echo "-------------------------"
                for core in $cores; do
                    CPU_NODE="$(cpu_policy_path "$core")/scaling_max_freq"
                    if [ -f "$CPU_NODE" ]; then
                        CURRENT_FREQ=$(cat "$CPU_NODE")
                        echo "  核心$core 当前最大：$CURRENT_FREQ Hz"
                    else
                        echo "  核心$core 节点不存在"
                    fi
                done
                echo ""
                i=$((i+1))
            done
            echo "📌 GPU状态（目标最大：$GPU_MAX Hz）"
            echo "-------------------------"
            GPU_NODE=""
            [ -f "$GPU_PATH/max_gpuclk" ] && GPU_NODE="max_gpuclk"
            [ -f "$GPU_PATH/max_freq" ] && GPU_NODE="max_freq"
            [ -f "$GPU_PATH/gpu_max_freq" ] && GPU_NODE="gpu_max_freq"
            [ -f "$GPU_PATH/clock" ] && GPU_NODE="clock"
            if [ -n "$GPU_NODE" ]; then
                CURRENT_GPU=$(cat "$GPU_PATH/$GPU_NODE" 2>/dev/null)
                echo "GPU当前最大：$CURRENT_GPU Hz"
            else
                echo "GPU节点不存在"
            fi
            write_operate_log "查看当前频率状态"
            ;;
        2)
            clear
            echo "正在应用默认限频上限..."
            apply_freq
            echo "✅ 默认限频已应用，原生调度可在范围内自由工作"
            LOG_CONTENT="应用默认限频 | "
            i=0
            while [ $i -lt $CLUSTER_COUNT ]; do
                eval "max=\$CLUSTER_${i}_MAX"
                LOG_CONTENT="${LOG_CONTENT}集群$i:$max Hz | "
                i=$((i+1))
            done
            LOG_CONTENT="${LOG_CONTENT}GPU:$GPU_MAX Hz"
            write_operate_log "$LOG_CONTENT"
            ;;
        3)
            clear
            echo "正在解除所有限频，恢复原生全频率范围..."
            i=0
            while [ $i -lt $CLUSTER_COUNT ]; do
                eval "cores=\$CLUSTER_${i}_CORES"
                local first_core=$(echo "$cores" | awk '{print $1}')
                CPU_PATH=$(cpu_policy_path "$first_core")
                NATIVE_MAX=$(cat "$CPU_PATH/cpuinfo_max_freq" 2>/dev/null)
                [ -z "$NATIVE_MAX" ] && { i=$((i+1)); continue; }
                for core in $cores; do
                    CPU_PATH=$(cpu_policy_path "$core")
                    chmod 644 "$CPU_PATH/scaling_max_freq" 2>/dev/null
                    write_freq_with_verify "$CPU_PATH/scaling_max_freq" "$NATIVE_MAX"
                done
                i=$((i+1))
            done
            if [ -d "$GPU_PATH" ]; then
                GPU_MAX_NODE=""
                [ -f "$GPU_PATH/max_gpuclk" ] && GPU_MAX_NODE="max_gpuclk"
                [ -f "$GPU_PATH/max_freq" ] && GPU_MAX_NODE="max_freq"
                [ -f "$GPU_PATH/gpu_max_freq" ] && GPU_MAX_NODE="gpu_max_freq"
                [ -f "$GPU_PATH/clock" ] && GPU_MAX_NODE="clock"
                if [ -n "$GPU_MAX_NODE" ]; then
                    chmod 644 "$GPU_PATH/$GPU_MAX_NODE" 2>/dev/null
                    write_freq_with_verify "$GPU_PATH/force_clk_level" 0
                    write_freq_with_verify "$GPU_PATH/power_scale" 100
                    if [ -f "$GPU_PATH/gpu_available_frequencies" ]; then
                        HARDWARE_GPU_MAX=$(cat "$GPU_PATH/gpu_available_frequencies" | tr ' ' '\n' | sort -nr | head -n1)
                    elif [ -f "$GPU_PATH/available_frequencies" ]; then
                        HARDWARE_GPU_MAX=$(cat "$GPU_PATH/available_frequencies" | tr ' ' '\n' | sort -nr | head -n1)
                    else
                        HARDWARE_GPU_MAX=0
                    fi
                    [ -n "$HARDWARE_GPU_MAX" ] && write_freq_with_verify "$GPU_PATH/$GPU_MAX_NODE" "$HARDWARE_GPU_MAX"
                fi
            fi
            echo "✅ 限频已解除，所有频率范围恢复原生状态"
            write_operate_log "解除限频，恢复设备原生频率范围"
            ;;
        4)
            clear
            echo "============================================="
            echo "  手动选择单集群频率上限"
            echo "  提示：仅修改最大频率，原生调度完全保留"
            echo "  共检测到$CLUSTER_COUNT个CPU集群，将依次设置"
            echo "============================================="
            echo ""
            unset NEW_CLUSTER_MAX
            i=0
            while [ $i -lt $CLUSTER_COUNT ]; do
                eval "cores=\$CLUSTER_${i}_CORES"
                eval "avail_freqs=\$CLUSTER_${i}_AVAIL_FREQS"
                eval "current_max=\$CLUSTER_${i}_MAX"
                FREQ_ARRAY=$(echo "$avail_freqs" | tr ' ' '\n')
                FREQ_COUNT=$(echo "$FREQ_ARRAY" | wc -l | awk '{print $1}')
                echo "📌 集群$i（核心$cores） | 当前最大频率：$current_max Hz"
                echo "可选最大频率（从高到低）："
                echo "$FREQ_ARRAY" | awk '{printf "  %d. %s Hz (%.0f MHz)\n", NR, $1, $1/1000}'
                echo ""
                echo "请选择集群$i最大频率的编号（直接回车保持当前频率）："
                read -r USER_CHOICE
                if [ -n "$USER_CHOICE" ] && [ "$USER_CHOICE" -ge 1 ] && [ "$USER_CHOICE" -le "$FREQ_COUNT" ]; then
                    NEW_VAL=$(echo "$FREQ_ARRAY" | sed -n "${USER_CHOICE}p")
                    eval "NEW_CLUSTER_MAX_${i}=$NEW_VAL"
                    echo "✅ 集群$i 已选择：$NEW_VAL Hz"
                else
                    eval "NEW_CLUSTER_MAX_${i}=$current_max"
                    echo "ℹ️  集群$i 保持当前频率：$current_max Hz"
                fi
                echo ""
                i=$((i+1))
            done
            echo "📌 GPU | 当前最大频率：$GPU_MAX Hz"
            GPU_FREQ_ARRAY=$(echo "$GPU_AVAIL_FREQS" | tr ' ' '\n')
            GPU_FREQ_COUNT=$(echo "$GPU_FREQ_ARRAY" | wc -l | awk '{print $1}')
            echo "可选最大频率（从高到低）："
            echo "$GPU_FREQ_ARRAY" | awk '{printf "  %d. %s Hz (%.0f MHz)\n", NR, $1, $1/1000000}'
            echo ""
            echo "请选择GPU最大频率的编号（直接回车保持当前频率）："
            read -r GPU_CHOICE
            if [ -n "$GPU_CHOICE" ] && [ "$GPU_CHOICE" -ge 1 ] && [ "$GPU_CHOICE" -le "$GPU_FREQ_COUNT" ]; then
                NEW_GPU_MAX=$(echo "$GPU_FREQ_ARRAY" | sed -n "${GPU_CHOICE}p")
                echo "✅ GPU 已选择：$NEW_GPU_MAX Hz"
            else
                NEW_GPU_MAX=$GPU_MAX
                echo "ℹ️  GPU 保持当前频率：$GPU_MAX Hz"
            fi
            echo ""
            echo "正在更新全局配置文件..."
            i=0
            while [ $i -lt $CLUSTER_COUNT ]; do
                eval "new_val=\$NEW_CLUSTER_MAX_${i}"
                sed -i "s/^CLUSTER_${i}_MAX=.*/CLUSTER_${i}_MAX=$new_val/" "$MODDIR/module.conf"
                i=$((i+1))
            done
            sed -i "s/^GPU_MAX=.*/GPU_MAX=$NEW_GPU_MAX/" "$MODDIR/module.conf"
            echo "$(date +%s)-$$-$RANDOM" > "$CONFIG_LOCK_FILE"
            . "$MODDIR/module.conf"
            echo "正在应用新频率上限..."
            apply_freq
            echo ""
            echo "✅ 新频率已应用并永久保存！"
            i=0
            while [ $i -lt $CLUSTER_COUNT ]; do
                eval "cores=\$CLUSTER_${i}_CORES"
                eval "max=\$CLUSTER_${i}_MAX"
                echo "集群$i（核心$cores）最大频率上限：$max Hz"
                i=$((i+1))
            done
            echo "GPU最大频率上限：$GPU_MAX Hz"
            echo "重启手机后依然生效，原生调度可在范围内自由调整"
            LOG_CONTENT="手动修改频率上限 | "
            i=0
            while [ $i -lt $CLUSTER_COUNT ]; do
                eval "max=\$CLUSTER_${i}_MAX"
                LOG_CONTENT="${LOG_CONTENT}集群$i:$max Hz | "
                i=$((i+1))
            done
            LOG_CONTENT="${LOG_CONTENT}GPU:$GPU_MAX Hz"
            write_operate_log "$LOG_CONTENT"
            ;;
        5)
            echo "✅ 退出工具"
            write_operate_log "退出频率管理工具"
            exit 0
            ;;
        *)
            echo "❌ 无效选项"
            sleep 2
            ;;
    esac
    echo ""
    echo "按回车键返回主菜单"
    read -r
    main_menu
}
main_menu
EOF

    cat > "$MODPATH/【2.全功能校验工具】.sh" << 'EOF'
#!/system/bin/sh
MODDIR=${0%/*}
MODULE_NAME="ProcessGreat 动态限频"
LOG_FILE="$MODDIR/运行日志.log"
if [ -t 1 ]; then
    RED='\033[31m'
    GREEN='\033[32m'
    YELLOW='\033[33m'
    BLUE='\033[34m'
    NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; NC=''
fi
write_operate_log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] 用户操作：$1" >> "$LOG_FILE"
}

cpu_policy_path() {
    local core="$1" p list token lo hi
    local direct="/sys/devices/system/cpu/cpu$core/cpufreq"
    [ -d "$direct" ] && { echo "$direct"; return 0; }
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -d "$p" ] || continue
        for list in "$p/related_cpus" "$p/affected_cpus"; do
            [ -r "$list" ] || continue
            for token in $(cat "$list" 2>/dev/null); do
                case "$token" in
                    *-*)
                        lo=${token%-*}; hi=${token#*-}
                        case "$lo:$hi" in *[!0-9:]*|'') continue ;; esac
                        [ "$core" -ge "$lo" ] 2>/dev/null && [ "$core" -le "$hi" ] 2>/dev/null && { echo "$p"; return 0; }
                        ;;
                    "$core") echo "$p"; return 0 ;;
                esac
            done
        done
    done
    echo "$direct"
}
if [ "$(id -u)" -ne 0 ]; then
    echo -e "${RED}❌ 请先输入su获取ROOT权限${NC}"
    sleep 2
    exit 1
fi
if [ ! -f "$MODDIR/module.conf" ]; then
    echo -e "${RED}❌ 核心配置文件缺失：$MODDIR/module.conf${NC}"
    echo "请确保模块已正常安装，路径正确"
    sleep 3
    exit 1
fi
. "$MODDIR/module.conf"
[ -f "$MODDIR/hardware_freqs.conf" ] && . "$MODDIR/hardware_freqs.conf"
clear
echo "==========================================================="
echo -e "${BLUE}           全功能校验工具 (原生调度无干扰版)${NC}"
echo "==========================================================="
echo -e "${YELLOW}📌 校验目标值（来自 module.conf）${NC}"
echo "   检测到CPU集群数量：$CLUSTER_COUNT 个"
i=0
while [ $i -lt $CLUSTER_COUNT ]; do
    eval "max=\$CLUSTER_${i}_MAX"
    echo "   集群$i 最大目标：$max Hz"
    i=$((i+1))
done
echo "   GPU最大目标：$GPU_MAX Hz"
echo ""
echo "【1/6】后台服务状态"
SERVICE_PID=""
if [ -f "$MODDIR/service.pid" ]; then
    SERVICE_PID=$(cat "$MODDIR/service.pid")
    if [ -n "$SERVICE_PID" ] && [ -d "/proc/$SERVICE_PID" ]; then
        echo -e "   ${GREEN}✅ 后台服务正常运行，PID：$SERVICE_PID${NC}"
        SERVICE_STATUS="正常"
    else
        SERVICE_PID=$(pgrep -f "$MODDIR/frequency.sh" | grep -v grep | head -n1)
        if [ -n "$SERVICE_PID" ] && [ -d "/proc/$SERVICE_PID" ]; then
            echo -e "   ${GREEN}✅ 后台服务正常运行，PID：$SERVICE_PID (pid文件失效)${NC}"
            SERVICE_STATUS="正常"
        else
            echo -e "   ${RED}❌ 后台服务未运行${NC}"
            SERVICE_STATUS="异常"
        fi
    fi
else
    SERVICE_PID=$(pgrep -f "$MODDIR/frequency.sh" | grep -v grep | head -n1)
    if [ -n "$SERVICE_PID" ] && [ -d "/proc/$SERVICE_PID" ]; then
        echo -e "   ${GREEN}✅ 后台服务正常运行，PID：$SERVICE_PID${NC}"
        SERVICE_STATUS="正常"
    else
        echo -e "   ${RED}❌ 后台服务未运行${NC}"
        SERVICE_STATUS="异常"
    fi
fi
echo ""
echo "【2/6】CPU频率限频校验"
CHECK_OK=1
i=0
while [ $i -lt $CLUSTER_COUNT ]; do
    eval "cores=\$CLUSTER_${i}_CORES"
    eval "target_max=\$CLUSTER_${i}_MAX"
    echo "📌 集群$i（核心$cores）"
    for core in $cores; do
        CPU_NODE="$(cpu_policy_path "$core")/scaling_max_freq"
        if [ -f "$CPU_NODE" ]; then
            CURRENT=$(cat "$CPU_NODE")
            if [ "$CURRENT" = "$target_max" ]; then
                echo -e "   ${GREEN}✅ 核心$core 当前：$CURRENT Hz，目标：$target_max Hz${NC}"
            else
                echo -e "   ${RED}❌ 核心$core 当前：$CURRENT Hz，目标：$target_max Hz${NC}"
                CHECK_OK=0
            fi
        else
            echo -e "   ${RED}❌ 核心$core 节点不存在${NC}"
            CHECK_OK=0
        fi
    done
    echo ""
    i=$((i+1))
done
echo "【3/6】GPU频率校验"
GPU_NODE=""
if [ -f "$GPU_PATH/max_gpuclk" ]; then
    GPU_NODE="$GPU_PATH/max_gpuclk"
elif [ -f "$GPU_PATH/max_freq" ]; then
    GPU_NODE="$GPU_PATH/max_freq"
elif [ -f "$GPU_PATH/gpu_max_freq" ]; then
    GPU_NODE="$GPU_PATH/gpu_max_freq"
elif [ -f "$GPU_PATH/clock" ]; then
    GPU_NODE="$GPU_PATH/clock"
fi
if [ -n "$GPU_NODE" ] && [ -f "$GPU_NODE" ]; then
    GPU_CURRENT=$(cat "$GPU_NODE" 2>/dev/null)
    if [ "$GPU_CURRENT" = "$GPU_MAX" ]; then
        echo -e "   ${GREEN}✅ GPU当前最大：$GPU_CURRENT Hz，目标：$GPU_MAX Hz${NC}"
    else
        echo -e "   ${RED}❌ GPU当前最大：$GPU_CURRENT Hz，目标：$GPU_MAX Hz${NC}"
        CHECK_OK=0
    fi
else
    echo -e "   ${YELLOW}⚠️  GPU节点不存在或不可读，跳过校验${NC}"
fi
echo ""
echo "【4/6】配置文件完整性校验"
CONFIG_MISSING=0
if [ ! -f "$MODDIR/module.conf" ]; then
    echo -e "   ${RED}❌ module.conf 缺失${NC}"
    CONFIG_MISSING=1
else
    echo -e "   ${GREEN}✅ module.conf 存在${NC}"
fi
if [ ! -f "$MODDIR/game_list.conf" ]; then
    echo -e "   ${RED}❌ game_list.conf 缺失${NC}"
    CONFIG_MISSING=1
else
    echo -e "   ${GREEN}✅ game_list.conf 存在${NC}"
fi
if [ ! -f "$MODDIR/hardware_freqs.conf" ]; then
    echo -e "   ${RED}❌ hardware_freqs.conf 缺失${NC}"
    CONFIG_MISSING=1
else
    echo -e "   ${GREEN}✅ hardware_freqs.conf 存在${NC}"
fi
if [ ! -f "$MODDIR/game_custom.conf" ]; then
    echo -e "   ${YELLOW}⚠️  game_custom.conf 不存在（可选）${NC}"
else
    echo -e "   ${GREEN}✅ game_custom.conf 存在${NC}"
fi
if [ $CONFIG_MISSING -eq 1 ]; then
    CHECK_OK=0
fi
echo ""
echo "【5/6】游戏列表统计"
GAME_COUNT=$(grep -v "^$" "$MODDIR/game_list.conf" 2>/dev/null | wc -l | awk '{print $1}')
GAME_CLEAN_COUNT=$(grep -v "^$" "$MODDIR/game_list_clean.conf" 2>/dev/null | wc -l | awk '{print $1}')
CUSTOM_COUNT=$(grep -v "^#" "$MODDIR/game_custom.conf" 2>/dev/null | tr -d '\r' | sed 's/[[:space:]]*$//' | grep -v "^$" | wc -l | awk '{print $1}')
echo "   解除限频列表（带注释）：$GAME_COUNT 个"
echo "   解除限频列表（纯净）：$GAME_CLEAN_COUNT 个"
echo "   自定义限频列表：$CUSTOM_COUNT 个"
if [ $GAME_COUNT -ne $GAME_CLEAN_COUNT ]; then
    echo -e "   ${YELLOW}⚠️  注释导致数量不一致，不影响使用${NC}"
fi
echo ""
echo "【6/6】自定义限频配置校验"
CUSTOM_INVALID=0
grep -v "^#" "$MODDIR/game_custom.conf" 2>/dev/null | grep -v "^$" > "$MODDIR/.tmp_custom_validate"
while read -r line; do
    pkg=$(echo "$line" | awk '{print $1}')
    cluster0=$(echo "$line" | awk '{print $2}')
    if [ -z "$pkg" ] || [ -z "$cluster0" ]; then
        echo -e "   ${RED}❌ 无效配置行：$line${NC}"
        CUSTOM_INVALID=1
    fi
done < "$MODDIR/.tmp_custom_validate"
rm -f "$MODDIR/.tmp_custom_validate"
if [ $CUSTOM_INVALID -eq 0 ]; then
    echo -e "   ${GREEN}✅ 所有自定义配置格式合法${NC}"
else
    echo -e "   ${RED}❌ 存在无效自定义配置，请检查${NC}"
    CHECK_OK=0
fi
echo ""
echo "==========================================================="
echo -e "${BLUE}                    最终校验结论${NC}"
echo "==========================================================="
if [ "$SERVICE_STATUS" = "正常" ] && [ $CHECK_OK -eq 1 ]; then
    echo -e "${GREEN}🎉 所有功能100%正常生效！原生调度无任何干扰${NC}"
    FINAL_STATUS="所有功能正常"
elif [ "$SERVICE_STATUS" != "正常" ] && [ $CHECK_OK -eq 1 ]; then
    echo -e "${YELLOW}⚠️  频率配置正确，但后台服务未运行，请检查服务状态${NC}"
    FINAL_STATUS="服务异常"
elif [ "$SERVICE_STATUS" = "正常" ] && [ $CHECK_OK -eq 0 ]; then
    echo -e "${YELLOW}⚠️  后台服务运行中，但部分频率未锁定，请手动应用频率${NC}"
    FINAL_STATUS="频率异常"
else
    echo -e "${RED}❌ 存在异常，请根据上面的提示排查${NC}"
    FINAL_STATUS="多项异常"
fi
echo "==========================================================="
echo ""
echo "按任意键退出"
read -n 1
write_operate_log "执行全功能校验 | 后台服务：$SERVICE_STATUS | 配置完整：$([ $CONFIG_MISSING -eq 0 ] && echo "是" || echo "否") | 频率正确：$([ $CHECK_OK -eq 1 ] && echo "是" || echo "否") | 最终结果：$FINAL_STATUS"
exit 0
EOF

    cat > "$MODPATH/【3.游戏包名管理工具】.sh" << 'EOF'
#!/system/bin/sh
MODDIR=${0%/*}
MODULE_NAME="ProcessGreat 动态限频"
LOG_FILE="$MODDIR/运行日志.log"
GAME_LIST_FILE="$MODDIR/game_list.conf"
CONFIG_LOCK_FILE="$MODDIR/config_update.lock"
write_operate_log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] 用户操作：$1" >> "$LOG_FILE"
}
if [ "$(id -u)" -ne 0 ]; then
    echo "❌ 请先输入su获取ROOT权限"
    sleep 2
    exit 1
fi
if [ ! -f "$GAME_LIST_FILE" ]; then
    echo "❌ 游戏列表文件缺失，已自动创建"
    > "$GAME_LIST_FILE"
fi
refresh_service_config() {
    sed 's/#.*//; s/[[:space:]]*$//' "$GAME_LIST_FILE" | grep -v "^$" | sort -u > "$MODDIR/game_list_clean.conf"
    echo "$(date +%s)-$$-$RANDOM" > "$CONFIG_LOCK_FILE"
    echo "✅ 已通知后台服务刷新游戏列表，实时生效"
}
main_menu() {
    clear
    echo "============================================="
    echo "  游戏包名管理工具 | 全兼容版"
    echo "============================================="
    echo "1. 查看当前游戏包名列表"
    echo "2. 添加单个游戏包名"
    echo "3. 批量添加游戏包名"
    echo "4. 删除指定游戏包名"
    echo "5. 清空所有游戏包名"
    echo "6. 退出工具"
    echo "============================================="
    echo "当前游戏包名数量：$(grep -v "^$" "$GAME_LIST_FILE" | wc -l | awk '{print $1}') 个"
    echo "请输入选项数字："
    read -r MENU_CHOICE
    case $MENU_CHOICE in
        1)
            clear
            echo "📌 当前游戏包名列表"
            echo "============================================="
            awk '!/^$/' "$GAME_LIST_FILE" | awk '{printf "%d. %s\n", NR, $0}'
            echo "============================================="
            write_operate_log "查看游戏包名列表"
            ;;
        2)
            clear
            echo "📌 添加单个游戏包名"
            echo "请输入要添加的游戏包名（例：com.tencent.tmgp.sgame #注释）："
            read -r NEW_PKG
            if [ -z "$NEW_PKG" ]; then
                echo "❌ 包名不能为空"
                sleep 1
                main_menu
                return
            fi
            PURE_PKG=$(echo "$NEW_PKG" | sed 's/#.*//; s/[[:space:]]*$//')
            if grep -F "$PURE_PKG" "$GAME_LIST_FILE" >/dev/null 2>&1; then
                echo "❌ 该包名已存在，无需重复添加"
                sleep 1
                main_menu
                return
            fi
            echo "$NEW_PKG" >> "$GAME_LIST_FILE"
            echo "✅ 包名添加成功：$NEW_PKG"
            refresh_service_config
            write_operate_log "添加游戏包名：$NEW_PKG"
            ;;
        3)
            clear
            echo "📌 批量添加游戏包名"
            echo "请输入要添加的包名，每行一个（支持#注释），输入完成后按 Ctrl+D 结束："
            NEW_PKGS=$(cat)
            if [ -z "$NEW_PKGS" ]; then
                echo "❌ 没有输入任何包名"
                sleep 1
                main_menu
                return
            fi
            ADD_COUNT=0
            SKIP_COUNT=0
            while IFS= read -r PKG_LINE; do
                [ -z "$PKG_LINE" ] && continue
                PURE_PKG=$(echo "$PKG_LINE" | sed 's/#.*//; s/[[:space:]]*$//')
                [ -z "$PURE_PKG" ] && continue
                if grep -F "$PURE_PKG" "$GAME_LIST_FILE" >/dev/null 2>&1; then
                    SKIP_COUNT=$((SKIP_COUNT+1))
                    continue
                fi
                echo "$PKG_LINE" >> "$GAME_LIST_FILE"
                ADD_COUNT=$((ADD_COUNT+1))
            done <<PG_PACKAGES
$NEW_PKGS
PG_PACKAGES
            echo ""
            echo "✅ 批量添加完成"
            echo "成功添加：$ADD_COUNT 个"
            echo "跳过已存在：$SKIP_COUNT 个"
            refresh_service_config
            write_operate_log "批量添加游戏包名，成功添加$ADD_COUNT个，跳过$SKIP_COUNT个"
            ;;
        4)
            clear
            echo "📌 删除指定游戏包名"
            echo "当前游戏包名列表："
            echo "============================================="
            awk '!/^$/' "$GAME_LIST_FILE" | awk '{printf "%d. %s\n", NR, $0}'
            echo "============================================="
            echo "请输入要删除的包名对应的行号（多个行号用空格分隔）："
            read -r LINE_NUMS
            if [ -z "$LINE_NUMS" ]; then
                echo "❌ 行号不能为空"
                sleep 1
                main_menu
                return
            fi
            cp "$GAME_LIST_FILE" "$GAME_LIST_FILE.bak"
            DEL_COUNT=0
            awk '!/^$/' "$GAME_LIST_FILE" | awk '{printf "%d %s\n", NR, $0}' > "$MODDIR/.tmp_del_map"
            for LINE in $(echo "$LINE_NUMS" | tr ' ' '\n' | sort -nr); do
                LINE=$(echo "$LINE" | sed 's/[^0-9]//g')
                if [ -z "$LINE" ]; then
                    echo "❌ 无效行号，跳过"
                    continue
                fi
                LINE_CONTENT=$(grep "^$LINE " "$MODDIR/.tmp_del_map" | cut -d ' ' -f2-)
                if [ -z "$LINE_CONTENT" ]; then
                    echo "❌ 行号$LINE 不存在"
                    continue
                fi
                awk -v target="$LINE_CONTENT" '$0 != target { print }' "$GAME_LIST_FILE" > "$GAME_LIST_FILE.tmp" && mv "$GAME_LIST_FILE.tmp" "$GAME_LIST_FILE"
                echo "✅ 已删除：$LINE_CONTENT"
                DEL_COUNT=$((DEL_COUNT+1))
            done
            rm -f "$MODDIR/.tmp_del_map"
            echo ""
            echo "删除完成，共删除$DEL_COUNT 个包名"
            refresh_service_config
            write_operate_log "删除游戏包名，共删除$DEL_COUNT个"
            ;;
        5)
            clear
            echo "⚠️  确认清空所有游戏包名？此操作不可恢复！"
            echo "输入 yes 确认，其他输入取消："
            read -r CONFIRM
            if [ "$CONFIRM" = "yes" ]; then
                > "$GAME_LIST_FILE"
                refresh_service_config
                echo "✅ 所有游戏包名已清空"
                write_operate_log "清空所有游戏包名"
            else
                echo "ℹ️  操作已取消"
                sleep 1
            fi
            ;;
        6)
            echo "✅ 退出工具"
            write_operate_log "退出游戏包名管理工具"
            exit 0
            ;;
        *)
            echo "❌ 无效选项"
            sleep 2
            ;;
    esac
    echo ""
    echo "按回车键返回主菜单"
    read -r
    main_menu
}
main_menu
EOF

    cat > "$MODPATH/【4.自定义游戏限频工具】.sh" << 'EOF'
#!/system/bin/sh
MODDIR=${0%/*}
MODULE_NAME="ProcessGreat 动态限频"
LOG_FILE="$MODDIR/运行日志.log"
CUSTOM_FILE="$MODDIR/game_custom.conf"
GAME_LIST_FILE="$MODDIR/game_list.conf"
CONFIG_LOCK_FILE="$MODDIR/config_update.lock"
[ -f "$MODDIR/module.conf" ] && . "$MODDIR/module.conf"
[ -f "$MODDIR/hardware_freqs.conf" ] && . "$MODDIR/hardware_freqs.conf"

write_freq_with_verify() {
    local node_path="$1"
    local target_value="$2"
    local max_retry=3
    local retry_count=0
    local write_success=0
    local current_value=""
    [ ! -f "$node_path" ] || [ ! -w "$node_path" ] && return 1
    current_value=$(cat "$node_path" 2>/dev/null)
    if [ "$current_value" = "$target_value" ]; then
        return 0
    fi
    chmod 644 "$node_path" 2>/dev/null
    while [ $retry_count -lt $max_retry ]; do
        echo "$target_value" > "$node_path" 2>/dev/null
        [ "$retry_count" -eq 0 ] || sleep 0.1
        current_value=$(cat "$node_path" 2>/dev/null)
        if [ "$current_value" = "$target_value" ]; then
            write_success=1
            break
        fi
        retry_count=$((retry_count+1))
        sleep 0.05
    done
    if [ $write_success -eq 1 ]; then
        return 0
    else
        return 1
    fi
}

write_operate_log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] 用户操作：$1" >> "$LOG_FILE"
}

if [ "$(id -u)" -ne 0 ]; then
    echo "❌ 请先输入su获取ROOT权限"
    sleep 2
    exit 1
fi

[ ! -f "$CUSTOM_FILE" ] && > "$CUSTOM_FILE"
[ ! -f "$GAME_LIST_FILE" ] && > "$GAME_LIST_FILE"

is_valid_pkg() {
    printf '%s\n' "$1" | grep -qE '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$'
}

remove_custom_line() {
    local target="$1"
    awk -v target="$target" '$0 != target { print }' "$CUSTOM_FILE" > "$CUSTOM_FILE.tmp" && mv "$CUSTOM_FILE.tmp" "$CUSTOM_FILE"
}

validate_freq_values() {
    local value
    for value in "$@"; do
        case "$value" in ''|*[!0-9]*) return 1 ;; esac
    done
    return 0
}

refresh_service_config() {
    echo "$(date +%s)-$$-$RANDOM" > "$CONFIG_LOCK_FILE"
    echo "✅ 已通知后台服务刷新配置，实时生效"
}

select_cluster_freq() {
    local cluster_id="$1"
    local prompt="$2"
    local fallback="$3"
    eval "avail_freqs=\$CLUSTER_${cluster_id}_AVAIL_FREQS"
    eval "current_max=\$CLUSTER_${cluster_id}_MAX"
    [ -z "$fallback" ] && fallback="$current_max"
    if [ -z "$avail_freqs" ]; then
        echo "$fallback"
        return 0
    fi
    FREQ_ARRAY=$(echo "$avail_freqs" | tr ' ' '\n')
    FREQ_COUNT=$(echo "$FREQ_ARRAY" | wc -l | awk '{print $1}')
    echo "可选最大频率（从高到低）：" >&2
    echo "$FREQ_ARRAY" | awk '{printf "  %d. %s Hz (%.0f MHz)\n", NR, $1, $1/1000}' >&2
    echo "" >&2
    echo "$prompt" >&2
    read -r choice
    if [ -z "$choice" ]; then
        echo "$fallback"
        return 0
    fi
    choice=$(echo "$choice" | sed 's/[^0-9０-９]//g' | tr '０１２３４５６７８９' '0123456789')
    if [ -z "$choice" ] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$FREQ_COUNT" ]; then
        echo "$fallback"
        return 0
    fi
    echo "$FREQ_ARRAY" | sed -n "${choice}p"
    return 0
}

select_gpu_freq() {
    local prompt="$1"
    local fallback="$2"
    local avail_freqs="$GPU_AVAIL_FREQS"
    local current_max="$GPU_MAX"
    [ -z "$fallback" ] && fallback="$current_max"
    if [ -z "$avail_freqs" ]; then
        echo "$fallback"
        return 0
    fi
    FREQ_ARRAY=$(echo "$avail_freqs" | tr ' ' '\n')
    FREQ_COUNT=$(echo "$FREQ_ARRAY" | wc -l | awk '{print $1}')
    echo "可选GPU最大频率（从高到低）：" >&2
    echo "$FREQ_ARRAY" | awk '{printf "  %d. %s Hz (%.0f MHz)\n", NR, $1, $1/1000000}' >&2
    echo "" >&2
    echo "$prompt" >&2
    read -r choice
    if [ -z "$choice" ]; then
        echo "$fallback"
        return 0
    fi
    choice=$(echo "$choice" | sed 's/[^0-9０-９]//g' | tr '０１２３４５６７８９' '0123456789')
    if [ -z "$choice" ] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$FREQ_COUNT" ]; then
        echo "$fallback"
        return 0
    fi
    echo "$FREQ_ARRAY" | sed -n "${choice}p"
    return 0
}

show_custom_list() {
    echo "📌 当前自定义限频列表"
    echo "============================================="
    awk '!/^#/ && !/^$/' "$CUSTOM_FILE" | awk '{printf "%d %s\n", NR, $0}' > "$MODDIR/.tmp_custom_list"
    if [ ! -s "$MODDIR/.tmp_custom_list" ]; then
        echo "（空）"
    else
        while read line_num line_content; do
            pkg=$(echo "$line_content" | awk '{print $1}')
            c0=$(echo "$line_content" | awk '{print $2}')
            c1=$(echo "$line_content" | awk '{print $3}')
            c2=$(echo "$line_content" | awk '{print $4}')
            c3=$(echo "$line_content" | awk '{print $5}')
            gpu=$(echo "$line_content" | awk '{print $6}')
            comment=$(printf '%s\n' "$line_content" | sed 's/^[^#]*#//' | sed 's/^ //')
            echo "$line_num. 包名: $pkg"
            echo "   频率: 集群0:${c0}Hz 集群1:${c1}Hz 集群2:${c2}Hz 集群3:${c3}Hz GPU:${gpu}Hz"
            [ -n "$comment" ] && echo "   注释: $comment"
            echo "-------------------------"
        done < "$MODDIR/.tmp_custom_list"
    fi
    rm -f "$MODDIR/.tmp_custom_list"
    echo "============================================="
}

add_entry() {
    clear
    echo "📌 添加自定义限频游戏"
    echo "请输入游戏包名（例：com.tencent.tmgp.sgame）："
    read -r PKG
    [ -z "$PKG" ] && { echo "❌ 包名不能为空"; sleep 1; return; }
    if ! is_valid_pkg "$PKG"; then
        echo "❌ 包名格式无效，示例：com.example.game"
        sleep 1
        return
    fi
    if awk -v p="$PKG" '$1==p {found=1} END{exit !found}' "$CUSTOM_FILE"; then
        echo "❌ 该包名已存在，请先删除或修改"
        sleep 1
        return
    fi
    echo "请输入注释（可选，直接回车跳过）："
    read -r COMMENT
    echo ""
    echo "📌 开始设置各集群频率（直接回车使用日常默认频率）"
    echo "============================================="
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "cores=\$CLUSTER_${i}_CORES"
        eval "default_max=\$CLUSTER_${i}_MAX"
        echo "📌 集群$i（核心$cores） | 日常默认最大：$default_max Hz"
        selected_freq=$(select_cluster_freq $i "请选择集群$i最大频率的编号（直接回车使用默认）：")
        eval "C${i}_MAX=$selected_freq"
        echo "✅ 集群$i 已选择：$selected_freq Hz"
        echo ""
        i=$((i+1))
    done
    while [ $i -lt 4 ]; do
        eval "C${i}_MAX=0"
        i=$((i+1))
    done
    echo "📌 GPU | 日常默认最大：$GPU_MAX Hz"
    GPU_SELECTED=$(select_gpu_freq "请选择GPU最大频率的编号（直接回车使用默认）：")
    echo "✅ GPU 已选择：$GPU_SELECTED Hz"
    echo ""
    if ! validate_freq_values "$C0_MAX" "$C1_MAX" "$C2_MAX" "$C3_MAX" "$GPU_SELECTED"; then
        echo "❌ 频率值无效，已取消写入"
        sleep 1
        return
    fi
    CONFIG_LINE="$PKG $C0_MAX $C1_MAX $C2_MAX $C3_MAX $GPU_SELECTED"
    [ -n "$COMMENT" ] && CONFIG_LINE="$CONFIG_LINE #$COMMENT"
    echo "$CONFIG_LINE" >> "$CUSTOM_FILE"
    echo "✅ 自定义限频条目添加成功！"
    echo "配置行：$CONFIG_LINE"
    awk -v p="$PKG" 'BEGIN{OFS=" "} {line=$0; raw=$0; sub(/#.*/, "", raw); sub(/[[:space:]]*$/, "", raw); if (raw != p) print line}' "$GAME_LIST_FILE" > "$GAME_LIST_FILE.tmp" && mv "$GAME_LIST_FILE.tmp" "$GAME_LIST_FILE"
    echo "✅ 已自动从游戏解除限频白名单中删除该包名，彻底避免冲突"
    refresh_service_config
    write_operate_log "添加自定义限频：$CONFIG_LINE"
}

delete_entry() {
    clear
    show_custom_list
    echo "请输入要删除的条目序号（多个序号用空格分隔）："
    read -r LINE_NUMS
    [ -z "$LINE_NUMS" ] && { echo "❌ 序号不能为空"; sleep 1; return; }
    cp "$CUSTOM_FILE" "$CUSTOM_FILE.bak"
    DEL_COUNT=0
    awk '!/^#/ && !/^$/' "$CUSTOM_FILE" | awk '{printf "%d %s\n", NR, $0}' > "$MODDIR/.tmp_del_map"
    for LINE in $(echo "$LINE_NUMS" | tr ' ' '\n' | sort -nr); do
        LINE=$(echo "$LINE" | sed 's/[^0-9]//g')
        if [ -z "$LINE" ]; then
            echo "❌ 无效序号，跳过"
            continue
        fi
        LINE_CONTENT=$(grep "^$LINE " "$MODDIR/.tmp_del_map" | cut -d ' ' -f2-)
        if [ -z "$LINE_CONTENT" ]; then
            echo "❌ 序号$LINE 不存在"
            continue
        fi
        remove_custom_line "$LINE_CONTENT"
        echo "✅ 已删除：$LINE_CONTENT"
        DEL_COUNT=$((DEL_COUNT+1))
    done
    rm -f "$MODDIR/.tmp_del_map"
    echo ""
    echo "删除完成，共删除 $DEL_COUNT 个条目"
    refresh_service_config
    write_operate_log "删除自定义限频条目，共 $DEL_COUNT 个"
}

modify_entry() {
    clear
    show_custom_list
    echo "请输入要修改的条目序号："
    read -r LINE
    [ -z "$LINE" ] && { echo "❌ 序号不能为空"; sleep 1; return; }
    LINE=$(echo "$LINE" | sed 's/[^0-9]//g')
    awk '!/^#/ && !/^$/' "$CUSTOM_FILE" | awk '{printf "%d %s\n", NR, $0}' > "$MODDIR/.tmp_mod_map"
    LINE_CONTENT=$(grep "^$LINE " "$MODDIR/.tmp_mod_map" | cut -d ' ' -f2-)
    rm -f "$MODDIR/.tmp_mod_map"
    [ -z "$LINE_CONTENT" ] && { echo "❌ 序号不存在"; sleep 1; return; }
    OLD_LINE="$LINE_CONTENT"
    OLD_PKG=$(echo "$LINE_CONTENT" | awk '{print $1}')
    OLD_C0=$(echo "$LINE_CONTENT" | awk '{print $2}')
    OLD_C1=$(echo "$LINE_CONTENT" | awk '{print $3}')
    OLD_C2=$(echo "$LINE_CONTENT" | awk '{print $4}')
    OLD_C3=$(echo "$LINE_CONTENT" | awk '{print $5}')
    OLD_GPU=$(echo "$LINE_CONTENT" | awk '{print $6}')
    OLD_COMMENT=$(printf '%s\n' "$LINE_CONTENT" | sed 's/^[^#]*#//' | sed 's/^ //')
    echo "📌 当前配置："
    echo "包名：$OLD_PKG"
    echo "频率：集群0:${OLD_C0}Hz 集群1:${OLD_C1}Hz 集群2:${OLD_C2}Hz 集群3:${OLD_C3}Hz GPU:${OLD_GPU}Hz"
    [ -n "$OLD_COMMENT" ] && echo "注释：$OLD_COMMENT"
    echo "============================================="
    echo "是否修改包名？(y/n，默认n)："
    read -r CHANGE_PKG
    if [ "$CHANGE_PKG" = "y" ] || [ "$CHANGE_PKG" = "Y" ]; then
        echo "请输入新包名："
        read -r NEW_PKG
        [ -z "$NEW_PKG" ] && NEW_PKG="$OLD_PKG"
    else
        NEW_PKG="$OLD_PKG"
    fi
    echo "是否修改注释？(y/n，默认n)："
    read -r CHANGE_COMMENT
    if [ "$CHANGE_COMMENT" = "y" ] || [ "$CHANGE_COMMENT" = "Y" ]; then
        echo "请输入新注释（直接回车清空）："
        read -r NEW_COMMENT
    else
        NEW_COMMENT="$OLD_COMMENT"
    fi
    echo "是否修改频率配置？(y/n，默认n)："
    read -r CHANGE_FREQ
    if [ "$CHANGE_FREQ" = "y" ] || [ "$CHANGE_FREQ" = "Y" ]; then
        echo ""
        echo "📌 开始重新设置各集群频率（直接回车保持原有值）"
        echo "============================================="
        i=0
        while [ $i -lt $CLUSTER_COUNT ]; do
            eval "cores=\$CLUSTER_${i}_CORES"
            eval "old_val=\$OLD_C$i"
            echo "📌 集群$i（核心$cores） | 当前最大：$old_val Hz"
            selected_freq=$(select_cluster_freq "$i" "请选择集群$i最大频率的编号（直接回车保持原有）：" "$old_val")
            eval "NEW_C$i=$selected_freq"
            echo "✅ 集群$i 已设置：$selected_freq Hz"
            echo ""
            i=$((i+1))
        done
        while [ $i -lt 4 ]; do
            eval "NEW_C$i=\$OLD_C$i"
            i=$((i+1))
        done
        echo "📌 GPU | 当前最大：$OLD_GPU Hz"
        NEW_GPU=$(select_gpu_freq "请选择GPU最大频率的编号（直接回车保持原有）：" "$OLD_GPU")
        echo "✅ GPU 已设置：$NEW_GPU Hz"
    else
        NEW_C0=$OLD_C0
        NEW_C1=$OLD_C1
        NEW_C2=$OLD_C2
        NEW_C3=$OLD_C3
        NEW_GPU=$OLD_GPU
    fi
    if ! is_valid_pkg "$NEW_PKG"; then
        echo "❌ 新包名格式无效，示例：com.example.game"
        sleep 1
        return
    fi
    if [ "$NEW_PKG" != "$OLD_PKG" ] && awk -v p="$NEW_PKG" '$1==p {found=1} END{exit !found}' "$CUSTOM_FILE"; then
        echo "❌ 包名 $NEW_PKG 已存在，请先删除"
        sleep 1
        return
    fi
    if ! validate_freq_values "$NEW_C0" "$NEW_C1" "$NEW_C2" "$NEW_C3" "$NEW_GPU"; then
        echo "❌ 频率值无效，已取消写入"
        sleep 1
        return
    fi
    NEW_LINE="$NEW_PKG $NEW_C0 $NEW_C1 $NEW_C2 $NEW_C3 $NEW_GPU"
    [ -n "$NEW_COMMENT" ] && NEW_LINE="$NEW_LINE #$NEW_COMMENT"
    remove_custom_line "$LINE_CONTENT"
    echo "$NEW_LINE" >> "$CUSTOM_FILE"
    echo ""
    echo "✅ 已更新为：$NEW_LINE"
    awk -v p="$NEW_PKG" 'BEGIN{OFS=" "} {line=$0; raw=$0; sub(/#.*/, "", raw); sub(/[[:space:]]*$/, "", raw); if (raw != p) print line}' "$GAME_LIST_FILE" > "$GAME_LIST_FILE.tmp" && mv "$GAME_LIST_FILE.tmp" "$GAME_LIST_FILE"
    echo "✅ 已自动从游戏解除限频白名单中删除该包名，彻底避免冲突"
    refresh_service_config
    write_operate_log "修改自定义限频：$OLD_LINE -> $NEW_LINE"
}

import_from_game_list() {
    clear
    echo "📌 从游戏解除限频白名单导入"
    echo "提示：导入后将自动从白名单删除该包名，避免冲突"
    echo "============================================="
    local tmpfile="$MODDIR/.game_import.tmp"
    > "$tmpfile"
    local display_idx=1
    local raw_line=0
    while read line; do
        raw_line=$((raw_line+1))
        pkg=$(echo "$line" | sed 's/#.*//; s/[[:space:]]*$//')
        [ -z "$pkg" ] && continue
        if awk -v p="$pkg" '$1==p {found=1} END{exit !found}' "$CUSTOM_FILE"; then
            continue
        fi
        printf "%d. %s\n" $display_idx "$line"
        echo "$display_idx $raw_line $pkg $line" >> "$tmpfile"
        display_idx=$((display_idx+1))
    done < "$GAME_LIST_FILE"
    echo "============================================="
    if [ $display_idx -eq 1 ]; then
        echo "❌ 没有可导入的包名（白名单为空或全部已导入）"
        rm -f "$tmpfile"
        sleep 2
        return
    fi
    echo "请输入要导入的游戏序号（单个序号）："
    read -r num
    if [ -z "$num" ]; then
        echo "❌ 序号不能为空"
        rm -f "$tmpfile"
        sleep 1
        return
    fi
    num=$(echo "$num" | sed 's/[^0-9０-９]//g' | tr '０１２３４５６７８９' '0123456789')
    if [ -z "$num" ] || [ $num -lt 1 ] || [ $num -ge $display_idx ]; then
        echo "❌ 无效序号"
        rm -f "$tmpfile"
        sleep 1
        return
    fi
    local line_info=$(grep "^$num " "$tmpfile")
    local raw_line=$(echo "$line_info" | awk '{print $2}')
    local pkg=$(echo "$line_info" | awk '{print $3}')
    local original_line=$(echo "$line_info" | cut -d ' ' -f4-)
    local comment=$(printf '%s\n' "$original_line" | sed 's/^[^#]*#//' | sed 's/^ //')
    rm -f "$tmpfile"
    echo ""
    echo "✅ 已选择：$original_line"
    [ -n "$comment" ] && echo "注释：$comment"
    echo ""
    echo "📌 开始设置该游戏的限频参数（直接回车使用日常默认频率）"
    echo "============================================="
    i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "cores=\$CLUSTER_${i}_CORES"
        eval "default_max=\$CLUSTER_${i}_MAX"
        echo "📌 集群$i（核心$cores） | 日常默认最大：$default_max Hz"
        selected_freq=$(select_cluster_freq $i "请选择集群$i最大频率的编号（直接回车使用默认）：")
        eval "C${i}_MAX=$selected_freq"
        echo "✅ 集群$i 已选择：$selected_freq Hz"
        echo ""
        i=$((i+1))
    done
    while [ $i -lt 4 ]; do
        eval "C${i}_MAX=0"
        i=$((i+1))
    done
    echo "📌 GPU | 日常默认最大：$GPU_MAX Hz"
    GPU_SELECTED=$(select_gpu_freq "请选择GPU最大频率的编号（直接回车使用默认）：")
    echo "✅ GPU 已选择：$GPU_SELECTED Hz"
    echo ""
    CONFIG_LINE="$pkg $C0_MAX $C1_MAX $C2_MAX $C3_MAX $GPU_SELECTED"
    [ -n "$comment" ] && CONFIG_LINE="$CONFIG_LINE #$comment"
    echo "$CONFIG_LINE" >> "$CUSTOM_FILE"
    sed -i "${raw_line}d" "$GAME_LIST_FILE"
    echo "✅ 导入成功！已从白名单移除并添加至自定义限频"
    echo "配置行：$CONFIG_LINE"
    refresh_service_config
    write_operate_log "从白名单导入自定义限频：$CONFIG_LINE"
}

main_menu() {
    clear
    echo "============================================="
    echo "  自定义游戏限频工具 | 原生调度无干扰版"
    echo "============================================="
    echo "1. 查看当前自定义限频列表"
    echo "2. 手动添加自定义限频游戏"
    echo "3. 删除指定自定义限频条目"
    echo "4. 修改指定自定义限频条目"
    echo "5. 清空所有自定义限频条目"
    echo "6. 从游戏解除限频白名单导入"
    echo "7. 退出工具"
    echo "============================================="
    echo "当前自定义条目数量：$(grep -v "^#" "$CUSTOM_FILE" | tr -d '\r' | sed 's/[[:space:]]*$//' | grep -v "^$" | wc -l | awk '{print $1}') 个"
    echo "请输入选项数字："
    read -r MENU_CHOICE
    case $MENU_CHOICE in
        1)
            clear
            show_custom_list
            ;;
        2)
            clear
            add_entry
            ;;
        3)
            clear
            delete_entry
            ;;
        4)
            clear
            modify_entry
            ;;
        5)
            clear
            echo "⚠️  确认清空所有自定义限频条目？输入 yes 确认："
            read -r CONFIRM
            if [ "$CONFIRM" = "yes" ]; then
                head -n 5 "$CUSTOM_FILE" | grep "^#" > "$CUSTOM_FILE.tmp"
                mv "$CUSTOM_FILE.tmp" "$CUSTOM_FILE"
                echo "✅ 已清空所有自定义限频条目"
                refresh_service_config
                write_operate_log "清空自定义限频列表"
            else
                echo "ℹ️  操作已取消"
            fi
            ;;
        6)
            clear
            import_from_game_list
            ;;
        7)
            echo "✅ 退出工具"
            exit 0
            ;;
        *)
            echo "❌ 无效选项"
            sleep 2
            ;;
    esac
    echo ""
    echo "按回车键返回主菜单"
    read -r
    main_menu
}
main_menu
EOF

    ui_print "✅ 4个核心工具脚本生成完成，原生调度无干扰优化"
}

ui_print "============================================="
ui_print "  $MODULE_NAME $MODULE_VERSION"
ui_print "============================================="
ui_print "正在生成全局配置与硬件频率缓存..."
generate_config
ui_print "正在生成工具脚本..."
generate_tools
ui_print "正在设置文件权限..."

set_perm $MODPATH/【1.频率管理工具】.sh 0 0 0755
set_perm $MODPATH/【2.全功能校验工具】.sh 0 0 0755
set_perm $MODPATH/【3.游戏包名管理工具】.sh 0 0 0755
set_perm $MODPATH/【4.自定义游戏限频工具】.sh 0 0 0755
set_perm $MODPATH/service.sh 0 0 0755
set_perm $MODPATH/post-fs-data.sh 0 0 0755
set_perm $MODPATH/customize.sh 0 0 0755
