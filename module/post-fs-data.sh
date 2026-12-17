#!/system/bin/sh
umask 022
# 旧模块仍启用时让出对应的控制权，避免两个服务反复写入同一配置。
legacy_active() {
    local d="/data/adb/modules/$1"
    [ -f "$d/module.prop" ] && [ ! -f "$d/disable" ] && [ ! -f "$d/remove" ]
}
legacy_active snapdragon_full_arch && exit 0
MODDIR=${0%/*}
LOG_FILE="$MODDIR/运行日志.log"
STATE_FILE="$MODDIR/current_state"
FREQ_CHMOD_NODES=" "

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
        # 不记录失败日志
        return 1
    fi
}

write_boot_log() {
    # v14.1：与 service.sh 日志口径统一 —— 去掉模块名前缀（含版本名残留），改为「[时间] [BOOT] 内容」
    echo "[$(get_timestamp)] [BOOT] $1" >> "$LOG_FILE"
}

wait_for_node() {
    local node_path="$1"
    local max_wait=15
    local wait_count=0
    while [ ! -f "$node_path" ] && [ $wait_count -lt $max_wait ]; do
        sleep 0.5
        wait_count=$((wait_count+1))
    done
    [ -f "$node_path" ] && return 0 || return 1
}

write_cpu_nodes_for_cores() {
    local cores="$1" node="$2" value="$3" core path written=" "
    for core in $cores; do
        path=$(cpu_policy_path "$core" 2>/dev/null)
        [ -n "$path" ] || continue
        case "$written" in *" $path "*) continue ;; esac
        written="$written$path "
        wait_for_node "$path/$node" || continue
        write_freq_with_verify "$path/$node" "$value"
    done
}

# 安装阶段已缓存每个集群的首个 policy。先使用缓存，再扫描其余核心，
# 这样 policy-only 内核在开机阶段仍能覆盖多个 policy，同时少做一次探测。
write_cpu_nodes_for_cluster() {
    local cid="$1" node="$2" value="$3" cores="" cached="" path written=" " core
    eval "cores=\${CLUSTER_${cid}_CORES:-}"
    eval "cached=\${CLUSTER_${cid}_CPU_PATH:-}"
    if [ -n "$cached" ] && [ -d "$cached" ]; then
        wait_for_node "$cached/$node" && write_freq_with_verify "$cached/$node" "$value"
        written="$written$cached "
    fi
    for core in $cores; do
        path=$(cpu_policy_path "$core" 2>/dev/null)
        [ -n "$path" ] || continue
        case "$written" in *" $path "*) continue ;; esac
        written="$written$path "
        wait_for_node "$path/$node" || continue
        write_freq_with_verify "$path/$node" "$value"
    done
}

apply_cluster_min() {
    local cid="$1"
    local cores=""
    local CPU_PATH=""
    eval "target_min=\$CLUSTER_${cid}_MIN"
    eval "cores=\$CLUSTER_${cid}_CORES"
    case "$target_min" in ''|*[!0-9]*) target_min=0 ;; esac
    local core path cached written=" " v
    eval "cached=\${CLUSTER_${cid}_CPU_PATH:-}"
    if [ -n "$cached" ] && [ -d "$cached" ]; then
        if wait_for_node "$cached/scaling_min_freq"; then
            v="$target_min"
            if [ "$v" -le 0 ]; then
                v=$(cat "$cached/cpuinfo_min_freq" 2>/dev/null)
            fi
            [ -n "$v" ] && write_freq_with_verify "$cached/scaling_min_freq" "$v"
            written="$written$cached "
        fi
    fi
    for core in $cores; do
        path=$(cpu_policy_path "$core" 2>/dev/null)
        [ -n "$path" ] || continue
        case "$written" in *" $path "*) continue ;; esac
        written="$written$path "
        wait_for_node "$path/scaling_min_freq"
        v="$target_min"
        if [ "$v" -le 0 ]; then
            v=$(cat "$path/cpuinfo_min_freq" 2>/dev/null)
            [ -z "$v" ] && continue
        fi
        write_freq_with_verify "$path/scaling_min_freq" "$v"
    done
}

write_boot_log "==================== 开机锁频启动 ===================="
if [ -f "$MODDIR/module.conf" ]; then
    . "$MODDIR/module.conf"
    [ -f "$MODDIR/hardware_freqs.conf" ] && . "$MODDIR/hardware_freqs.conf"
    write_boot_log "全局配置加载成功，CPU集群数量：$CLUSTER_COUNT"
else
    write_boot_log "❌ 全局配置文件缺失，开机锁频失败"
    exit 1
fi

write_boot_log "唤醒所有CPU核心，确保频率节点可访问"
for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
    [ -f "$cpu/online" ] && echo 1 > "$cpu/online" 2>/dev/null
done
sleep 0.5

write_boot_log "开始应用开机频率范围（上限 + 可选下限，不干预原生调度）"
i=0
while [ $i -lt $CLUSTER_COUNT ]; do
    eval "cores=\$CLUSTER_${i}_CORES"
    eval "max=\$CLUSTER_${i}_MAX"
    eval "boot_min=\$CLUSTER_${i}_MIN"
    [ -z "$boot_min" ] && boot_min=0
    write_boot_log "集群$i（核心$cores）：频率范围 ${boot_min}Hz（0=无限制） ~ $max Hz"
    eval "avail_freqs=\$CLUSTER_${i}_AVAIL_FREQS"
    final_max="$max"
    if [ -n "$avail_freqs" ]; then
        best=0
        for freq in $avail_freqs; do
            if [ "$freq" -le "$final_max" ] && [ "$freq" -gt "$best" ]; then
                best=$freq
            fi
        done
        [ "$best" -gt 0 ] && final_max=$best
    fi
    write_cpu_nodes_for_cluster "$i" "scaling_max_freq" "$final_max"
    apply_cluster_min $i
    i=$((i+1))
done

if [ -d "$GPU_PATH" ]; then
    GPU_MAX_NODE=""
    [ -f "$GPU_PATH/max_gpuclk" ] && GPU_MAX_NODE="max_gpuclk"
    [ -f "$GPU_PATH/max_freq" ] && GPU_MAX_NODE="max_freq"
    [ -f "$GPU_PATH/gpu_max_freq" ] && GPU_MAX_NODE="gpu_max_freq"
    [ -f "$GPU_PATH/clock" ] && GPU_MAX_NODE="clock"
    if [ -n "$GPU_MAX_NODE" ]; then
        wait_for_node "$GPU_PATH/$GPU_MAX_NODE"
        write_freq_with_verify "$GPU_PATH/force_clk_level" 0
        write_freq_with_verify "$GPU_PATH/power_scale" 100
        write_freq_with_verify "$GPU_PATH/$GPU_MAX_NODE" "$GPU_MAX"
        write_freq_with_verify "$GPU_PATH/max_pwrlevel" "$GPU_PWR_LEVEL"
        write_boot_log "GPU锁频完成，最大频率上限 $GPU_MAX Hz"
    fi
fi

if [ "$SCHED_AVAILABLE" = "1" ]; then
    write_boot_log "开始写入调度参数（schedutil/walt rate_limit，档位：$SCHED_PROFILE）"
    si=0
    SCHED_WRITTEN_PATHS=" "
    while [ $si -lt $CLUSTER_COUNT ]; do
        eval "snode=\$CLUSTER_${si}_SCHED_PATH"
        eval "sup=\$CLUSTER_${si}_UP"
        eval "sdown=\$CLUSTER_${si}_DOWN"
        case "$sup" in ''|*[!0-9]*) sup=0 ;; esac
        case "$sdown" in ''|*[!0-9]*) sdown=0 ;; esac
        if [ -n "$snode" ]; then
            case "$SCHED_WRITTEN_PATHS" in
                *" $snode "*)
                    write_boot_log "集群$si 调度节点与已写节点相同，跳过重复写入：$snode"
                    ;;
                *)
                    SCHED_WRITTEN_PATHS="$SCHED_WRITTEN_PATHS$snode "
                    case "$SCHED_PARAM_MODE" in
                        dual)
                            wait_for_node "$snode/up_rate_limit_us"
                            write_freq_with_verify "$snode/up_rate_limit_us" "$sup"
                            wait_for_node "$snode/down_rate_limit_us"
                            write_freq_with_verify "$snode/down_rate_limit_us" "$sdown"
                            ;;
                        single)
                            sv="$sup"
                            [ "$sdown" -gt "$sv" ] && sv="$sdown"
                            wait_for_node "$snode/rate_limit_us"
                            write_freq_with_verify "$snode/rate_limit_us" "$sv"
                            ;;
                    esac
                    write_boot_log "集群$si 调度参数已应用：$snode（up=$sup down=$sdown）"
                    ;;
            esac
        else
            write_boot_log "集群$si 未探测到调度参数节点，跳过"
        fi
        si=$((si+1))
    done
    write_boot_log "调度参数写入完成（写入失败不报错，真实结果由 WebUI 校验卡片展示）"
else
    write_boot_log "调度器未启用（SCHED_AVAILABLE=$SCHED_AVAILABLE），跳过调度参数写入"
fi

echo "normal" > "$STATE_FILE"
rm -f "$MODDIR/current_custom_pkg" 2>/dev/null
write_boot_log "==================== 开机锁频完成 ===================="
