#!/system/bin/sh
MODDIR=${0%/*}
# v14.1：移除模块名变量 —— 运行日志不再携带「[JZzz【日常游戏 动态限频 最终完全体v14.1】]」模块名前缀
#           （版本名残留一并清理），日志格式统一为「[时间] [SERVICE] 内容」。
LOG_FILE="$MODDIR/运行日志.log"
STATE_FILE="$MODDIR/current_state"
UNLOCK_PREV_FILE="$MODDIR/unlock_prev_state"
CONFIG_LOCK_FILE="$MODDIR/config_update.lock"
PID_FILE="$MODDIR/service.pid"
MODULE_PROP="$MODDIR/module.prop"
CHECK_INTERVAL=2
# 前台切换仍保持 2 秒响应。频率和调度节点的一致性复核降低频率，避免常驻 shell
# 每轮重复扫描 sysfs。状态切换和配置更新仍会立即写入目标值。
SYSFS_VERIFY_INTERVAL=5
SYSFS_VERIFY_TURNS=0
SUPPRESS_MAX_VERIFY_TURNS=0
SUPPRESS_RATE_VERIFY_TURNS=0
SUPPRESS_SAMPLE_LAST_TURN=-1
SUPPRESS_SAMPLE_UPTIME=999
SUPPRESS_SAMPLE_LOADAVG=0
SUPPRESS_SAMPLE_CURFREQ=0
SUPPRESS_SAMPLE_INTERVAL=2
FREQ_CHMOD_NODES=" "
CPU_COUNT=""
CPU_PATH_CACHE_READY=0

# 兼容仅提供 policyN/cpufreq 的内核。优先使用 cpuN/cpufreq，找不到时按
# related_cpus / affected_cpus 解析对应 policy，避免安装阶段能探测、运行阶段却写不到节点。
cpu_policy_path() {
    local core="$1" p list token lo hi cached=""
    case "$core" in ''|*[!0-9]*) return 1 ;; esac
    eval "cached=\${CPU_POLICY_PATH_${core}:-}"
    if [ -n "$cached" ] && [ -d "$cached" ]; then
        echo "$cached"
        return 0
    fi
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

# 安装阶段已经把每个集群的 cpufreq policy 路径写入 hardware_freqs.conf。
# 启动时将其映射到集群内的核心，运行中避免反复读取 related_cpus / affected_cpus。
cache_cpu_policy_paths() {
    local i=0 core cores cached path
    while [ "$i" -lt "${CLUSTER_COUNT:-0}" ]; do
        eval "cores=\${CLUSTER_${i}_CORES:-}"
        # 每个核心单独解析一次，避免把同频但不同 policy 的集群错误合并。
        # 安装时缓存的 CLUSTER_i_CPU_PATH 仍可作为首核心的快速路径。
        eval "cached=\${CLUSTER_${i}_CPU_PATH:-}"
        for core in $cores; do
            case "$core" in
                ''|*[!0-9]*) continue ;;
            esac
            if [ -n "$cached" ] && [ -d "$cached" ] && [ "$core" = "$(echo "$cores" | awk '{print $1}')" ]; then
                path="$cached"
            else
                path=$(cpu_policy_path "$core" 2>/dev/null)
            fi
            [ -n "$path" ] && eval "CPU_POLICY_PATH_${core}=\$path"
        done
        i=$((i+1))
    done
    CPU_PATH_CACHE_READY=1
}


# 避免上次开机留下的 PID 被其他应用复用。可用时用内核锁消除并发启动窗口。
if command -v flock >/dev/null 2>&1; then
    exec 9>"$MODDIR/service.lock"
    flock -n 9 || exit 0
elif [ -s "$PID_FILE" ]; then
    read -r old_pid < "$PID_FILE"
    case "$old_pid" in
        ''|*[!0-9]*) ;;
        *) [ "$old_pid" != "$$" ] && [ -r "/proc/$old_pid/cmdline" ] &&
           tr '\0' '\n' < "/proc/$old_pid/cmdline" | grep -Fxq "$MODDIR/frequency.sh" && exit 0 ;;
    esac
fi
echo $$ > "$PID_FILE"

get_timestamp() {
    local year=$(date +%Y 2>/dev/null)
    if [ -z "$year" ] || [ "$year" -le 2000 ]; then
        echo "时间未同步"
    else
        date '+%Y-%m-%d %H:%M:%S'
    fi
}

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

    case "$FREQ_CHMOD_NODES" in
        *" $node_path "*) ;;
        *)
            chmod 644 "$node_path" 2>/dev/null
            FREQ_CHMOD_NODES="$FREQ_CHMOD_NODES$node_path "
            ;;
    esac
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

write_service_log() {
    # v14.1：日志行不再带模块名前缀，统一为「[时间] [SERVICE] 内容」
    echo "[$(get_timestamp)] [SERVICE] $1" >> "$LOG_FILE"
}

# v14.1：回写 module.conf 单键（v14.1：自动回均衡联动已回退，本函数当前无调用，保留备查）
conf_set_key() {
    local _k="$1" _v="$2" _f="$MODDIR/module.conf"
    [ -f "$_f" ] || return 0
    if grep -q "^${_k}=" "$_f" 2>/dev/null; then
        sed -i "s|^${_k}=.*|${_k}=${_v}|" "$_f" 2>/dev/null
    else
        printf '%s=%s\n' "$_k" "$_v" >> "$_f" 2>/dev/null
    fi
}

# v14.1：日用档各集群频率摘要（运行日志埋点用）
freq_summary() {
    local _i=0 _s=""
    while [ $_i -lt "${CLUSTER_COUNT:-0}" ]; do
        eval "_mx=\$CLUSTER_${_i}_MAX"
        eval "_mn=\$CLUSTER_${_i}_MIN"
        case "$_mx" in ''|*[!0-9]*) _mx=0 ;; esac
        case "$_mn" in ''|*[!0-9]*) _mn=0 ;; esac
        _s="${_s}集群${_i}[最高${_mx}Hz/最低${_mn}Hz] "
        _i=$((_i+1))
    done
    echo "$_s"
}

# v14.1：日用档是否已设最低频率（v14.1：自动回均衡联动已回退，本函数当前无调用，保留备查）
suppress_min_set() {
    local _i=0
    while [ $_i -lt "${CLUSTER_COUNT:-0}" ]; do
        eval "_mn=\$CLUSTER_${_i}_MIN"
        case "$_mn" in ''|*[!0-9]*) _mn=0 ;; esac
        [ "$_mn" -gt 0 ] && return 0
        _i=$((_i+1))
    done
    return 1
}

load_config() {
    [ -f "$MODDIR/module.conf" ] && . "$MODDIR/module.conf"
    [ -f "$MODDIR/hardware_freqs.conf" ] && . "$MODDIR/hardware_freqs.conf"
    [ "$CPU_PATH_CACHE_READY" = "0" ] && cache_cpu_policy_paths
    if [ -z "$CPU_COUNT" ]; then
        CPU_COUNT=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
        case "$CPU_COUNT" in ''|*[!0-9]*|0) CPU_COUNT=1 ;; esac
    fi
    # v14.1（D5 修复）：白名单缓存容错 —— clean 文件缺失或去空行为 0 时，回退原始 game_list.conf 现场重建
    # v14.1（D5+ 加固）：统一剔除 CR —— Windows/MTP/第三方编辑器写入的 CRLF 列表会让
    # 每个包名带上 \r，导致 case 精确匹配整体失效（白名单永久不触发）
    GAME_PKGS=$(cat "$MODDIR/game_list_clean.conf" 2>/dev/null | tr -d '\r' | tr '\n' ' ')
    GAME_PKGS=$(echo "$GAME_PKGS" | tr -s ' ')
    if [ -z "$(echo "$GAME_PKGS" | tr -d ' ')" ]; then
        GAME_PKGS=""
        if [ -f "$MODDIR/game_list.conf" ]; then
            local _rebuild=""
            _rebuild=$(sed 's/#.*//; s/[[:space:]]*$//' "$MODDIR/game_list.conf" 2>/dev/null | tr -d '\r' | grep -v '^$' | sort -u)
            if [ -n "$_rebuild" ]; then
                printf '%s\n' "$_rebuild" > "$MODDIR/game_list_clean.conf" 2>/dev/null
                GAME_PKGS=$(echo "$_rebuild" | tr '\n' ' ')
                write_service_log "白名单缓存缺失或为空，已由 game_list.conf 现场重建（$(echo "$_rebuild" | wc -l) 条）"
            fi
        fi
    fi
    # v14.1：自定义条目解析加固 —— 剔除 CR 与行尾空白后再去掉空行，避免「仅 CR / 仅空白」的行被当成有效条目
    CUSTOM_CONFIG=$(grep -v "^#" "$MODDIR/game_custom.conf" 2>/dev/null | tr -d '\r' | sed 's/[[:space:]]*$//' | grep -v "^$")
    # v14.1：【修复】自定义条目数空列表误计为 1 条
    #   根因：原实现用 `echo "$CUSTOM_CONFIG" | wc -l` 统计，空列表时 CUSTOM_CONFIG 为空字符串，
    #         但 echo 仍会输出一个换行，wc -l 因此计为 1 → 日志/页面在自定义列表为空时显示「1 条」。
    #   修复：改用 grep -c 直接统计「含非空白字符的行」，空串（仅一个换行）计为 0；
    #         同时 CUSTOM_CONFIG 已在上一步滤除 CR 与行尾空白，末尾换行 / 空白行不再影响计数。
    CUSTOM_COUNT=$(printf '%s\n' "$CUSTOM_CONFIG" | grep -c '[^[:space:]]' 2>/dev/null)
    case "$CUSTOM_COUNT" in ''|*[!0-9]*) CUSTOM_COUNT=0 ;; esac
    CUSTOM_PKGS=$(printf '%s\n' "$CUSTOM_CONFIG" | awk 'NF {print $1}' | tr '\n' ' ')
    CONFIG_LAST_MODIFY=$(cat "$CONFIG_LOCK_FILE" 2>/dev/null)
    # v14.1：后台判定节奏（module.conf 可覆盖，非法值回落默认）
    case "$GAME_RECHECK_TURNS" in ''|*[!0-9]*) GAME_RECHECK_TURNS=15 ;; esac
    [ "$GAME_RECHECK_TURNS" -lt 1 ] && GAME_RECHECK_TURNS=15
    case "$GAME_EXIT_CONFIRM" in ''|*[!0-9]*) GAME_EXIT_CONFIRM=2 ;; esac
    [ "$GAME_EXIT_CONFIRM" -lt 1 ] && GAME_EXIT_CONFIRM=2
    # v14.1/v14.1：性能压制（仅与调度器页四个调度模式互斥，仅 CPU）—— 开关与参数容错，非法值一律回落默认
    [ "$PERF_SUPPRESS" = "1" ] || PERF_SUPPRESS=0
    case "$SUPPRESS_LOAD_LOW" in ''|*[!0-9]*) SUPPRESS_LOAD_LOW=30 ;; esac
    case "$SUPPRESS_LOAD_MID" in ''|*[!0-9]*) SUPPRESS_LOAD_MID=60 ;; esac
    case "$SUPPRESS_LOW_RATIO" in ''|*[!0-9]*) SUPPRESS_LOW_RATIO=60 ;; esac
    case "$SUPPRESS_MID_RATIO" in ''|*[!0-9]*) SUPPRESS_MID_RATIO=80 ;; esac
    case "$SUPPRESS_SWEET_FREQ" in ''|*[!0-9]*) SUPPRESS_SWEET_FREQ="" ;; esac
    # v14.1：留存「用户显式配置」的甜点地板（空=自动）；自动地板随当前模式压制基准联动重算，见 apply_suppress
    SUPPRESS_SWEET_CFG="$SUPPRESS_SWEET_FREQ"
    [ "$SUPPRESS_LOAD_LOW" -gt 99 ] && SUPPRESS_LOAD_LOW=99
    [ "$SUPPRESS_LOAD_MID" -le "$SUPPRESS_LOAD_LOW" ] && SUPPRESS_LOAD_MID=$((SUPPRESS_LOAD_LOW + 1))
    [ "$SUPPRESS_LOW_RATIO" -gt 100 ] && SUPPRESS_LOW_RATIO=100
    [ "$SUPPRESS_MID_RATIO" -gt 100 ] && SUPPRESS_MID_RATIO=100
    [ "$SUPPRESS_MID_RATIO" -lt "$SUPPRESS_LOW_RATIO" ] && SUPPRESS_MID_RATIO="$SUPPRESS_LOW_RATIO"
    # v14.1：压制生效期间的提频速率软化（借鉴若晴 v4.2，只调 rate_limit，不做任何控核）
    case "$SUPPRESS_RATE_EN" in 0|1) ;; *) SUPPRESS_RATE_EN=1 ;; esac
    case "$SUPPRESS_UP_RATE" in ''|*[!0-9]*) SUPPRESS_UP_RATE=1000 ;; esac
    case "$SUPPRESS_DOWN_RATE" in ''|*[!0-9]*) SUPPRESS_DOWN_RATE=500 ;; esac
    [ "$SUPPRESS_UP_RATE" -gt 50000 ] && SUPPRESS_UP_RATE=50000
    [ "$SUPPRESS_DOWN_RATE" -gt 100000 ] && SUPPRESS_DOWN_RATE=100000
    write_service_log "已重新加载配置，白名单条目数：$(echo "$GAME_PKGS" | wc -w)，自定义条目数：$CUSTOM_COUNT"
    # v14.1：白名单增删埋点（条目数变化单独记一条，便于运行日志追溯）
    local _game_cnt=$(echo "$GAME_PKGS" | wc -w)
    if [ "$GAME_PKGS_LAST_COUNT" != "0" ] && [ "$_game_cnt" != "$GAME_PKGS_LAST_COUNT" ]; then
        write_service_log "白名单已更新：${_game_cnt} 条（原 ${GAME_PKGS_LAST_COUNT} 条）"
    fi
    GAME_PKGS_LAST_COUNT="$_game_cnt"
}

