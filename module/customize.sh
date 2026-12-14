#!/system/bin/sh
SKIPUNZIP=0
case "$ARCH" in arm|arm64) ;; *) abort "! ProcessGreat 仅支持 ARM 和 ARM64" ;; esac
PG_ROOT=/data/adb/modules/ProcessGreat
PG_THREADS="$PG_ROOT"
PG_FREQ="$PG_ROOT"
[ -f "$PG_THREADS/applist.conf" ] || PG_THREADS=/data/adb/modules/AppOpt
[ -f "$PG_FREQ/module.conf" ] || PG_FREQ=/data/adb/modules/snapdragon_full_arch
ui_print "- ProcessGreat · 线程优化与动态限频"
for legacy in AppOpt snapdragon_full_arch; do
    d="/data/adb/modules/$legacy"
    if [ -f "$d/module.prop" ] && [ ! -f "$d/disable" ]; then
        ui_print "! 请在重启前停用 $legacy，否则 ProcessGreat 将跳过对应功能"
    fi
done
set_perm_recursive "$MODPATH" 0 0 0755 0644
. "$MODPATH/install/threads.sh"
for name in apptype.json ruleorder.json; do
    if [ -f "$PG_THREADS/$name" ] && [ "$PG_THREADS" != "$MODPATH" ]; then
        cp "$PG_THREADS/$name" "$MODPATH/$name" || abort "! 无法迁移 $name"
    fi
done
. "$MODPATH/install/frequency.sh"
set_perm "$MODPATH/frequency.sh" 0 0 0755
set_perm "$MODPATH/verify_threads.sh" 0 0 0755
ui_print "- ProcessGreat 已配置完成。重启后从模块管理器打开 WebUI。"
