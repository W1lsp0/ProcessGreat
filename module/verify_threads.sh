#!/system/bin/sh
# ===========================================================================
#  AppOpt 线程规则「真机核对」工具  v1.1
#  作用：把 applist.conf 里每条线程规则，拿去和本机真实存在的线程 comm 逐条比对，
#        直接给出「存在 / 不存在」的结论，而不是靠猜。
#  原理：/proc/<pid>/task/<tid>/stat 的第 2 字段就是内核对线程的 comm（前 15 字节），
#        与 AppOpt 内核匹配时使用的字符串完全一致，所以比对结果就是最终事实。
#
#  用法（必须 root）：
#      su -c sh /data/adb/modules/ProcessGreat/verify_threads.sh
#  要点：先打开要核对的 App / 游戏，让它在后台跑起来再执行（未运行的包会标记为跳过）
#  可选环境变量：
#      CONF=/路径/applist.conf   指定规则文件
#      OUTDIR=/data/local/tmp    报告输出目录
#
#  输出：
#      /data/local/tmp/appopt_thread_report.txt   人读报告
#      /data/local/tmp/appopt_threads.dump        原始线程快照（可回传分析）
# ===========================================================================

CONF="${CONF:-/data/adb/modules/ProcessGreat/applist.conf}"
OUTDIR="${OUTDIR:-/data/local/tmp}"
DUMP="$OUTDIR/appopt_threads.dump"
REPORT="$OUTDIR/appopt_thread_report.txt"
PKGS="$OUTDIR/.ao_pkgs"
RULES="$OUTDIR/.ao_rules"

TIMEOUT_S=120

if [ "$(id -u 2>/dev/null)" != "0" ]; then
    echo "需要 root：su -c sh $0"
    exit 1
fi
if [ ! -r "$CONF" ]; then
    echo "找不到规则文件：$CONF"
    echo "可用 CONF=/路径/applist.conf sh $0 指定"
    exit 1
fi