update_description() {
    local mode_text="$1"
    local prop_file="$MODULE_PROP"
    local new_desc="description=线程优化 · $mode_text"
    [ -f "$prop_file" ] || return 1
    grep -v '^description=' "$prop_file" > "$prop_file.tmp"
    echo "$new_desc" >> "$prop_file.tmp"
    mv "$prop_file.tmp" "$prop_file"
    chmod 644 "$prop_file"
}

LAST_CLEAN_TIME=0
LAST_LOG_CHECK_TURN=0
MAX_LOG_SIZE=$((10 * 1024 * 1024))
clean_logs() {
    local log_file="$LOG_FILE"
    [ ! -f "$log_file" ] && return
    if [ "${LOOP_TURNS:-0}" -gt 0 ]; then
        [ $((LOOP_TURNS - LAST_LOG_CHECK_TURN)) -lt 30 ] && return
        LAST_LOG_CHECK_TURN="$LOOP_TURNS"
    fi
    local now=$(date +%s 2>/dev/null)
    local min_interval=600
    if [ -z "$now" ] || [ "$now" -le 0 ]; then
        return
    fi
    [ $((now - LAST_CLEAN_TIME)) -lt $min_interval ] && return
    LAST_CLEAN_TIME=$now
    local current_size=$(wc -c < "$log_file" 2>/dev/null)
    if [ -z "$current_size" ] || [ "$current_size" -lt $MAX_LOG_SIZE ]; then
        return
    fi
    > "$log_file"
}

get_nearest_freq() {
    local cluster_id="$1"
    local target="$2"
    eval "avail_freqs=\$CLUSTER_${cluster_id}_AVAIL_FREQS"
    if [ -z "$avail_freqs" ]; then
        echo "$target"
        return
    fi
    local best=0 lowest=0 freq
    for freq in $avail_freqs; do
        case "$freq" in ''|*[!0-9]*|0) continue ;; esac
        if [ "$lowest" -eq 0 ] || [ "$freq" -lt "$lowest" ]; then lowest=$freq; fi
        if [ "$freq" -le "$target" ] && [ "$freq" -gt "$best" ]; then best=$freq; fi
    done
    [ "$best" -gt 0 ] || best=$lowest
    [ "$best" -gt 0 ] || best=$target
    echo "$best"
}

write_cluster_min() {
    local cid="$1"
    local cores=""
    local CPU_PATH="" core path written=" " v
    eval "target_min=\$CLUSTER_${cid}_MIN"
    eval "cores=\$CLUSTER_${cid}_CORES"
    # v14.1：最低频率 0 / 空 = 无限制 —— 交回本核原厂最低（cpuinfo_min_freq）；档位与单值选择路径均不产生最小值
    case "$target_min" in ''|*[!0-9]*) target_min=0 ;; esac
    for core in $cores; do
        path=$(cpu_policy_path "$core" 2>/dev/null)
        [ -n "$path" ] || continue
        case "$written" in *" $path "*) continue ;; esac
        written="$written$path "
        v="$target_min"
        if [ "$v" -le 0 ]; then
            v=$(cat "$path/cpuinfo_min_freq" 2>/dev/null)
            [ -z "$v" ] && continue
        fi
        write_freq_with_verify "$path/scaling_min_freq" "$v"
    done
}

release_cluster_min() {
    local cores="$1" core path written=" " v
    for core in $cores; do
        path=$(cpu_policy_path "$core" 2>/dev/null)
        [ -n "$path" ] || continue
        case "$written" in *" $path "*) continue ;; esac
        written="$written$path "
        v=$(cat "$path/cpuinfo_min_freq" 2>/dev/null)
        [ -z "$v" ] && v=0
        write_freq_with_verify "$path/scaling_min_freq" "$v"
    done
}

# 对一个集群的所有核心写入一次每个唯一 policy，兼容同频但分属多个 policy 的设备。
write_cpu_nodes_for_cores() {
    local cores="$1" node="$2" value="$3" core path written=" "
    for core in $cores; do
        path=$(cpu_policy_path "$core" 2>/dev/null)
        [ -n "$path" ] || continue
        case "$written" in
            *" $path "*) continue ;;
        esac
        written="$written$path "
        write_freq_with_verify "$path/$node" "$value"
    done
}

write_cluster_cpu_node() {
    local cid="$1" node="$2" value="$3" cores=""
    eval "cores=\${CLUSTER_${cid}_CORES:-}"
    [ -n "$cores" ] && write_cpu_nodes_for_cores "$cores" "$node" "$value"
}

write_sched_node() {
    local spath="$1"
    local sup="$2"
    local sdown="$3"
    case "$sup" in ''|*[!0-9]*) sup=0 ;; esac
    case "$sdown" in ''|*[!0-9]*) sdown=0 ;; esac
    case "$SCHED_PARAM_MODE" in
        dual)
            write_freq_with_verify "$spath/up_rate_limit_us" "$sup"
            write_freq_with_verify "$spath/down_rate_limit_us" "$sdown"
            ;;
        single)
            local sv="$sup"
            [ "$sdown" -gt "$sv" ] && sv="$sdown"
            write_freq_with_verify "$spath/rate_limit_us" "$sv"
            ;;
    esac
    return 0
}

# ==================== v14.1：性能压制（仅 CPU，纯脚本实现）====================
# 参考「若晴官调限频 v4.2」的相近思路，用 JZzz 自身脚本实现，不引入任何第三方二进制：
#   按「负载估计 → 阶梯限速」动态压制最高性能集群的 CPU 最高频率，抑制激进升频以换取功耗与温控收益。
#   约束：① 只作用于 CPU，不涉及 GPU；② 在日常限频档（state=normal）与游戏白名单期（state=game）且开关为 1 时生效，
#         自定义 / 解除模式运行时自动放开（挂起），不改动保存的开关值；
#         ③ 开机首分钟、以及前台包切换后 10s 内不压制（冷启动放行）；
#         ④ 任何写入均钳制在 [本核原厂最低, 当前模式压制基准] 安全区间（normal=日用档上限 / game=游戏档上限）；
#         ⑤ 压制生效时调度器 rate_limit 由「提频速率软化」接管（见 suppress_rate_sync）：
#            借鉴若晴 v4.2 思路，把 up/down_rate_limit_us 从原厂 0/0 放慢（默认 1000/500），
#            让频率在被压低的最高频以内平缓爬升；明确不引入任何控核 / 抬核数 / 抬下限做法。
# v14.1：本节实现与 v14.1 完全一致（loadavg 占比 与 大核瞬时频率占比 取大；低<30→×60%、中<60→×80%、高≥60 放行；甜点地板自动取当前模式上限 65%：normal=日用档上限 / game=游戏档上限）
# v14.1：在 v14.1 基础上叠加「提频速率软化」（SUPPRESS_RATE_EN / UP_RATE / DOWN_RATE）
SUPPRESS_STATE_FILE="$MODDIR/suppress_state"
SUPPRESS_PKG_LAST=""
SUPPRESS_PKG_CHANGE_TURN=-999
SUPPRESS_LAST_LEVEL=""
SUPPRESS_LAST_TARGET=""
# v14.1：自动甜点地板所用的压制基准（用于识别 normal ↔ game 基准切换并重算地板）
SUPPRESS_SWEET_AUTO_BASE=""
# v14.1：用户显式配置的甜点地板（空 = 自动，按当前模式压制基准的 65% 计算）
SUPPRESS_SWEET_CFG=""
# v14.1：提频速率软化当前是否已写入（0=当前为原厂值 / 1=当前为软化值）
SUPPRESS_RATE_ACTIVE=0
# v14.1：调度参数补写日志节流时间戳（避免节点拒写时刷满运行日志）
SUPPRESS_RESYNC_LOG_TS=0
GAME_PKGS_LAST_COUNT=0

suppress_write_state() {
    printf 'PERF_SUPPRESS=%s LEVEL=%s TARGET=%s\n' "$1" "${2:-off}" "${3:-0}" > "$SUPPRESS_STATE_FILE" 2>/dev/null
}

# 压制目标收敛到该集群可用频点（就近向下取频点；取不到有效频点时回落给定值）
suppress_pick_freq() {
    local cid="$1"
    local target="$2"
    local f=$(get_nearest_freq "$cid" "$target" 2>/dev/null)
    case "$f" in ''|*[!0-9]*) f=0 ;; esac
    [ "$f" -le 0 ] && f="$target"
    echo "$f"
}

