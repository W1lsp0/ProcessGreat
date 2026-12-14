#!/system/bin/sh
umask 022
# 旧模块仍启用时让出对应的控制权，避免两个服务反复写入同一配置。
legacy_active() {
    local d="/data/adb/modules/$1"
    [ -f "$d/module.prop" ] && [ ! -f "$d/disable" ] && [ ! -f "$d/remove" ]
}
legacy_active AppOpt && exit 0
# AppOpt 模块卸载回调
# 目的：卸载后把仍被限制在 AppOpt cpuset 中的线程迁回根 cpuset，
# 并恢复其 CPU 亲和性到全部在线核心，避免卸载后仍保留旧绑定
MODDIR=${0%/*}
BASE=/dev/cpuset/AppOpt

# 1. 停止主进程与保活守护
: > "$MODDIR/.uninstalling"
owner=$(cat "$MODDIR/supervisor.lock/pid" 2>/dev/null)
case "$owner" in
    ''|*[!0-9]*) ;;
    *) if [ -r "/proc/$owner/cmdline" ] &&
           tr '\0' '\n' < "/proc/$owner/cmdline" | grep -Fxq "$MODDIR/service.sh"; then
           kill "$owner" 2>/dev/null
       fi ;;
esac
for p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
    [ "$p" = "$$" ] && continue
    [ -r "/proc/$p/exe" ] || continue
    t=$(readlink "/proc/$p/exe" 2>/dev/null)
    case "$t" in
        "$MODDIR"/AppOpt*) kill -9 "$p" >/dev/null 2>&1 ;;
    esac
done

# 2. 收集仍留在 AppOpt cpuset 内的线程
TID_LIST=""
if [ -d "$BASE" ]; then
    for t in $(find "$BASE" -name tasks 2>/dev/null); do
        TID_LIST="$TID_LIST $(cat "$t" 2>/dev/null)"
    done
fi

# 3. 迁回根 cpuset
if [ -n "$TID_LIST" ]; then
    for tid in $TID_LIST; do
        echo "$tid" > /dev/cpuset/tasks 2>/dev/null
    done
fi

# 4. 恢复亲和性到全部在线核心
ALL_CORE=$(cat /sys/devices/system/cpu/present 2>/dev/null)
if [ -n "$ALL_CORE" ] && [ -n "$TID_LIST" ]; then
    for tid in $TID_LIST; do
        [ -d "/proc/$tid" ] || continue
        taskset -cp "$ALL_CORE" "$tid" >/dev/null 2>&1
    done
fi

# 5. 清理 cpuset 目录树（先子后父）
if [ -d "$BASE" ]; then
    for d in $(find "$BASE" -mindepth 1 -type d 2>/dev/null | sort -r); do
        rmdir "$d" >/dev/null 2>&1
    done
    rmdir "$BASE" >/dev/null 2>&1
fi

exit 0