# ---------------------------------------------------------------------------
# 1. 拆规则（与内核解析口径一致：pkg{线程}=cpu / pkg=cpu，# 为注释）
# ---------------------------------------------------------------------------
awk '
function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
{
    line = $0
    sub(/\r$/, "", line)
    sub(/^[ \t]+/, "", line)
    if (line == "" || substr(line, 1, 1) == "#") next
    if (match(line, /[ \t]#/)) line = substr(line, 1, RSTART - 1)
    sub(/[ \t]+$/, "", line)
    if (line == "") next
    p = index(line, "{")
    if (p > 0) {
        q = index(substr(line, p), "}")
        if (q == 0) next
        q = p + q - 1
        pkg = trim(substr(line, 1, p - 1))
        pat = trim(substr(line, p + 1, q - p - 1))
        rest = trim(substr(line, q + 1))
        if (substr(rest, 1, 1) != "=") next
        cpu = trim(substr(rest, 2))
        if (pkg == "" || pat == "" || cpu == "") next
        printf "%s|T|%s|%s\n", pkg, pat, cpu
    } else {
        e = 0
        for (i = length(line); i > 0; i--) if (substr(line, i, 1) == "=") { e = i; break }
        if (e == 0) next
        pkg = trim(substr(line, 1, e - 1))
        cpu = trim(substr(line, e + 1))
        if (pkg == "" || cpu == "") next
        printf "%s|B|-|%s\n", pkg, cpu
    }
}' "$CONF" > "$RULES"

awk -F'|' '$2=="T" { print $1 }' "$RULES" | sort -u > "$PKGS"

RULE_N=$(grep -c '|T|' "$RULES" 2>/dev/null)
PKG_N=$(wc -l < "$PKGS" | tr -d ' ')

echo "规则文件 : $CONF"
echo "线程规则 : $RULE_N 条，配置包 $PKG_N 个"
echo "正在扫描 /proc（上限 ${TIMEOUT_S}s，请让目标 App 保持运行）…"

# ---------------------------------------------------------------------------
# 2. 抓真实线程快照：pkg \t tid \t <stat 原始行>
#    stat 第 2 字段（括号内）= comm；括号后第 12/13 字段 = utime/stime
# ---------------------------------------------------------------------------
: > "$DUMP"
start=$(date +%s)
scan_count=0
proc_count=0

for d in /proc/[0-9]*; do
    [ -r "$d/cmdline" ] || continue
    cmd=$(tr '\0' '\n' 2>/dev/null < "$d/cmdline" | head -n 1)
    [ -n "$cmd" ] || continue
    grep -qxF -- "$cmd" "$PKGS" || continue
    proc_count=$((proc_count + 1))
    for t in "$d"/task/*; do
        [ -r "$t/stat" ] || continue
        tid=${t##*/}
        printf '%s\t%s\t' "$cmd" "$tid" >> "$DUMP"
        cat "$t/stat" 2>/dev/null >> "$DUMP"
        scan_count=$((scan_count + 1))
    done
    now=$(date +%s)
    [ $((now - start)) -ge "$TIMEOUT_S" ] && break
done

echo "已抓取 $proc_count 个进程 / $scan_count 条线程"

if [ "$scan_count" -eq 0 ]; then
    echo "没有抓到任何目标进程：配置里的 App 都没在运行，先打开再重跑。"
    exit 2
fi

# ---------------------------------------------------------------------------
# 3. 逐条比对并出报告
# ---------------------------------------------------------------------------
awk -F'\t' -v RULES="$RULES" -v DUMP="$DUMP" -v REP="$REPORT" -v CONF="$CONF" '
function glob2re(g,   re, i, c, n, cls, j) {
    re = ""; n = length(g)
    for (i = 1; i <= n; i++) {
        c = substr(g, i, 1)
        if (c == "*") re = re ".*"
        else if (c == "?") re = re "."
        else if (c == "[") {
            j = index(substr(g, i + 1), "]")
            if (j == 0) { re = re "\\[" }
            else {
                cls = substr(g, i + 1, j - 1)
                i = i + j
                if (substr(cls, 1, 1) == "!") cls = "^" substr(cls, 2)
                gsub(/\\/, "\\\\", cls)
                re = re "[" cls "]"
            }
        }
        else if (c ~ /[.^$+(){}|\\]/) re = re "\\" c
        else re = re c
    }
    return "^" re "$"
}

# 建议写法：把「实例化尾巴」去掉再补 *，避免生成 {Job.Worker 0} 这种只对一次启动有效的规则
function suggest(c,   s) {
    s = c
    if (s ~ / [0-9]+$/) { sub(/ [0-9]+$/, "", s); return s "*" }
    if (s ~ /[-_][0-9]+$/) { sub(/[-_][0-9]+$/, "", s); return s "*" }
    if (s ~ /[0-9]+$/) { sub(/[0-9]+$/, "", s); return s "*" }
    if (length(s) >= 15) return substr(s, 1, 12) "*"
    return s
}

BEGIN {
    nr = 0
    while ((getline ln < RULES) > 0) {
        split(ln, f, "|")
        if (f[2] != "T") continue
        nr++
        R_PKG[nr] = f[1]; R_PAT[nr] = f[3]; R_CPU[nr] = f[4]
        R_RE[nr] = glob2re(f[3])
        R_HIT[nr] = 0
        PKG_HAS[f[1]] = 1
    }
    NTH = 0
}

{
    pkg = $1; tid = $2; st = $3
    for (i = 4; i <= NF; i++) st = st "\t" $i
    p1 = index(st, "(")
    p2 = 0
    for (i = length(st); i > 0; i--) if (substr(st, i, 1) == ")") { p2 = i; break }
    if (p1 == 0 || p2 <= p1) next
    comm = substr(st, p1 + 1, p2 - p1 - 1)
    rest = substr(st, p2 + 1)
    sub(/^[ \t]+/, "", rest)
    split(rest, g, " ")
    ticks = (g[12] + 0) + (g[13] + 0)

    NTH++
    TH_PKG[NTH] = pkg; TH_TID[NTH] = tid; TH_COMM[NTH] = comm; TH_TICK[NTH] = ticks
    PKG_THREADS[pkg]++
    PKG_TOTAL[pkg] += ticks

    matched = ""
    for (r = 1; r <= nr; r++) {
        if (R_PKG[r] != pkg) continue
        if (comm !~ R_RE[r]) continue
        R_HIT[r]++
        if (R_HIT_CM[r] == "") R_HIT_CM[r] = comm
        if (matched != "") matched = matched " "
        matched = matched "{" R_PAT[r] "}"
    }
    TH_MATCH[NTH] = matched
}

END {
    printf "" > REP
    print "===================================================================" > REP
    print " AppOpt 线程规则真机核对报告" > REP
    print " 规则文件: " CONF > REP
    printf " 线程快照: 抓到 %d 条线程 / %d 个进程（配置内共 %d 个包）\n", NTH, length(PKG_THREADS), length(PKG_HAS) > REP
    print " 判读:  √=本机确有该线程   ×=包在跑但找不到这个线程名   —=包没运行，本次跳过" > REP
    print "===================================================================" > REP
    print "" > REP

    print "【一】逐条规则核对" > REP
    curp = ""
    hit_total = 0; miss_total = 0; skip_total = 0
    for (r = 1; r <= nr; r++) {
        if (R_PKG[r] != curp) {
            curp = R_PKG[r]
            tcnt = 0
            if (curp in PKG_THREADS) tcnt = PKG_THREADS[curp]
            printf "\n%s  (%d 条线程)\n", curp, tcnt > REP
        }
        if (!(R_PKG[r] in PKG_THREADS)) {
            skip_total++
            printf "   — {%s}=%-8s  包未运行，跳过\n", R_PAT[r], R_CPU[r] > REP
        } else if (R_HIT[r] > 0) {
            hit_total++
            printf "   √ {%s}=%-8s  实际线程: %s（%d 条命中）\n", R_PAT[r], R_CPU[r], R_HIT_CM[r], R_HIT[r] > REP
        } else {
            miss_total++
            printf "   × {%s}=%-8s  本机无此线程名\n", R_PAT[r], R_CPU[r] > REP
        }
    }

    print "" > REP
    print "-------------------------------------------------------------------" > REP
    printf " 结论: 命中 %d 条 | 不存在 %d 条 | 未运行跳过 %d 条 | 合计 %d 条\n", hit_total, miss_total, skip_total, nr > REP
    print "-------------------------------------------------------------------" > REP
    print "" > REP

    # 热点未覆盖线程：占进程自身 CPU 3% 以上才列出
    print "【二】热点线程未被任何线程规则覆盖（占该进程 CPU 3% 以上，按总量排序前 25）" > REP
    print "  这些线程会回落到包级规则或系统默认调度，如需精调可照右侧建议补一行" > REP
    m = 0
    for (i = 1; i <= NTH; i++) {
        if (TH_MATCH[i] != "") continue
        if (TH_TICK[i] <= 0) continue
        if (TH_TICK[i] * 100 < PKG_TOTAL[TH_PKG[i]] * 3) continue
        m++
        U_PKG[m] = TH_PKG[i]; U_COMM[m] = TH_COMM[i]; U_TICK[m] = TH_TICK[i]
    }
    top = m
    if (top > 25) top = 25
    for (i = 1; i <= top; i++) {
        best = i
        for (j = i + 1; j <= m; j++) if (U_TICK[j] > U_TICK[best]) best = j
        t1 = U_TICK[i]; U_TICK[i] = U_TICK[best]; U_TICK[best] = t1
        t2 = U_PKG[i]; U_PKG[i] = U_PKG[best]; U_PKG[best] = t2
        t3 = U_COMM[i]; U_COMM[i] = U_COMM[best]; U_COMM[best] = t3
    }
    for (i = 1; i <= top; i++) {
        pct = 0
        if (PKG_TOTAL[U_PKG[i]] > 0) pct = U_TICK[i] * 100 / PKG_TOTAL[U_PKG[i]]
        printf "   %-40s %-20s %5.1f%%  建议: %s{%s}=3-5\n", U_PKG[i], "[" U_COMM[i] "]", pct, U_PKG[i], suggest(U_COMM[i]) > REP
    }
    if (top == 0) print "   （无，覆盖完整）" > REP
    print "" > REP

    print "【三】本次抓到线程的包（线程数降序）" > REP
    c = 0
    for (p in PKG_THREADS) { if (PKG_THREADS[p] < 1) continue; c++; K_NAME[c] = p; K_CNT[c] = PKG_THREADS[p] }
    for (i = 1; i <= c; i++) {
        best = i
        for (j = i + 1; j <= c; j++) if (K_CNT[j] > K_CNT[best]) best = j
        t1 = K_CNT[i]; K_CNT[i] = K_CNT[best]; K_CNT[best] = t1
        t2 = K_NAME[i]; K_NAME[i] = K_NAME[best]; K_NAME[best] = t2
    }
    for (i = 1; i <= c; i++) printf "   %-44s %d 条\n", K_NAME[i], K_CNT[i] > REP
    print "" > REP
    print "原始快照（可回传分析）: " DUMP > REP

    close(REP)
    printf "命中 %d | 不存在 %d | 跳过 %d | 合计 %d\n", hit_total, miss_total, skip_total, nr
}'

echo ""
echo "报告: $REPORT"
echo "快照: $DUMP"
echo ""
echo "===== 报告正文 ====="
cat "$REPORT"