# 开启前置条件校验（与 WebUI 置灰条件严格一致）：
#   ① 日用档各集群最低频率全为 0（未设最低频率）；② 游戏白名单档已选中默认档位之一
suppress_precheck_ok() {
    local i=0
    while [ $i -lt "$CLUSTER_COUNT" ]; do
        eval "cmin=\$CLUSTER_${i}_MIN"
        case "$cmin" in ''|*[!0-9]*) cmin=0 ;; esac
        [ "$cmin" -gt 0 ] && return 1
        i=$((i+1))
    done
    case "$(echo "$TIER_GAME_MODE" | tr -d '\r' | tr -d ' ')" in
        powersave|balance|performance|fast) return 0 ;;
        *) return 1 ;;
    esac
}

# 放开压制：把各集群上限恢复为「该模式应有的设定值」（normal → 日用档 CLUSTER_x_MAX；
#   game → 游戏白名单档 CLUSTER_x_GAME_MAX；对应档位未设 = 原厂最高），避免残留压制值。
# v14.1：新增可选参数 $1 = 目标模式（normal|game），省略时按当前 STATE_FILE 判定 ——
#   退出游戏期必须回游戏白名单档上限，不得把日用档上限残留在游戏期（反之亦然）。
suppress_release_cpu() {
    local _rmode="$1"
    [ -z "$_rmode" ] && _rmode=$(cat "$STATE_FILE" 2>/dev/null)
    local i=0
    while [ $i -lt "$CLUSTER_COUNT" ]; do
        eval "cores=\$CLUSTER_${i}_CORES"
        if [ "$_rmode" = "game" ]; then
            eval "tmax=\$CLUSTER_${i}_GAME_MAX"
        else
            eval "tmax=\$CLUSTER_${i}_MAX"
        fi
        case "$tmax" in ''|*[!0-9]*) tmax=0 ;; esac
        local fcore=$(echo "$cores" | awk '{print $1}')
        if [ -n "$fcore" ]; then
            eval "local fpath=\${CLUSTER_${i}_CPU_PATH:-}"
            [ -n "$fpath" ] || fpath=$(cpu_policy_path "$fcore")
            if [ "$tmax" -le 0 ]; then
                tmax=$(cat "$fpath/cpuinfo_max_freq" 2>/dev/null)
                case "$tmax" in ''|*[!0-9]*) tmax=0 ;; esac
            fi
            if [ "$tmax" -gt 0 ]; then
                local final=$(get_nearest_freq "$i" "$tmax" 2>/dev/null)
                case "$final" in ''|*[!0-9]*) final="$tmax" ;; esac
                [ "$final" -le 0 ] && final="$tmax"
                write_cpu_nodes_for_cores "$cores" "scaling_max_freq" "$final"
            fi
        fi
        i=$((i+1))
    done
    return 0
}

apply_suppress() {
    # v14.1：压制生效范围 = 日常限频（state=normal）+ 游戏白名单期（state=game）；
    #   其余模式（unlock / custom / restore 等）/ 开关关闭 / 开启前置不满足 → 不压制（仅清一次运行痕迹）
    local _st="$1"
    [ -n "$_st" ] || _st=$(cat "$STATE_FILE" 2>/dev/null)
    local _st_ok=0
    case "$_st" in normal|game) _st_ok=1 ;; esac
    local _pre=1
    if [ "$_st_ok" = 1 ] && [ "$PERF_SUPPRESS" = 1 ]; then
        suppress_precheck_ok || _pre=0
    fi
    if [ "$_st_ok" != "1" ] || [ "$PERF_SUPPRESS" != "1" ] || [ "$_pre" != "1" ]; then
        # v14.1：不压制 → 提频速率恢复原厂（幂等，仅状态翻转时写）
        suppress_rate_sync 0
        if [ -n "$SUPPRESS_LAST_LEVEL" ]; then
            suppress_write_state "0" "off" "0"
            SUPPRESS_LAST_LEVEL=""
            SUPPRESS_LAST_TARGET=""
            local _mode_name="日用档"
            [ "$_st" = "game" ] && _mode_name="游戏白名单档"
            case "$_st" in
                normal|game)
                    # v14.1：退出压制（前置不满足 / 开关关闭）→ 立即释放并恢复「所在模式」的上限
                    #   （normal → 日用档上限；game → 游戏白名单档上限），不得残留错误上限
                    suppress_release_cpu "$_st"
                    if [ "$PERF_SUPPRESS" = "1" ]; then
                        # v14.1：回退 v14.1 口径 —— 前置不满足只放开上限并记日志，不自动关闭压制开关
                        write_service_log "性能压制：开启前置不满足（日用档已设最低频率 或 游戏白名单档未选默认档），已放开并恢复${_mode_name}上限"
                    else
                        write_service_log "性能压制：开关已关闭，已放开并恢复${_mode_name}上限"
                    fi
                    ;;
                *)
                    write_service_log "性能压制：当前模式已放开压制（state=${_st:-unknown}）"
                    ;;
            esac
        fi
        return 0
    fi

    local top_idx=$((CLUSTER_COUNT - 1))
    [ "$top_idx" -lt 0 ] && return 0
    eval "top_cores=\$CLUSTER_${top_idx}_CORES"
    # v14.1：压制基准按模式切换 —— 日常限频用日用档上限 CLUSTER_x_MAX；游戏白名单期用游戏档上限 CLUSTER_x_GAME_MAX
    #   （与 WebUI「日常限频按日用档上限、游戏白名单期按游戏档上限」的说明口径一致）
    if [ "$_st" = "game" ]; then
        eval "top_max=\$CLUSTER_${top_idx}_GAME_MAX"
    else
        eval "top_max=\$CLUSTER_${top_idx}_MAX"
    fi
    case "$top_max" in ''|*[!0-9]*) top_max=0 ;; esac
    local first_core=$(echo "$top_cores" | awk '{print $1}')
    [ -z "$first_core" ] && return 0
    eval "local CPUPATH=\${CLUSTER_${top_idx}_CPU_PATH:-}"
    [ -n "$CPUPATH" ] || CPUPATH=$(cpu_policy_path "$first_core")
    # 当前模式上限未设最高（0 / 空）= 该模式不限频，以本机原厂最高作为压制基准
    #   （与 apply_game_mode 未设游戏档上限时写 cpuinfo_max_freq 的口径一致）
    if [ "$top_max" -le 0 ]; then
        top_max=$(cat "$CPUPATH/cpuinfo_max_freq" 2>/dev/null)
        case "$top_max" in ''|*[!0-9]*) top_max=0 ;; esac
    fi
    [ "$top_max" -le 0 ] && return 0
    local hw_min=$(cat "$CPUPATH/cpuinfo_min_freq" 2>/dev/null)
    case "$hw_min" in ''|*[!0-9]*) hw_min=0 ;; esac

    local loop_turn="${LOOP_TURNS:-0}"
    case "$loop_turn" in ''|*[!0-9]*) loop_turn=0 ;; esac
    local sample_interval="${SUPPRESS_SAMPLE_INTERVAL:-2}"
    case "$sample_interval" in ''|*[!0-9]*|0) sample_interval=2 ;; esac
    local sample_last="${SUPPRESS_SAMPLE_LAST_TURN:--1}"
    case "$sample_last" in ''|*[!0-9-]*) sample_last=-1 ;; esac
    if [ "$sample_last" -lt 0 ] || [ $((loop_turn - sample_last)) -ge "$sample_interval" ]; then
        SUPPRESS_SAMPLE_UPTIME=$(awk '{print int($1)}' /proc/uptime 2>/dev/null)
        case "$SUPPRESS_SAMPLE_UPTIME" in ''|*[!0-9]*) SUPPRESS_SAMPLE_UPTIME=999 ;; esac
        SUPPRESS_SAMPLE_LOADAVG=$(awk '{print $1}' /proc/loadavg 2>/dev/null)
        case "$SUPPRESS_SAMPLE_LOADAVG" in ''|*[!0-9.]*) SUPPRESS_SAMPLE_LOADAVG=0 ;; esac
        SUPPRESS_SAMPLE_CURFREQ=$(cat "$CPUPATH/scaling_cur_freq" 2>/dev/null)
        case "$SUPPRESS_SAMPLE_CURFREQ" in ''|*[!0-9]*) SUPPRESS_SAMPLE_CURFREQ=0 ;; esac
        SUPPRESS_SAMPLE_LAST_TURN="$loop_turn"
    fi
    local uptime_s="${SUPPRESS_SAMPLE_UPTIME:-999}"
    # 前台包切换打点（冷启动放行窗口）
    if [ -n "$TOP_PKG" ] && [ "$TOP_PKG" != "$SUPPRESS_PKG_LAST" ]; then
        SUPPRESS_PKG_LAST="$TOP_PKG"
        SUPPRESS_PKG_CHANGE_TURN="$loop_turn"
    fi
    local skip=0
    [ "$uptime_s" -lt 60 ] && skip=1
    local turns_since_pkg=$((loop_turn - SUPPRESS_PKG_CHANGE_TURN))
    if [ "$skip" -eq 0 ] && [ "$SUPPRESS_PKG_CHANGE_TURN" -ge 0 ] && [ $((turns_since_pkg * CHECK_INTERVAL)) -lt 10 ]; then
        skip=1
    fi

    local target="$top_max"
    local level="off"
    local load_v="skip"
    if [ "$skip" -eq 0 ]; then
        # 负载估计：/proc/loadavg 相对在线核数占比，与最高性能集群瞬时频率占比取较大者
        local ncpu="${CPU_COUNT:-1}"
        case "$ncpu" in ''|*[!0-9]*) ncpu=1 ;; esac
        [ "$ncpu" -lt 1 ] && ncpu=1
        local la="${SUPPRESS_SAMPLE_LOADAVG:-0}"
        local load_pct=0
        if [ -n "$la" ]; then
            load_pct=$(awk -v l="$la" -v n="$ncpu" 'BEGIN{v=(l/n)*100; if(v<0)v=0; if(v>999)v=999; printf "%d", v}')
        fi
        case "$load_pct" in ''|*[!0-9]*) load_pct=0 ;; esac
        load_v="$load_pct"
        local curfreq="${SUPPRESS_SAMPLE_CURFREQ:-0}"
        case "$curfreq" in ''|*[!0-9]*) curfreq=0 ;; esac
        if [ "$curfreq" -gt 0 ]; then
            local freq_pct=$((curfreq * 100 / top_max))
            [ "$freq_pct" -gt "$load_v" ] && load_v="$freq_pct"
        fi
        local ratio=100
        if [ "$load_v" -lt "$SUPPRESS_LOAD_LOW" ]; then
            ratio="$SUPPRESS_LOW_RATIO"; level="low"
        elif [ "$load_v" -lt "$SUPPRESS_LOAD_MID" ]; then
            ratio="$SUPPRESS_MID_RATIO"; level="mid"
        fi
        if [ "$level" != "off" ]; then
            target=$((top_max * ratio / 100))
            # 甜点频率：作为压制地板（不低于甜点，避免压过头影响体验）；
            #   留空则自动取「当前模式压制基准」的 65%（normal=日用档上限 / game=游戏白名单档上限），同比例换算
            # v14.1：【地板随基准联动】用户未显式配置甜点地板时（SUPPRESS_SWEET_CFG 为空），
            #   每次压制基准变化（日用档上限 ↔ 游戏白名单档上限）都按新基准的 65% 重算：
            #   否则日常档算出的地板（如 2800000×65%=1820000）会被带进游戏期，使游戏期地板
            #   变成游戏档上限（2200000）的 83%，压制形同虚设。
            if [ -z "$SUPPRESS_SWEET_CFG" ] && { [ "$SUPPRESS_SWEET_AUTO_BASE" != "$top_max" ] || [ -z "$SUPPRESS_SWEET_FREQ" ]; }; then
                local auto=$(suppress_pick_freq "$top_idx" $((top_max * 65 / 100)))
                case "$auto" in ''|*[!0-9]*) auto=0 ;; esac
                if [ "$auto" -gt 0 ]; then
                    SUPPRESS_SWEET_FREQ="$auto"
                    SUPPRESS_SWEET_AUTO_BASE="$top_max"
                fi
            fi
            case "$SUPPRESS_SWEET_FREQ" in
                ''|0|*[!0-9]*) ;;
                *) [ "$SUPPRESS_SWEET_FREQ" -lt "$top_max" ] && [ "$target" -lt "$SUPPRESS_SWEET_FREQ" ] && target="$SUPPRESS_SWEET_FREQ" ;;
            esac
        fi
    fi
    target=$(suppress_pick_freq "$top_idx" "$target")
    # 安全区间钳制：目标值统一取 min(当前模式压制基准, 压制目标)（game 态即 min(游戏档上限, 压制目标)），
    #   从根上避免与 apply_game_mode 同写 scaling_max_freq 时把上限写高（抢写越界）；不低于本核原厂最低
    [ "$target" -gt "$top_max" ] && target="$top_max"
    [ "$target" -lt "$hw_min" ] && target="$hw_min"

    # 滞回：同一档位且目标变化不足 5% 时保持不动，避免频繁写节点
    # 高负载放行必须采用本次上限。档位基准变化时不沿用旧目标。
    if [ "$level" != off ] && [ "$top_max" = "$SUPPRESS_LAST_BASE" ] &&
       [ "$level" = "$SUPPRESS_LAST_LEVEL" ] && [ -n "$SUPPRESS_LAST_TARGET" ]; then
        local diff=$((target - SUPPRESS_LAST_TARGET))
        [ "$diff" -lt 0 ] && diff=$((0 - diff))
        local thr=$((SUPPRESS_LAST_TARGET * 5 / 100))
        [ "$diff" -le "$thr" ] && target="$SUPPRESS_LAST_TARGET"
    fi

    local _base_changed=0
    [ "$top_max" != "$SUPPRESS_LAST_BASE" ] && _base_changed=1
    local _target_changed=0
    if [ "$_base_changed" = "1" ] || [ "$level" != "$SUPPRESS_LAST_LEVEL" ] || [ "$target" != "$SUPPRESS_LAST_TARGET" ]; then
        _target_changed=1
        write_cpu_nodes_for_cores "$top_cores" "scaling_max_freq" "$target"
        local _first_act=0
        [ -z "$SUPPRESS_LAST_LEVEL" ] && _first_act=1
        suppress_write_state "1" "$level" "$target"
        SUPPRESS_LAST_LEVEL="$level"
        SUPPRESS_LAST_TARGET="$target"
        # v14.1：压制状态埋点 —— 首次进入压制单独记「开始压制」，其后按等级变化记录
        if [ $_first_act -eq 1 ]; then
            write_service_log "性能压制：开始压制（${level}，负载估计 ${load_v}）→ 最高性能集群上限 ${target}Hz"
        else
            write_service_log "性能压制：${level}（负载估计 ${load_v}）→ 最高性能集群上限 ${target}Hz"
        fi
    fi
    SUPPRESS_LAST_BASE=$top_max
    # v14.1：【软化未真正生效根因修复】原实现只在 level=low|mid 时才保持软化值，而 level=off 同时
    #   覆盖了两种「压制会话仍成立、仅本轮不压上限」的情形：
    #     ① 高负载放行（负载估计 ≥ SUPPRESS_LOAD_MID）：压制仍在生效，只是这一轮不压低上限；
    #     ② 冷启动放行窗口（开机首分钟 / 前台包切换后 10s，skip=1）：仅上限压制动作延后。
    #   旧代码对上述情形（以及真正的高负载放行）一律 suppress_rate_sync 0 → 把 rate_limit 释放回原厂
    #   0/0；而本函数在主循环每轮（CHECK_INTERVAL=2s）都会执行，于是「目标软化值 up 1000us / down 500us」
    #   与「节点实际回读 0us」长期不一致 —— 运行状态页【5】目标显示软化值、节点却是原厂 0。
    #   修复：执行到这里即代表「state=normal + PERF_SUPPRESS=1 + 开启前置满足」，软化属于该压制会话内
    #   的稳定项，与负载等级 / 冷启动放行无关（放行只影响频率上限，不解除软化），故无条件保持软化；
    #   SUPPRESS_RATE_EN!=1（软化开关关闭）时由 suppress_rate_sync 内部强制回落原厂 0/0。
    #
    # v14.1：【游戏期压制收敛复核】apply_game_mode（切入游戏 / 配置更新，见 STATE_FILE=game 分支）会把各集群
    #   scaling_max_freq 重写为游戏白名单档上限；而上面的写入只在「档位或目标变化」时执行，压制值被覆盖后
    #   不会自动补写 → 压制在游戏期静默失效。此处读回节点实际值，与期望值（level=off 时期望即当前模式压制
    #   基准）不一致就补写一次，保证主循环每轮收敛到同一目标，不出现「档位值 / 压制值」来回抖动。
    # 频率上限只在目标变化时立即复核，目标稳定时每隔数轮复核一次。
    local _verify_interval="${SYSFS_VERIFY_INTERVAL:-5}"
    case "$_verify_interval" in ''|*[!0-9]*|0) _verify_interval=5 ;; esac
    SUPPRESS_MAX_VERIFY_TURNS=$((SUPPRESS_MAX_VERIFY_TURNS + 1))
    if [ "$_target_changed" = "1" ] || [ "$SUPPRESS_MAX_VERIFY_TURNS" -ge "$_verify_interval" ]; then
        suppress_max_verify_write "$top_cores" "$target"
        SUPPRESS_MAX_VERIFY_TURNS=0
    fi
    suppress_rate_sync 1
    return 0
}

