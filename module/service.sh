#!/system/bin/sh
MODDIR=${0%/*}
cd "$MODDIR" || exit 1
MODDIR=$PWD
umask 022
# 旧模块仍启用时让出对应的控制权，避免两个服务反复写入同一配置。
legacy_active() {
    local d="/data/adb/modules/$1"
    [ -f "$d/module.prop" ] && [ ! -f "$d/disable" ] && [ ! -f "$d/remove" ]
}


# 只接受本目录对应的可执行文件，避免旧 PID 被复用。
is_main() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$(readlink "/proc/$1/exe" 2>/dev/null)" = "$MODDIR/AppOpt" ]
}

# WebUI 仅请求守护进程重启，不自行启动第二份 AppOpt。
restart_main() {
    local old new i=0
    read -r old < main.pid || return 1
    is_main "$old" || return 1
    echo "$old" > restart.request || return 1
    kill "$old" || { rm -f restart.request; return 1; }
    while [ "$i" -lt 25 ]; do
        sleep 0.2
        if [ -s main.pid ] && read -r new < main.pid && [ "$new" != "$old" ] && is_main "$new"; then
            echo "$new"
            return 0
        fi
        i=$((i+1))
    done
    return 1
}

case "$1" in
    --restart) restart_main; exit $? ;;
    --supervise) ;;
    *)
        if ! legacy_active snapdragon_full_arch; then
            sh "$MODDIR/frequency.sh" </dev/null >/dev/null 2>&1 &
        else
            echo "旧限频模块仍启用，已跳过动态限频" >> "$MODDIR/运行日志.log"
        fi
        if legacy_active AppOpt; then
            echo "旧 AppOpt 仍启用，已跳过线程服务" >> "$MODDIR/运行日志.log"
            exit 0
        fi
        # 由独立 shell 持有锁，生命周期不依赖启动脚本。
        sh "$MODDIR/service.sh" --supervise </dev/null >/dev/null 2>&1 &
        exit 0 ;;
esac

# 原子创建锁目录。旧锁需同时校验进程号和命令行。
if ! mkdir supervisor.lock 2>/dev/null; then
    [ -s supervisor.lock/pid ] || sleep 1
    owner=$(cat supervisor.lock/pid 2>/dev/null)
    case "$owner" in
        ''|*[!0-9]*) ;;
        *) if [ "$owner" != "$$" ] && [ -r "/proc/$owner/cmdline" ] &&
               tr '\0' '\n' < "/proc/$owner/cmdline" | grep -Fxq "$MODDIR/service.sh" &&
               tr '\0' '\n' < "/proc/$owner/cmdline" | grep -Fxq -- '--supervise'; then
               exit 0
           fi ;;
    esac
    rm -f supervisor.lock/pid
    rmdir supervisor.lock 2>/dev/null && mkdir supervisor.lock || exit 0
fi
echo $$ > supervisor.lock/pid
cleanup() {
    if [ -n "$child" ] && is_main "$child"; then kill "$child"; fi
    if [ -n "$pce" ] && [ "$(readlink "/proc/$pce/exe")" = "$MODDIR/AppOpt-pce" ]; then kill "$pce"; fi
    rm -f main.pid supervisor.lock/pid restart.request
    rmdir supervisor.lock
}
trap cleanup EXIT
trap 'exit 0' INT TERM
trap '' HUP
i=9
until [ "$(getprop sys.boot_completed)" = 1 ] || [ "$i" -le 0 ]; do
    i=$((i-1))
    sleep 9
done
i=10
until [ -d /dev/cpuset ] || [ "$i" -le 0 ]; do
    i=$((i-1))
    sleep 1
done

# 守护异常中断后回收本模块留下的子进程。
for name in AppOpt AppOpt-pce; do
    for pid in $(pidof "$name" 2>/dev/null); do
        [ "$(readlink "/proc/$pid/exe")" = "$MODDIR/$name" ] && kill "$pid"
    done
done
rm -f restart.request
set --
[ -f AppOpt-ebpf ] && set -- -w
backoff=5
start_pce=1
while [ -x AppOpt ] && [ ! -f remove ] && [ ! -f .uninstalling ]; do
    read -r started rest < /proc/uptime
    "$MODDIR/AppOpt" "$@" &
    child=$!
    echo "$child" > main.pid
    # 内核不支持 proc connector 时允许旁路退出，不循环拉起。
    if [ "$start_pce" = 1 ] && [ -x AppOpt-pce ]; then
        "$MODDIR/AppOpt-pce" -s "$MODDIR/AppOpt.json" &
        pce=$!
        start_pce=0
    fi
    wait "$child"
    rm -f main.pid
    if [ -s restart.request ] && read -r requested < restart.request && [ "$requested" = "$child" ]; then
        rm -f restart.request
        child=""
        backoff=5
        continue
    fi
    child=""
    [ ! -f .uninstalling ] && [ ! -f remove ] || break
    read -r ended rest < /proc/uptime
    [ $((${ended%.*} - ${started%.*})) -lt 60 ] || backoff=5
    sleep "$backoff"
    backoff=$((backoff * 2))
    [ "$backoff" -le 30 ] || backoff=30
done