apply_sched_param() {
    [ "$SCHED_AVAILABLE" != "1" ] && return 0
    # v14.1：性能压制生效中 —— 调度器档位不参与（压制只针对 CPU 频率上限）
    # v14.1：提频速率软化生效中时保持软化值，避免在此被覆盖回原厂；未软化时仍按原口径释放为原厂
    if [ "$PERF_SUPPRESS" = "1" ]; then
        if [ "$SUPPRESS_RATE_ACTIVE" != "1" ]; then
            release_sched_param
        fi
        return 0
    fi
    local i=0
    local written=" "
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "spath=\$CLUSTER_${i}_SCHED_PATH"
        eval "sup=\$CLUSTER_${i}_UP"
        eval "sdown=\$CLUSTER_${i}_DOWN"
        if [ -n "$spath" ]; then
            case "$written" in
                *" $spath "*)
                    ;;
                *)
                    written="$written$spath "
                    write_sched_node "$spath" "$sup" "$sdown"
                    ;;
            esac
        fi
        i=$((i+1))
    done
    return 0
}

release_sched_param() {
    [ "$SCHED_AVAILABLE" != "1" ] && return 0
    local i=0
    local written=" "
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "spath=\$CLUSTER_${i}_SCHED_PATH"
        eval "suo=\$CLUSTER_${i}_UP_ORIG"
        eval "sdo=\$CLUSTER_${i}_DOWN_ORIG"
        [ -z "$suo" ] && suo=0
        [ -z "$sdo" ] && sdo=0
        if [ -n "$spath" ]; then
            case "$written" in
                *" $spath "*)
                    ;;
                *)
                    written="$written$spath "
                    write_sched_node "$spath" "$suo" "$sdo"
                    ;;
            esac
        fi
        i=$((i+1))
    done
    return 0
}

# ==================== v14.1：压制生效期间的提频速率软化（借鉴若晴 v4.2，不引入任何控核）====================
# 背景：本机 walt/schedutil 原厂 rate_limit 为 0/0（不限速），压制只压上限时负载一来就瞬时冲顶、
#       随后回落，形成锯齿；把 up/down 放慢后，频率会在被压低的最高频以内平缓爬升，
#       观感与能效都更接近「慢慢升到被压低的最高频」。
# 边界：① 只在压制等级真正生效（low/mid）时写入，高负载放行 / 切模式 / 关开关一律写回原厂；
#       ② 只写 rate_limit 两个节点，绝不改核数、最低频率或任何负载抬升逻辑（不采用若晴控核做法）；
#       ③ 与调度器页四个调度模式的既有互斥口径不变（PERF_SUPPRESS=1 时调度档不参与）。
suppress_rate_apply() {
    [ "$SCHED_AVAILABLE" != "1" ] && return 0
    [ "$SUPPRESS_RATE_EN" = "1" ] || return 0
    local i=0
    local written=" "
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "spath=\$CLUSTER_${i}_SCHED_PATH"
        if [ -n "$spath" ]; then
            case "$written" in
                *" $spath "*) ;;
                *)
                    written="$written$spath "
                    write_sched_node "$spath" "$SUPPRESS_UP_RATE" "$SUPPRESS_DOWN_RATE"
                    ;;
            esac
        fi
        i=$((i+1))
    done
    return 0
}

# v14.1：软化值一致性复核 —— 读回节点当前 rate_limit，与配置的软化值不一致时立即重写一次。
#   目的：① 软化值一旦被外部/负载侧改写（或用户改了 up/down 数值、切换了软化开关数值），
#            不再依赖「状态翻转」就能自动收敛到目标值；
#        ② 保证「UI 目标值（软化值）＝ 节点实际值」，消除运行状态页【5】目标与实际不一致。
#   幂等、无日志输出（避免每轮刷日志）；节点不可写时由 write_sched_node/write_freq_with_verify 兜底，不会死循环。
suppress_rate_verify_write() {
    [ "$SCHED_AVAILABLE" != "1" ] && return 0
    [ "$SUPPRESS_RATE_EN" = "1" ] || return 0
    local i=0
    local checked=" "
    local _mode="${SCHED_PARAM_MODE:-dual}"
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "spath=\$CLUSTER_${i}_SCHED_PATH"
        if [ -n "$spath" ]; then
            case "$checked" in
                *" $spath "*) ;;
                *)
                    checked="$checked$spath "
                    local _exp_u="$SUPPRESS_UP_RATE"
                    local _exp_d="$SUPPRESS_DOWN_RATE"
                    local _cu="" _cd=""
                    if [ "$_mode" = "dual" ]; then
                        _cu=$(cat "$spath/up_rate_limit_us" 2>/dev/null | tr -d ' \r\n')
                        _cd=$(cat "$spath/down_rate_limit_us" 2>/dev/null | tr -d ' \r\n')
                    else
                        # single 模式：节点只有一个 rate_limit_us，写入值为 up/down 的较大者
                        [ "$SUPPRESS_DOWN_RATE" -gt "$_exp_u" ] && _exp_u="$SUPPRESS_DOWN_RATE"
                        _exp_d="$_exp_u"
                        _cu=$(cat "$spath/rate_limit_us" 2>/dev/null | tr -d ' \r\n')
                        _cd="$_cu"
                    fi
                    if [ "$_cu" != "$_exp_u" ] || [ "$_cd" != "$_exp_d" ]; then
                        suppress_rate_apply
                        return 0
                    fi
                    ;;
            esac
        fi
        i=$((i+1))
    done
    return 0
}

# v14.1：CPU 上限压制值收敛复核 —— 读回节点实际 scaling_max_freq，与期望值不一致即补写（幂等、无日志输出）。
#   解决 game 态下 apply_game_mode 写入游戏档上限把压制值覆盖、而压制写入被「仅在变化时写」节流跳过的失效问题。
suppress_max_verify_write() {
    local _cores="$1"
    local _want="$2"
    [ -z "$_cores" ] && return 0
    case "$_want" in ''|*[!0-9]*) return 0 ;; esac
    local _c _path _cur _seen=" "
    for _c in $_cores; do
        _path=$(cpu_policy_path "$_c" 2>/dev/null)
        [ -n "$_path" ] || continue
        case "$_seen" in *" $_path "*) continue ;; esac
        _seen="$_seen$_path "
        _cur=$(cat "$_path/scaling_max_freq" 2>/dev/null | tr -d ' \r\n')
        case "$_cur" in ''|*[!0-9]*) continue ;; esac
        [ "$_cur" = "$_want" ] || write_freq_with_verify "$_path/scaling_max_freq" "$_want"
    done
    return 0
}

# 提频速率软化状态同步：_want=1 → 写软化值；_want=0 → 写回原厂。
# v14.1：除「状态翻转时写一次」外，状态未翻转时也做一次一致性复核（suppress_rate_verify_write），
#           确保软化值真正落在节点上、且与 UI 展示的目标值一致。
suppress_rate_sync() {
    local _want="$1"
    if [ "$SCHED_AVAILABLE" != "1" ] || [ "$SUPPRESS_RATE_EN" != "1" ]; then
        _want=0
    fi
    if [ "$_want" = "$SUPPRESS_RATE_ACTIVE" ]; then
        # 状态稳定时降低复核频率。状态切换和配置更新仍会立即复核。
        if [ "$_want" = "1" ]; then
            local _verify_interval="${SYSFS_VERIFY_INTERVAL:-5}"
            case "$_verify_interval" in ''|*[!0-9]*|0) _verify_interval=5 ;; esac
            SUPPRESS_RATE_VERIFY_TURNS=$((SUPPRESS_RATE_VERIFY_TURNS + 1))
            if [ "$SUPPRESS_RATE_VERIFY_TURNS" -ge "$_verify_interval" ]; then
                suppress_rate_verify_write
                SUPPRESS_RATE_VERIFY_TURNS=0
            fi
        fi
        return 0
    fi
    if [ "$_want" = "1" ]; then
        suppress_rate_apply
        SUPPRESS_RATE_ACTIVE=1
        SUPPRESS_RATE_VERIFY_TURNS=0
        write_service_log "性能压制：提频速率已软化（up=${SUPPRESS_UP_RATE}us / down=${SUPPRESS_DOWN_RATE}us），频率将在被压低的最高频内平缓爬升"
    else
        release_sched_param
        SUPPRESS_RATE_ACTIVE=0
        SUPPRESS_RATE_VERIFY_TURNS=0
        write_service_log "性能压制：提频速率已恢复原厂"
    fi
    return 0
}

verify_sched_param() {
    [ "$SCHED_AVAILABLE" != "1" ] && return 0
    local i=0
    local checked=" "
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "spath=\$CLUSTER_${i}_SCHED_PATH"
        # v14.1：性能压制生效中，调度参数按原厂值校验与回写（压制只针对 CPU 频率上限）
        # v14.1：提频速率软化生效中则按软化值校验与回写
        if [ "$PERF_SUPPRESS" = "1" ]; then
            if [ "$SUPPRESS_RATE_ACTIVE" = "1" ]; then
                sup="$SUPPRESS_UP_RATE"
                sdown="$SUPPRESS_DOWN_RATE"
            else
                eval "sup=\$CLUSTER_${i}_UP_ORIG"
                eval "sdown=\$CLUSTER_${i}_DOWN_ORIG"
            fi
        else
            eval "sup=\$CLUSTER_${i}_UP"
            eval "sdown=\$CLUSTER_${i}_DOWN"
        fi
        case "$sup" in ''|*[!0-9]*) sup=0 ;; esac
        case "$sdown" in ''|*[!0-9]*) sdown=0 ;; esac
        if [ -n "$spath" ]; then
            case "$checked" in
                *" $spath "*)
                    ;;
                *)
                    checked="$checked$spath "
                    local need=0
                    case "$SCHED_PARAM_MODE" in
                        dual)
                            local cu=$(cat "$spath/up_rate_limit_us" 2>/dev/null)
                            local cd=$(cat "$spath/down_rate_limit_us" 2>/dev/null)
                            case "$cu" in ''|*[!0-9]*) cu="" ;; esac
                            case "$cd" in ''|*[!0-9]*) cd="" ;; esac
                            [ "$cu" != "$sup" ] && need=1
                            [ "$cd" != "$sdown" ] && need=1
                            ;;
                        single)
                            local sv="$sup"
                            [ "$sdown" -gt "$sv" ] && sv="$sdown"
                            local cs=$(cat "$spath/rate_limit_us" 2>/dev/null)
                            case "$cs" in ''|*[!0-9]*) cs="" ;; esac
                            [ "$cs" != "$sv" ] && need=1
                            ;;
                    esac
                    if [ $need -eq 1 ]; then
                        write_sched_node "$spath" "$sup" "$sdown"
                        # v14.1：补写日志节流 —— 若节点拒写（内核限制/只读），每 2s 补写会把运行日志刷满；
                        #   同一 60s 窗口最多记一条（仍持续尝试补写，不影响自愈）。
                        local _now_ts=$(date +%s 2>/dev/null)
                        case "$_now_ts" in ''|*[!0-9]*) _now_ts=0 ;; esac
                        case "$SUPPRESS_RESYNC_LOG_TS" in ''|*[!0-9]*) SUPPRESS_RESYNC_LOG_TS=0 ;; esac
                        if [ "$SUPPRESS_RESYNC_LOG_TS" = "0" ] || [ $((_now_ts - SUPPRESS_RESYNC_LOG_TS)) -ge 60 ] || [ "$_now_ts" -lt "$SUPPRESS_RESYNC_LOG_TS" ]; then
                            SUPPRESS_RESYNC_LOG_TS="$_now_ts"
                            write_service_log "检测到调度参数被改写，已补写：$spath（up=$sup down=$sdown）"
                        fi
                    fi
                    ;;
            esac
        fi
        i=$((i+1))
    done
    return 0
}

apply_normal_mode() {
    local trigger_pkg="$1"
    local force="$2"
    local quiet="$3"
    local mode_name="日常限频"
    local current_mode=$(cat "$STATE_FILE" 2>/dev/null)
    if [ "$force" != "1" ] && [ "$current_mode" = "normal" ]; then
        return 0
    fi
    if [ "$quiet" != "1" ]; then
        if [ -n "$trigger_pkg" ]; then
            write_service_log "切换到$mode_name模式 (由应用 $trigger_pkg 触发)"
        else
            write_service_log "切换到$mode_name模式"
        fi
    fi
    local i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "cores=\$CLUSTER_${i}_CORES"
        eval "target_max=\$CLUSTER_${i}_MAX"
        eval "avail_freqs=\$CLUSTER_${i}_AVAIL_FREQS"
        local final_max="$target_max"
        if [ -n "$avail_freqs" ]; then
            final_max=$(get_nearest_freq $i "$target_max")
        fi
        write_cluster_cpu_node "$i" "scaling_max_freq" "$final_max"
        write_cluster_min $i
        i=$((i+1))
    done
    if [ -d "$GPU_PATH" ]; then
        local GPU_MAX_NODE=""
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
    apply_sched_param
    echo "normal" > "$STATE_FILE"
    # v14.1：脱离游戏模式 —— 清除当前游戏触发应用记录
    : > "$MODDIR/current_game_pkg" 2>/dev/null
    update_description "$mode_name"
    [ "$quiet" != "1" ] && write_service_log "$mode_name模式应用完成，仅设置频率上限，原生调度无任何干扰"
}

apply_game_mode() {
    local trigger_pkg="$1"
    local force="$2"
    local quiet="$3"
    local current_mode=$(cat "$STATE_FILE" 2>/dev/null)
    if [ "$force" != "1" ] && [ "$current_mode" = "game" ]; then
        return 0
    fi
    # 新游戏会话不要复用上一会话的白名单存活缓存。
    WHITELIST_ALIVE_LAST_TURN=-999
    WHITELIST_ALIVE_CACHE=0
    [ "$quiet" != "1" ] && write_service_log "切换到游戏模式 (由应用 $trigger_pkg 触发)"
    local game_limited=0
    local i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "cores=\$CLUSTER_${i}_CORES"
        eval "target_game_max=\$CLUSTER_${i}_GAME_MAX"
        local first_core=$(echo "$cores" | awk '{print $1}')
        local CPU_PATH=$(cpu_policy_path "$first_core")
        local max_freq=""
        case "$target_game_max" in ''|0|*[!0-9]*) target_game_max=0 ;; esac
        if [ "$target_game_max" -gt 0 ]; then
            max_freq=$(get_nearest_freq $i "$target_game_max")
            game_limited=1
        else
            max_freq=$(cat "$CPU_PATH/cpuinfo_max_freq" 2>/dev/null)
        fi
        [ -z "$max_freq" ] && { i=$((i+1)); continue; }
        write_cpu_nodes_for_cores "$cores" "scaling_max_freq" "$max_freq"
        release_cluster_min "$cores"
        i=$((i+1))
    done
    if [ -d "$GPU_PATH" ]; then
        local GPU_MAX_NODE=""
        [ -f "$GPU_PATH/max_gpuclk" ] && GPU_MAX_NODE="max_gpuclk"
        [ -f "$GPU_PATH/max_freq" ] && GPU_MAX_NODE="max_freq"
        [ -f "$GPU_PATH/gpu_max_freq" ] && GPU_MAX_NODE="gpu_max_freq"
        [ -f "$GPU_PATH/clock" ] && GPU_MAX_NODE="clock"
        local GPU_PWR_NODE="max_pwrlevel"
        if [ -n "$GPU_MAX_NODE" ]; then
            local hw_max_freq=""
            if [ -f "$GPU_PATH/gpu_available_frequencies" ]; then
                hw_max_freq=$(cat "$GPU_PATH/gpu_available_frequencies" | tr ' ' '\n' | sort -nr | head -n1)
            elif [ -f "$GPU_PATH/available_frequencies" ]; then
                hw_max_freq=$(cat "$GPU_PATH/available_frequencies" | tr ' ' '\n' | sort -nr | head -n1)
            fi
            [ -z "$hw_max_freq" ] && hw_max_freq=0
            local hw_max_pwrlevel=0
            if [ -f "$GPU_PATH/available_pwrlevels" ]; then
                hw_max_pwrlevel=$(cat "$GPU_PATH/available_pwrlevels" | head -n1 | awk '{print $1}')
                [ -z "$hw_max_pwrlevel" ] && hw_max_pwrlevel=0
            fi
            # v14.1：游戏白名单档 GPU 独立上限 —— GPU_GAME_MAX 有有效数值则就近向下钳制写入，空 / 0 / 非数字 = 不限制（原厂最高）
            local final_gpu_max="$hw_max_freq"
            local game_gpu_max=0
            case "$GPU_GAME_MAX" in ''|0|*[!0-9]*) game_gpu_max=0 ;; *) game_gpu_max=$GPU_GAME_MAX ;; esac
            if [ "$game_gpu_max" -gt 0 ]; then
                local game_gpu_avail=""
                if [ -f "$GPU_PATH/gpu_available_frequencies" ]; then
                    game_gpu_avail=$(cat "$GPU_PATH/gpu_available_frequencies")
                elif [ -f "$GPU_PATH/available_frequencies" ]; then
                    game_gpu_avail=$(cat "$GPU_PATH/available_frequencies")
                fi
                if [ -n "$game_gpu_avail" ]; then
                    local game_gpu_best=0
                    local game_gpu_min=0
                    for gf in $game_gpu_avail; do
                        case "$gf" in ''|*[!0-9]*) continue ;; esac
                        [ "$game_gpu_min" -eq 0 ] && game_gpu_min=$gf
                        [ "$gf" -lt "$game_gpu_min" ] && game_gpu_min=$gf
                        if [ "$gf" -le "$game_gpu_max" ] && [ "$gf" -gt "$game_gpu_best" ]; then
                            game_gpu_best=$gf
                        fi
                    done
                    if [ "$game_gpu_best" -gt 0 ]; then
                        final_gpu_max=$game_gpu_best
                    elif [ "$game_gpu_min" -gt 0 ]; then
                        # 配置值低于可用表最小档：取最小可用档，保持“限频”语义且不写入非法值
                        final_gpu_max=$game_gpu_min
                    fi
                else
                    final_gpu_max=$game_gpu_max
                fi
                [ "$final_gpu_max" -gt 0 ] && game_limited=1
                [ "$quiet" != "1" ] && write_service_log "游戏白名单档 GPU 上限：$game_gpu_max → 实际生效 $final_gpu_max"
            fi
            write_freq_with_verify "$GPU_PATH/force_clk_level" 0
            write_freq_with_verify "$GPU_PATH/power_scale" 100
            write_freq_with_verify "$GPU_PATH/$GPU_MAX_NODE" "$final_gpu_max"
            write_freq_with_verify "$GPU_PATH/$GPU_PWR_NODE" "$hw_max_pwrlevel"
        fi
    fi
    release_sched_param
    echo "game" > "$STATE_FILE"
    # v14.1：记录本次触发应用（供 WebUI 白名单档状态卡显示“触发应用”；同时作为重复应用抑制依据）
    if is_valid_pkg "$trigger_pkg"; then
        echo "$trigger_pkg" > "$MODDIR/current_game_pkg" 2>/dev/null
    fi
    if [ "$game_limited" = "1" ]; then
        update_description "游戏模式（游戏白名单档限频）"
        [ "$quiet" != "1" ] && write_service_log "游戏模式应用完成，已按游戏白名单档限制最高频率（最低频率保持原生），调度无干扰"
    else
        update_description "游戏模式（限频已解除）"
        [ "$quiet" != "1" ] && write_service_log "游戏模式应用完成，已完全恢复原生频率范围，调度无任何干扰"
    fi
}

apply_custom_mode() {
    local pkg="$1"
    local quiet="$3"
    local current_mode=$(cat "$STATE_FILE" 2>/dev/null)
    local current_pkg=$(cat "$MODDIR/current_custom_pkg" 2>/dev/null)
    if [ "$2" != 1 ] && [ "$current_mode" = "custom" ] && [ "$current_pkg" = "$pkg" ]; then
        return 0
    fi
    local config_line=$(printf '%s\n' "$CUSTOM_CONFIG" | awk -v p="$pkg" '$1==p {print; exit}')
    if [ -z "$config_line" ]; then
        apply_normal_mode "$pkg" "$2" "$quiet"
        return 0
    fi
    local c0_max=$(echo "$config_line" | awk '{print $2}')
    local c1_max=$(echo "$config_line" | awk '{print $3}')
    local c2_max=$(echo "$config_line" | awk '{print $4}')
    local c3_max=$(echo "$config_line" | awk '{print $5}')
    local gpu_max=$(echo "$config_line" | awk '{print $6}')
    local comment=$(echo "$config_line" | sed 's/^[^#]*#//' | xargs)
    for custom_value in "$c0_max" "$c1_max" "$c2_max" "$c3_max" "$gpu_max"; do
        case "$custom_value" in ''|*[!0-9]*)
            write_service_log "自定义限频配置无效，已回落日常限频：$pkg"
            apply_normal_mode "$pkg" 1 "$quiet"
            return 0
            ;;
        esac
    done
    [ "$quiet" != "1" ] && write_service_log "切换到自定义限频模式 (由应用 $pkg 触发) | 注释：$comment"
    local i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "cores=\$CLUSTER_${i}_CORES"
        eval "target_max=\$c${i}_max"
        if [ "$target_max" = "0" ] || [ -z "$target_max" ]; then
            eval "target_max=\$CLUSTER_${i}_MAX"
        fi
        eval "avail_freqs=\$CLUSTER_${i}_AVAIL_FREQS"
        local final_max="$target_max"
        if [ -n "$avail_freqs" ]; then
            final_max=$(get_nearest_freq $i "$target_max")
        fi
        write_cluster_cpu_node "$i" "scaling_max_freq" "$final_max"
        release_cluster_min "$cores"
        i=$((i+1))
    done
    if [ -d "$GPU_PATH" ]; then
        local GPU_MAX_NODE=""
        [ -f "$GPU_PATH/max_gpuclk" ] && GPU_MAX_NODE="max_gpuclk"
        [ -f "$GPU_PATH/max_freq" ] && GPU_MAX_NODE="max_freq"
        [ -f "$GPU_PATH/gpu_max_freq" ] && GPU_MAX_NODE="gpu_max_freq"
        [ -f "$GPU_PATH/clock" ] && GPU_MAX_NODE="clock"
        if [ -n "$GPU_MAX_NODE" ]; then
            local final_gpu_max="$gpu_max"
            if [ "$final_gpu_max" = "0" ] || [ -z "$final_gpu_max" ]; then
                final_gpu_max="$GPU_MAX"
            fi
            local avail_freqs=""
            if [ -f "$GPU_PATH/gpu_available_frequencies" ]; then
                avail_freqs=$(cat "$GPU_PATH/gpu_available_frequencies")
            elif [ -f "$GPU_PATH/available_frequencies" ]; then
                avail_freqs=$(cat "$GPU_PATH/available_frequencies")
            fi
            if [ -n "$avail_freqs" ]; then
                local best=0
                for f in $avail_freqs; do
                    if [ "$f" -le "$final_gpu_max" ] && [ "$f" -gt "$best" ]; then
                        best=$f
                    fi
                done
                [ "$best" -gt 0 ] && final_gpu_max=$best
            fi
            write_freq_with_verify "$GPU_PATH/force_clk_level" 0
            write_freq_with_verify "$GPU_PATH/power_scale" 100
            write_freq_with_verify "$GPU_PATH/$GPU_MAX_NODE" "$final_gpu_max"
            if [ -f "$GPU_PATH/max_pwrlevel" ]; then
                write_freq_with_verify "$GPU_PATH/max_pwrlevel" "$GPU_PWR_LEVEL"
            fi
        fi
    fi
    release_sched_param
    echo "custom" > "$STATE_FILE"
    echo "$pkg" > "$MODDIR/current_custom_pkg"
    # v14.1：脱离游戏模式 —— 清除当前游戏触发应用记录
    : > "$MODDIR/current_game_pkg" 2>/dev/null
    local display_mode="自定义限频: $comment"
    [ -z "$comment" ] && display_mode="自定义限频"
    update_description "$display_mode"
    [ "$quiet" != "1" ] && write_service_log "自定义限频模式应用完成，仅设置频率上限，原生调度无任何干扰"
}

# ==================== v14.1：强制解除 = 全部原厂（CPU / GPU / 调度器）====================
# 语义：完全恢复原厂频率范围，绝不套用游戏白名单档频率；不读取 CLUSTER_i_MAX / CLUSTER_i_GAME_MAX
apply_unlock_mode() {
    local trigger_pkg="$1"
    local force="$2"
    local current_mode=$(cat "$STATE_FILE" 2>/dev/null)
    if [ "$force" != "1" ] && [ "$current_mode" = "unlock" ]; then
        return 0
    fi
    # v14.1：记录「解除限频之前」的状态快照，供「恢复日常限频」按钮还原（game/custom 连触发包一起记录）
    if [ "$current_mode" != "unlock" ]; then
        case "$current_mode" in
            game)
                echo "game $(cat "$MODDIR/current_game_pkg" 2>/dev/null | head -n 1)" > "$UNLOCK_PREV_FILE"
                ;;
            custom)
                echo "custom $(cat "$MODDIR/current_custom_pkg" 2>/dev/null | head -n 1)" > "$UNLOCK_PREV_FILE"
                ;;
            *)
                echo "normal" > "$UNLOCK_PREV_FILE"
                ;;
        esac
    fi
    if [ -n "$trigger_pkg" ]; then
        write_service_log "切换到全部原厂模式 (由 $trigger_pkg 触发)"
    else
        write_service_log "切换到全部原厂模式"
    fi
    local i=0
    while [ $i -lt $CLUSTER_COUNT ]; do
        eval "cores=\$CLUSTER_${i}_CORES"
        local written=" " path core hw_max hw_min
        for core in $cores; do
            path=$(cpu_policy_path "$core" 2>/dev/null)
            [ -n "$path" ] || continue
            case "$written" in *" $path "*) continue ;; esac
            written="$written$path "
            hw_max=$(cat "$path/cpuinfo_max_freq" 2>/dev/null)
            hw_min=$(cat "$path/cpuinfo_min_freq" 2>/dev/null)
            [ -n "$hw_max" ] && write_freq_with_verify "$path/scaling_max_freq" "$hw_max"
            [ -n "$hw_min" ] && write_freq_with_verify "$path/scaling_min_freq" "$hw_min"
        done
        i=$((i+1))
    done
    if [ -d "$GPU_PATH" ]; then
        local GPU_MAX_NODE=""
        [ -f "$GPU_PATH/max_gpuclk" ] && GPU_MAX_NODE="max_gpuclk"
        [ -f "$GPU_PATH/max_freq" ] && GPU_MAX_NODE="max_freq"
        [ -f "$GPU_PATH/gpu_max_freq" ] && GPU_MAX_NODE="gpu_max_freq"
        [ -f "$GPU_PATH/clock" ] && GPU_MAX_NODE="clock"
        local GPU_PWR_NODE="max_pwrlevel"
        if [ -n "$GPU_MAX_NODE" ]; then
            local hw_gpu_max=""
            if [ -f "$GPU_PATH/gpu_available_frequencies" ]; then
                hw_gpu_max=$(cat "$GPU_PATH/gpu_available_frequencies" | tr ' ' '\n' | sort -nr | head -n1)
            elif [ -f "$GPU_PATH/available_frequencies" ]; then
                hw_gpu_max=$(cat "$GPU_PATH/available_frequencies" | tr ' ' '\n' | sort -nr | head -n1)
            fi
            [ -z "$hw_gpu_max" ] && hw_gpu_max=0
            local hw_pwr=0
            if [ -f "$GPU_PATH/available_pwrlevels" ]; then
                hw_pwr=$(cat "$GPU_PATH/available_pwrlevels" | head -n1 | awk '{print $1}')
                [ -z "$hw_pwr" ] && hw_pwr=0
            fi
            write_freq_with_verify "$GPU_PATH/force_clk_level" 0
            write_freq_with_verify "$GPU_PATH/power_scale" 100
            [ "$hw_gpu_max" -gt 0 ] && write_freq_with_verify "$GPU_PATH/$GPU_MAX_NODE" "$hw_gpu_max"
            write_freq_with_verify "$GPU_PATH/$GPU_PWR_NODE" "$hw_pwr"
        fi
    fi
    release_sched_param
    echo "unlock" > "$STATE_FILE"
    # v14.1：脱离游戏模式 —— 清除当前游戏触发应用记录
    : > "$MODDIR/current_game_pkg" 2>/dev/null
    update_description "全部原厂（限频已解除）"
    write_service_log "全部原厂模式应用完成，CPU / GPU / 调度器均已恢复原厂，无任何限频"
}

# ==================== v14.1：恢复到「强制解除限频」之前的状态 ====================
# 读取 unlock_prev_state 快照，还原为解除前的模式（normal / game / custom）
apply_restore_mode() {
    local _prev=$(cat "$UNLOCK_PREV_FILE" 2>/dev/null | head -n 1)
    local _prev_mode=$(echo "$_prev" | awk '{print $1}')
    local _prev_pkg=$(echo "$_prev" | awk '{print $2}')
    case "$_prev_mode" in
        game)
            if [ -n "$_prev_pkg" ]; then
                write_service_log "恢复到解除限频前的状态：游戏模式（$_prev_pkg）"
                apply_game_mode "$_prev_pkg" 1
            else
                write_service_log "恢复到解除限频前的状态：快照缺少游戏包名，回落日常限频"
                apply_normal_mode "restore" 1
            fi
            ;;
        custom)
            if [ -n "$_prev_pkg" ]; then
                write_service_log "恢复到解除限频前的状态：自定义限频（$_prev_pkg）"
                apply_custom_mode "$_prev_pkg"
            else
                write_service_log "恢复到解除限频前的状态：快照缺少自定义包名，回落日常限频"
                apply_normal_mode "restore" 1
            fi
            ;;
        *)
            write_service_log "恢复到解除限频前的状态：日常限频"
            apply_normal_mode "restore" 1
            ;;
    esac
    return 0
}

# ==================== v14.1：前台包名采集与白名单触发修复 ====================
# D1 当前焦点优先，缺失时再查其他活动窗口
# D2 正则过宽或过窄 —— 严格包名合法性校验 + 噪声包过滤
# D3 仅“变化才判定” —— 主循环改为每轮判定 + 周期复核（见文件末尾 while 循环）
# D4 游戏空间/多源场景 —— 候选列表白名单优先命中
# D5 配置缓存 —— load_config 容错重建（见 load_config）

# 包名 token（window / activity 的 “包名/组件” 形态；第一个分段自带点号，天然过滤 android 之类噪声）
PKG_TOKEN_RE='[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+/[a-zA-Z0-9._]+'

# 合法包名：至少含一个点，字符集受限（避免把 Window{...} / ActivityRecord{...} 残片当包名）
is_valid_pkg() {
    [ -n "$1" ] || return 1
    echo "$1" | grep -qE '^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$'
}

# 噪声包（小写匹配）：输入法 / 系统 UI / 桌面 / 设置 / 权限控制器 / 系统组件等，不得作为触发应用
PKG_NOISE_RE='inputmethod|\.ime|com\.android\.systemui|^android$|com\.android\.system|com\.android\.settings|permissioncontroller|launcher|com\.miui\.home|com\.miui\.security|com\.android\.providers|com\.google\.android\.gms|com\.google\.android\.gsf|com\.android\.vending|com\.android\.shell|com\.android\.phone|systemui|com\.xiaomi\.gamecenter|gameassistant|gamecenter'
is_noise_pkg() {
    [ -n "$1" ] || return 1
    echo "$1" | tr 'A-Z' 'a-z' | grep -qE "$PKG_NOISE_RE"
}

TOP_CANDIDATES=""
TOP_SOURCES=""

absorb_pkg() {
    local _p="$1" _src="$2"
    [ -z "$_p" ] && return 0
    is_valid_pkg "$_p" || return 0
    # 先检查精确配置，保留包名带 gamecenter 等字样的渠道服。
    if ! is_game_pkg "$_p" && ! is_custom_pkg "$_p"; then
        is_noise_pkg "$_p" && return 0
    fi
    case " $TOP_CANDIDATES " in
        *" $_p "*) return 0 ;;
    esac
    TOP_CANDIDATES="$TOP_CANDIDATES $_p"
    TOP_SOURCES="$TOP_SOURCES $_p@$_src"
    return 0
}

# 批量吸收 “包名/组件” token 列表（入参为空白分隔的包名串，在调用方展开，保证全局变量在当前 shell 生效）
absorb_pkg_list() {
    local _p
    for _p in $1; do
        absorb_pkg "$_p" "$2"
    done
    return 0
}

source_of() {
    echo "$TOP_SOURCES" | tr ' ' '\n' | grep -F "$1@" | head -n 1 | cut -d'@' -f2
}

# 命中判定：白名单 / 自定义（精确匹配，不做正则通配，避免包名点号被当通配符）
is_game_pkg() {
    case " $GAME_PKGS " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

is_custom_pkg() {
    [ -n "$CUSTOM_PKGS" ] || return 1
    case " $CUSTOM_PKGS " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

# 一次获取进程列表，精确比对主进程和 :子进程，避免逐个 pidof。
is_whitelist_alive() {
    [ -n "$GAME_PKGS" ] || return 1
    local snapshot
    if snapshot=$(ps -A -o ARGS 2>/dev/null) && [ -n "$snapshot" ]; then
        printf '%s\n' "$snapshot" | awk -v pkgs="$GAME_PKGS" '
            BEGIN { n=split(pkgs, a, " "); for(i=1;i<=n;i++) games[a[i]]=1 }
            { sub(/:.*/, "", $1); if ($1 in games) {found=1; exit} }
            END { exit !found }'
        return $?
    fi
    # 旧系统 ps 不支持 ARGS 时仍保留原有主进程检测。
    local pkg
    for pkg in $GAME_PKGS; do
        pidof "$pkg" >/dev/null 2>&1 && return 0
    done
    return 1
}

# 游戏退出确认期间缓存白名单存活结果，避免每 2 秒执行一次全量 ps -A。
# 默认每 4 秒复核一次，首次进入确认流程会立即检查。
WHITELIST_ALIVE_LAST_TURN=-999
WHITELIST_ALIVE_CACHE=0
WHITELIST_ALIVE_INTERVAL=2
whitelist_alive_cached() {
    local interval="${WHITELIST_ALIVE_INTERVAL:-2}"
    case "$interval" in ''|*[!0-9]*|0) interval=2 ;; esac
    if [ "$WHITELIST_ALIVE_LAST_TURN" -lt 0 ] || [ $((LOOP_TURNS - WHITELIST_ALIVE_LAST_TURN)) -ge "$interval" ]; then
        if is_whitelist_alive; then
            WHITELIST_ALIVE_CACHE=1
        else
            WHITELIST_ALIVE_CACHE=0
        fi
        WHITELIST_ALIVE_LAST_TURN="$LOOP_TURNS"
    fi
    [ "$WHITELIST_ALIVE_CACHE" = "1" ]
}

# 多源采集前台包名（结果写入全局 TOP_PKG_RESULT；返回 0 表示得到有效包名，1 表示采集失败）
TOP_PKG_RESULT=""
get_top_package() {
    TOP_PKG_RESULT=""
    TOP_CANDIDATES=""
    TOP_SOURCES=""
    local _list=""

    # 优先可信的当前焦点。同一来源有多个候选时维持游戏优先。
    # 最近任务可能长期保留已退出的游戏，不作为前台证据。
    local src
    # cmd activity get-front-focus 通常比完整 dumpsys window 更轻，优先使用。
    # 返回为空或格式不兼容时再回退到原有多源采集。
    for src in front_focus window activities window_displays window_windows activity_top; do
        case "$src" in
            window) set -- window ;;
            activities) set -- activity activities ;;
            window_displays) set -- window displays ;;
            window_windows) set -- window windows ;;
            activity_top) set -- activity top ;;
            front_focus)
                command -v cmd >/dev/null 2>&1 || continue
                _list=$(cmd activity get-front-focus 2>/dev/null | awk -F'packageName=' 'NF > 1 {v=$2; sub(/[^a-zA-Z0-9._].*/, "", v); if (v != "") print v; exit}')
                ;;
        esac
        if [ "$src" != front_focus ]; then
            _list=$(dumpsys "$@" 2>/dev/null | awk -v re="$PKG_TOKEN_RE" '
                /mCurrentFocus|mFocusedApp|FocusedWindow|ResumedActivity/ && !/mLastResumedActivity/ {
                    if (match($0,re)) {
                        pkg=substr($0,RSTART,RLENGTH); sub(/\/.*/, "", pkg)
                        if (!seen[pkg]++) print pkg
                    }
                }')
        fi
        absorb_pkg_list "$_list" "$src"
        [ -z "$TOP_CANDIDATES" ] || break
        # 桌面与设置已获明确焦点，无需继续遍历历史界面。
        case " $_list " in
            *" com.miui.home "*|*" com.android.launcher3 "*|*" com.android.settings "*) break ;;
        esac
    done

    local _p
    # 白名单 / 自定义优先命中（解决“游戏空间下焦点不是游戏本体”与多源候选排序问题）
    # 第一优先级：任一候选命中游戏白名单（无论来源顺序）
    for _p in $TOP_CANDIDATES; do
        if is_game_pkg "$_p"; then
            TOP_PKG_RESULT="$_p"
            return 0
        fi
    done
    # 第二优先级：任一候选命中自定义限频列表
    for _p in $TOP_CANDIDATES; do
        if is_custom_pkg "$_p"; then
            TOP_PKG_RESULT="$_p"
            return 0
        fi
    done

    # 取首个有效候选
    for _p in $TOP_CANDIDATES; do
        TOP_PKG_RESULT="$_p"
        return 0
    done

    # v14.1：采集失败不再写入运行日志（避免噪声），由主循环按「非白名单前台」默认回落日用限频
    return 1
}

write_service_log "==================== 后台服务启动 ===================="
write_service_log "服务PID：$$"
load_config

if [ -f "$STATE_FILE" ]; then
    current_mode=$(cat "$STATE_FILE")
    case "$current_mode" in
        normal) update_description "日常限频" ;;
        unlock) update_description "全部原厂（限频已解除）" ;;
        game)
            game_limited_now=0
            gi=0
            while [ $gi -lt $CLUSTER_COUNT ]; do
                eval "gm=\$CLUSTER_${gi}_GAME_MAX"
                case "$gm" in ''|0|*[!0-9]*) ;; *) game_limited_now=1 ;; esac
                gi=$((gi+1))
            done
            # v14.1：游戏白名单档 GPU 上限（GPU_GAME_MAX 为有效数值）同样视为“游戏白名单档限频”
            case "$GPU_GAME_MAX" in ''|0|*[!0-9]*) ;; *) game_limited_now=1 ;; esac
            if [ "$game_limited_now" = "1" ]; then
                update_description "游戏模式（游戏白名单档限频）"
            else
                update_description "游戏模式（限频已解除）"
            fi
            ;;
        custom)
            current_pkg=$(cat "$MODDIR/current_custom_pkg" 2>/dev/null)
            comment=$(printf '%s\n' "$CUSTOM_CONFIG" | awk -v p="$current_pkg" '$1==p {sub(/^[^#]*#/, ""); sub(/^[[:space:]]+/, ""); print; exit}')
            if [ -n "$comment" ]; then
                update_description "自定义限频: $comment"
            else
                update_description "自定义限频"
            fi
            ;;
        *) update_description "日常限频" ;;
    esac
else
    update_description "日常限频"
fi

# v14.1：启动时按当前状态恢复 —— unlock 保持全部原厂，其余状态恢复日常限频
if [ "$(cat "$STATE_FILE" 2>/dev/null)" = "unlock" ]; then
    apply_unlock_mode "" 1
elif [ "$(cat "$STATE_FILE" 2>/dev/null)" = "restore" ]; then
    # v14.1：携带「恢复请求」重启时，按解除前快照还原
    apply_restore_mode
else
    apply_normal_mode "" 1
fi


TOP_PKG_LAST=""
LOOP_TURNS=0
EXIT_HIT_LAST=""
EXIT_HIT_COUNT=0

while true; do
    LOOP_TURNS=$((LOOP_TURNS + 1))
    CONFIG_RELOADED=0

    CURRENT_CONFIG_MODIFY=""
    [ -r "$CONFIG_LOCK_FILE" ] && read -r CURRENT_CONFIG_MODIFY < "$CONFIG_LOCK_FILE"
    if [ "$CURRENT_CONFIG_MODIFY" != "$CONFIG_LAST_MODIFY" ]; then
        CONFIG_RELOADED=1
        write_service_log "检测到配置更新，重新加载配置"
        load_config
        SYSFS_VERIFY_TURNS="${SYSFS_VERIFY_INTERVAL:-5}"
        SUPPRESS_MAX_VERIFY_TURNS="${SYSFS_VERIFY_INTERVAL:-5}"
        SUPPRESS_RATE_VERIFY_TURNS="${SYSFS_VERIFY_INTERVAL:-5}"
        SUPPRESS_SAMPLE_LAST_TURN=-1
        SUPPRESS_LAST_BASE=""
        case $(cat "$STATE_FILE" 2>/dev/null) in
            game) apply_game_mode "$(cat "$MODDIR/current_game_pkg" 2>/dev/null)" 1 ;;
            unlock) apply_unlock_mode "config_update" 1 ;;
            restore) apply_restore_mode ;;
            custom)
                current_pkg=$(cat "$MODDIR/current_custom_pkg" 2>/dev/null)
                apply_custom_mode "$current_pkg" 1
                ;;
            *) apply_normal_mode "config_update" 1 ;;
        esac
        # v14.1：配置生效埋点 —— 记录日用档频率与调度档，便于运行日志核对频率/模式变更
        write_service_log "配置已生效：日用档 $(freq_summary)｜调度档=${SCHED_PROFILE:-未设置}｜压制开关=${PERF_SUPPRESS:-0}"
        CONFIG_LAST_MODIFY="$CURRENT_CONFIG_MODIFY"
        # v14.1（R2.1）：配置变更后强制下一轮重新判定，解决“游戏中新加白名单不生效”
        TOP_PKG_LAST=""
        EXIT_HIT_LAST=""
        EXIT_HIT_COUNT=0
    fi

    
    if ! read -r owner < "$PID_FILE" || [ "$owner" != "$$" ]; then
        write_service_log "检测到新的服务实例，当前实例退出"
        exit 0
    fi

    CUR_MODE=$(cat "$STATE_FILE" 2>/dev/null)
    CUR_MODE=${CUR_MODE:-normal}
    if [ "$CUR_MODE" = unlock ]; then
        TOP_PKG=""
    else
        get_top_package
        TOP_PKG="$TOP_PKG_RESULT"
    fi
    CUR_GAME_PKG=""
    CUR_CUSTOM_PKG=""
    [ "$CUR_MODE" = game ] && [ -r "$MODDIR/current_game_pkg" ] && read -r CUR_GAME_PKG < "$MODDIR/current_game_pkg"
    [ "$CUR_MODE" = custom ] && [ -r "$MODDIR/current_custom_pkg" ] && read -r CUR_CUSTOM_PKG < "$MODDIR/current_custom_pkg"

    # 周期复核（R2.2）：每 GAME_RECHECK_TURNS 轮强制重新判定一次，兜底采集抖动
    RECHECK_NOW=0
    if [ "$GAME_RECHECK_TURNS" -gt 0 ] && [ $((LOOP_TURNS % GAME_RECHECK_TURNS)) -eq 0 ]; then
        RECHECK_NOW=1
    fi
    RECHECK_QUIET=0
    [ "$RECHECK_NOW" = "1" ] && RECHECK_QUIET=1

    # v14.1：unlock（全部原厂）为手动强制态 —— 主循环不再自动切档，保持到用户主动「恢复日常限频」
    if [ "$CUR_MODE" = "unlock" ]; then
        TOP_PKG_LAST="$TOP_PKG"
        EXIT_HIT_LAST=""
        EXIT_HIT_COUNT=0
    elif [ -n "$TOP_PKG" ]; then
        PKG_CLASS="normal"
        if is_custom_pkg "$TOP_PKG"; then
            PKG_CLASS="custom"
        elif is_game_pkg "$TOP_PKG"; then
            PKG_CLASS="game"
        fi

        PKG_CHANGED=0
        [ "$TOP_PKG" != "$TOP_PKG_LAST" ] && PKG_CHANGED=1

        if [ "$PKG_CLASS" = "game" ]; then
            # R3.1：命中白名单 → 立即进入游戏模式（不受“变化才判定”限制，抖动计数清零）
            EXIT_HIT_LAST=""
            EXIT_HIT_COUNT=0
            if [ "$CUR_MODE" != "game" ] || [ "$TOP_PKG" != "$CUR_GAME_PKG" ] || [ "$RECHECK_NOW" = "1" ]; then
                write_service_log "判定结果：最终状态=game｜命中包=$TOP_PKG｜来源=$(source_of "$TOP_PKG")｜候选包=${TOP_CANDIDATES# }"
                apply_game_mode "$TOP_PKG" 1 "$RECHECK_QUIET"
            fi
        elif [ "$PKG_CLASS" = "custom" ]; then
            EXIT_HIT_LAST=""
            EXIT_HIT_COUNT=0
            if [ "$CUR_MODE" != "custom" ] || [ "$TOP_PKG" != "$CUR_CUSTOM_PKG" ] || [ "$RECHECK_NOW" = "1" ]; then
                write_service_log "判定结果：最终状态=custom｜命中包=$TOP_PKG｜来源=$(source_of "$TOP_PKG")"
                apply_custom_mode "$TOP_PKG" 1 "$RECHECK_QUIET"
            fi
        else
            # 非白名单 / 非自定义应用
            if [ "$CUR_MODE" = "game" ] || [ "$CUR_MODE" = "custom" ]; then
                # R3.2：退出需连续 GAME_EXIT_CONFIRM 轮检测到同一非白名单包（抖动抑制）
                if [ "$TOP_PKG" = "$EXIT_HIT_LAST" ]; then
                    EXIT_HIT_COUNT=$((EXIT_HIT_COUNT + 1))
                else
                    EXIT_HIT_LAST="$TOP_PKG"
                    EXIT_HIT_COUNT=1
                fi
                # R3.3：游戏模式下白名单进程仍存活 → 保持游戏模式
                if [ "$CUR_MODE" = "game" ] && whitelist_alive_cached; then
                    EXIT_HIT_LAST=""
                    EXIT_HIT_COUNT=0
                elif [ "$EXIT_HIT_COUNT" -ge "$GAME_EXIT_CONFIRM" ]; then
                    write_service_log "判定结果：最终状态=normal｜前台=$TOP_PKG（连续 ${EXIT_HIT_COUNT} 轮非白名单）"
                    apply_normal_mode "$TOP_PKG" 1
                    EXIT_HIT_LAST=""
                    EXIT_HIT_COUNT=0
                fi
            elif [ "$PKG_CHANGED" = "1" ]; then
                apply_normal_mode "$TOP_PKG"
            elif [ "$RECHECK_NOW" = "1" ] && [ "$CUR_MODE" = "normal" ]; then
                apply_normal_mode "$TOP_PKG" 1 1
            fi
        fi
        TOP_PKG_LAST="$TOP_PKG"
    else
        # 未采集到有效前台包（空 / 全部为噪声包）→ v14.1：按「非白名单前台」处理，默认回落日用限频
        if [ "$CUR_MODE" = "game" ] && whitelist_alive_cached; then
            EXIT_HIT_LAST=""
            EXIT_HIT_COUNT=0
        elif [ "$CUR_MODE" = "game" ] || [ "$CUR_MODE" = "custom" ]; then
            if [ "$EXIT_HIT_LAST" = "__NO_PKG__" ]; then
                EXIT_HIT_COUNT=$((EXIT_HIT_COUNT + 1))
            else
                EXIT_HIT_LAST="__NO_PKG__"
                EXIT_HIT_COUNT=1
            fi
            if [ "$EXIT_HIT_COUNT" -ge "$GAME_EXIT_CONFIRM" ]; then
                write_service_log "前台包名连续 ${EXIT_HIT_COUNT} 轮未采集到，默认回落日常限频"
                apply_normal_mode "" 1
                EXIT_HIT_LAST=""
                EXIT_HIT_COUNT=0
            fi
        fi
    fi

    # v14.1：性能压制（仅 CPU）—— 每轮按当前模式与负载维护压制状态
    #   压制生效范围：日常限频（state=normal）+ 游戏白名单期（state=game），压制基准随模式取日用档 / 游戏档上限
    apply_suppress "$CUR_MODE"

    # v14.1：软化值校验覆盖日常限频与游戏白名单期（两态下 apply_suppress 均保持软化值，失配时可补写）
    SYSFS_VERIFY_TURNS=$((SYSFS_VERIFY_TURNS + 1))
    _verify_interval="${SYSFS_VERIFY_INTERVAL:-5}"
    case "$_verify_interval" in ''|*[!0-9]*|0) _verify_interval=5 ;; esac
    if [ "$CONFIG_RELOADED" = "1" ] || [ "$SYSFS_VERIFY_TURNS" -ge "$_verify_interval" ]; then
        case "$CUR_MODE" in
            normal|game)
                # 压制软化开启时由 suppress_rate_sync 单独复核，避免同一轮重复读取节点。
                if [ "$PERF_SUPPRESS" != "1" ] || [ "$SUPPRESS_RATE_ACTIVE" != "1" ]; then
                    verify_sched_param
                fi
                ;;
        esac
        SYSFS_VERIFY_TURNS=0
    fi

    clean_logs
    sleep $CHECK_INTERVAL
done
