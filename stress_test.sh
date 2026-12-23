#!/bin/bash
#=============================================================================
# stress_test.sh — 系统 CPU + 内存满负载压测 (参数全部运行时动态获取)
# 适用: 任意 x86_64 服务器 / RHEL 8.x (通用, 不写死硬件规格)
# 依赖: stress-ng 优先, 缺失时自动回退 GNU stress (由 run_all.sh 自动安装/选择)
#
# 版本变更:
#   v2.2 (2026-09-16) 依据 hpc13 现场数据修正默认比例与预警
#        实测证据: dmesg "Out of memory: Killed process 86838 (stress-ng-vm)
#                  anon-rss:259081616kB" (=247GB/单 worker) + oom_score_adj=+1000
#                  => 并非简单 ENOMEM, 而是 global OOM 级别的内存超额
#        - 默认占用 95% -> 90%: 实测单 worker RSS 比理论配额高约 9%,
#          95%×1.09 ≈ 103% 仍会 OOM; 90%×1.09 ≈ 98% 可留在物理内存内
#        - 新增 OOM 预算核算: 启动时按 配额×1.09 估算峰值并与 MemTotal+Swap 对比预警
#        - 明确以 MemTotal 为唯一基准 (空闲机 MemAvailable≈MemTotal, 不可作为安全基准)
# =============================================================================
#
#   v2.1 (2026-09-16) 修复"跑不满计划时长"问题
#        现象: stress-ng 报 "vm: calloc failed on vm_swap" /
#              "vm: gave up trying to mmap, no available memory" 后
#              "WARNING: finished prematurely after 2h35m" 提前终止 (计划 24h)
#        根因: 内存配额 = MemAvailable - 4GB ≈ 物理内存 99.8%,
#              内核 slab/页缓存/THP/监控进程/stress-ng 自身额外 calloc 无余量可用
#        修复: 1) 配额改为 min(MemTotal*VM_MEM_PCT%, MemAvailable-RESERVE_GB)
#                  (v2.2 起默认 VM_MEM_PCT=90, 见上方说明)
#              2) 单 worker 分配上限 256GB -> 128GB, 降低单次 mmap 失败概率
#              3) 启用 --oom-avoid, 由 stress-ng 主动规避 OOM
#              4) 新增提前退出自愈: 自动降配 5% 重启, 直至跑满计划时长
#=============================================================================

set -euo pipefail

#--- 显示语言自愈 (v3.1): 终端无法显示中文时自动改用英文, 彻底避免乱码 ---
# 说明: echo/printf 输出的是 UTF-8 字节, 能否显示取决于终端/控制台解码, 改 LANG 无效。
#       本地 Linux 控制台 (TERM=linux) 或 GBK 编码的 SSH 客户端会显示成乱码 ->
#       检测到这类终端时自动改用 ASCII 英文提示。
# 开关: STRESS_LANG=auto(默认) | zh(强制中文) | en(强制英文)
_STRESS_ZH=1
case "${STRESS_LANG:-auto}" in
    zh|ZH|cn) _STRESS_ZH=1 ;;
    en|EN)    _STRESS_ZH=0 ;;
    *)
        case "${TERM:-}" in
            linux|dumb|"") _STRESS_ZH=0 ;;
            *)
                case "$(locale charmap 2>/dev/null || echo unknown)" in
                    UTF-8|utf-8) _STRESS_ZH=1 ;;
                    *) _STRESS_ZH=0 ;;
                esac
                ;;
        esac
        ;;
esac
m() { if [ "$_STRESS_ZH" = "1" ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }

#------------------------------- 配置区 ---------------------------------------
# 以下全部为运行时动态获取, 不写死任何硬件参数
DURATION_HOURS=${1:-24}          # 默认 24 小时 (统一按小时输入, 范围 0.1 ~ 48, 支持小数)

# 校验: 0.1 ~ 48 小时, 支持小数 (如 0.1 / 1.5 / 24 / 48, 可带 h 后缀), 并做单位转化 (小时 -> 秒)
DURATION_HOURS=$(echo "$DURATION_HOURS" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
DURATION_HOURS="${DURATION_HOURS%h}"
if [[ ! "$DURATION_HOURS" =~ ^[0-9]+(\.[0-9]+)?$ ]] \
   || ! awk -v v="$DURATION_HOURS" 'BEGIN{ exit !(v >= 0.1 && v <= 48.0) }'; then
    echo "$(m "[ERROR] 无效的压测时长: '${1:-24}' (请输入 0.1 ~ 48 小时, 支持小数)" "[ERROR] Invalid duration: '${1:-24}' (enter 0.1 ~ 48 hours, decimals allowed)")" >&2
    exit 1
fi
DURATION_SEC=$(awk -v v="$DURATION_HOURS" 'BEGIN{ printf "%.0f", v*3600 }')

CPU_CORES=$(nproc)                # 动态读取逻辑核心数

# 日志目录需在任何可能报错的分支之前定义 (set -u 下引用未定义变量会直接退出)
LOG_DIR="/var/log/stress_test"
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/stress_$(date +%Y%m%d_%H%M%S).log"
PID_FILE="${LOG_DIR}/stress_ng.pid"

#------------------- 内存配额策略 (可用环境变量覆盖) ---------------------------
# 基准: 一律以 MemTotal 为基准。切勿以 MemAvailable 为唯一基准 —— 空闲机器上
#       MemAvailable ≈ MemTotal, v2.0 的 "MemAvailable-4GB" 实际等于 99.8% MemTotal,
#       在 2TB 机器上直接触发 global OOM, vm worker (oom_score_adj=+1000) 被 kill。
# 膨胀: 实测单个 vm worker 的 anon-rss 会比理论配额高 ~9% (额外 calloc / 页表开销),
#       故有效占用 ≈ 配额 × 1.09, 必须留出吸收这部分膨胀的空间。
# VM_MEM_PCT      : 占用物理内存的比例上限, 默认 90 (%) —— 90%×1.09≈98%, 留 ~2% + swap 兜底
# RESERVE_GB      : 至少保留给系统/内核的内存, 默认 8 (GB)
# VM_WORKER_MAX_GB: 单个 vm worker 最大分配量, 默认 128 (GB)
# VM_MEM_PCT_MIN  : 自愈降配下限, 低于此值不再重启, 默认 70 (%)
# VM_MEM_PCT_STEP : 每轮自愈降配步长, 默认 5 (%)
# AUTO_RETRY      : 提前退出是否自动降配重启 (1=启用, 0=禁用), 默认 1
VM_MEM_PCT=${VM_MEM_PCT:-90}
RESERVE_GB=${RESERVE_GB:-8}
VM_WORKER_MAX_GB=${VM_WORKER_MAX_GB:-128}
VM_MEM_PCT_MIN=${VM_MEM_PCT_MIN:-70}
VM_MEM_PCT_STEP=${VM_MEM_PCT_STEP:-5}
AUTO_RETRY=${AUTO_RETRY:-1}
VM_METHOD=${VM_METHOD:-}          # 留空 = stress-ng 默认 (all 轮换)

TOTAL_MEM_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
AVAIL_MEM_KB=$(grep MemAvailable /proc/meminfo | awk '{print $2}')
RESERVE_KB=$(( RESERVE_GB * 1024 * 1024 ))

# 按当前"占用比例"计算内存配额 (KB): 取 MemTotal*PCT% 与 MemAvailable-RESERVE 的较小值
compute_stress_mem_kb() {
    local pct="$1"
    local total_kb avail_kb by_pct by_avail
    total_kb=$(grep MemTotal /proc/meminfo | awk '{print $2}')
    avail_kb=$(grep MemAvailable /proc/meminfo | awk '{print $2}')
    by_pct=$(( total_kb * pct / 100 ))
    by_avail=$(( avail_kb - RESERVE_KB ))
    if [ "$by_avail" -lt "$by_pct" ]; then
        echo "$by_avail"
    else
        echo "$by_pct"
    fi
}

STRESS_MEM_KB=$(compute_stress_mem_kb "$VM_MEM_PCT")
# 兜底: 若计算异常, 至少压测可用内存的一半
if [ "$STRESS_MEM_KB" -lt $((1 * 1024 * 1024)) ]; then
    STRESS_MEM_KB=$((AVAIL_MEM_KB / 2))
fi

# 动态计算 vm worker 数: 每个 worker 最多分配 VM_WORKER_MAX_GB,
# 规避单进程地址空间/ulimit/单次 mmap 过大失败的风险
calc_vm_workers() {
    local mem_kb="$1"
    local n=$(( mem_kb / 1024 / 1024 / VM_WORKER_MAX_GB + 1 ))
    [ "$n" -lt 1 ] && n=1
    echo "$n"
}
VM_WORKERS=$(calc_vm_workers "$STRESS_MEM_KB")

#---------------- 压测引擎选择 -----------------------------------------------
# 优先 stress-ng; 若无则回退 GNU stress (两者参数语法不同, 分别构造)
if command -v stress-ng &>/dev/null; then
    ENGINE="stress-ng"
elif command -v stress &>/dev/null; then
    ENGINE="stress"
else
    echo "$(m "[ERROR] 未找到 stress-ng 或 stress 压测工具, 请先安装: dnf install -y stress-ng" "[ERROR] stress-ng or stress not found; install first: dnf install -y stress-ng")" | tee -a "$LOG_FILE" 2>/dev/null
    exit 1
fi

#------------------------------- 函数区 ---------------------------------------
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

# 动态读取 CPU 型号
get_cpu_model() {
    grep -m1 "model name" /proc/cpuinfo | cut -d: -f2 | sed 's/^[ \t]*//' || echo "$(m "未知 CPU" "Unknown CPU")"
}

# 读取设备序列号 (SN): 优先系统序列号, 回退主板/机箱序列号, 均无则 N/A
get_serial_number() {
    local sn=""
    for key in system-serial-number baseboard-serial-number chassis-serial-number; do
        sn=$(dmidecode -s "$key" 2>/dev/null | tr -d '\n' | sed 's/^[ \t]*//;s/[ \t]*$//')
        case "$sn" in
            ""|"Not Specified"|"None"|"Unknown"|"To Be Filled By O.E.M."|"System Serial Number"|"Base Board Serial Number"|"Chassis Serial Number")
                continue ;;
            *)
                echo "$sn"; return ;;
        esac
    done
    echo "N/A"
}

show_header() {
    log "============================================================"
    log "$(m "  系统满负载压力测试 — ${ENGINE}" "  Full-load stress test -- ${ENGINE}")"
    log "$(m "  CPU 型号: $(get_cpu_model)" "  CPU model: $(get_cpu_model)")"
    log "$(m "  CPU 逻辑核心: ${CPU_CORES} (动态读取)" "  Logical CPUs: ${CPU_CORES} (dynamic)")"
    log "$(m "  内存: 压测 ~$(( STRESS_MEM_KB / 1024 / 1024 )) GB / 可用 $(( AVAIL_MEM_KB / 1024 / 1024 )) GB / 总 $(( TOTAL_MEM_KB / 1024 / 1024 )) GB" "  Memory: stress ~$(( STRESS_MEM_KB / 1024 / 1024 )) GB / available $(( AVAIL_MEM_KB / 1024 / 1024 )) GB / total $(( TOTAL_MEM_KB / 1024 / 1024 )) GB")"
    log "$(m "  内存配额策略: min(MemTotal*${VM_MEM_PCT}%, MemAvailable-${RESERVE_GB}GB)" "  Memory quota policy: min(MemTotal*${VM_MEM_PCT}%, MemAvailable-${RESERVE_GB}GB)")"
    log "$(m "  内存 worker 数: ${VM_WORKERS} (单 worker 上限 ${VM_WORKER_MAX_GB} GB, 动态计算)" "  Memory workers: ${VM_WORKERS} (per-worker cap ${VM_WORKER_MAX_GB} GB, dynamic)")"
    log "$(m "  系统: $(cat /etc/redhat-release 2>/dev/null || echo '未知')" "  OS: $(cat /etc/redhat-release 2>/dev/null || echo 'unknown')")"
    log "$(m "  设备序列号: $(get_serial_number)" "  Serial number: $(get_serial_number)")"
    log "$(m "  持续时间: ${DURATION_HOURS} 小时 (${DURATION_SEC} 秒)" "  Duration: ${DURATION_HOURS} hours (${DURATION_SEC} s)")"
    log "$(m "  开始时间: $(date '+%Y-%m-%d %H:%M:%S')" "  Start time: $(date '+%Y-%m-%d %H:%M:%S')")"
    log "============================================================"
}

check_prerequisites() {
    log "$(m "压测引擎: ${ENGINE} ($(command -v "$ENGINE"))" "Stress engine: ${ENGINE} ($(command -v "$ENGINE"))")"

    # 动态检查 CPU 核心数 (不做任何硬件假设)
    log "$(m "检测到 CPU 逻辑核心数: ${CPU_CORES}" "Detected logical CPUs: ${CPU_CORES}")"
    if [ "$CPU_CORES" -lt 2 ]; then
        log "$(m "[WARN] 逻辑核心数异常(< 2), 请检查 CPU/超线程状态" "[WARN] Abnormal logical CPU count (< 2); check CPU / hyperthreading")"
    fi

    # 动态检查可用内存
    log "$(m "总内存: $(( TOTAL_MEM_KB / 1024 / 1024 )) GB, 可用: $(( AVAIL_MEM_KB / 1024 / 1024 )) GB" "Total memory: $(( TOTAL_MEM_KB / 1024 / 1024 )) GB, available: $(( AVAIL_MEM_KB / 1024 / 1024 )) GB")"
    log "$(m "本次压测将占用内存: ~$(( STRESS_MEM_KB / 1024 / 1024 )) GB (留 $(( (TOTAL_MEM_KB - STRESS_MEM_KB) / 1024 / 1024 )) GB 余量)" "Memory to be used: ~$(( STRESS_MEM_KB / 1024 / 1024 )) GB (leaving $(( (TOTAL_MEM_KB - STRESS_MEM_KB) / 1024 / 1024 )) GB margin)")"

    # OOM 风险预算: 实测单 worker anon-rss 比理论配额高约 9% (额外 calloc/页表),
    # 故按 QUOTA*1.09 估算实际峰值占用, 并与 MemTotal + Swap 对比提前预警
    local peak_kb=$(( STRESS_MEM_KB * 109 / 100 ))
    local swap_kb capability_kb gap_kb
    swap_kb=$(awk '/SwapTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
    capability_kb=$(( TOTAL_MEM_KB + swap_kb ))
    log "$(m "OOM 预算: 峰值估算 $(( peak_kb / 1024 / 1024 )) GB (配额×1.09) / 物理+swap 容量 $(( capability_kb / 1024 / 1024 )) GB" "OOM budget: peak estimate $(( peak_kb / 1024 / 1024 )) GB (quota x1.09) / physical+swap capacity $(( capability_kb / 1024 / 1024 )) GB")"
    if [ "$peak_kb" -gt "$TOTAL_MEM_KB" ] && [ "$peak_kb" -gt "$capability_kb" ]; then
        log "$(m "[WARN] 峰值估算已超过物理内存+swap 容量, OOM 风险高! 建议下调 VM_MEM_PCT (当前 ${VM_MEM_PCT}%)" "[WARN] Peak estimate exceeds physical memory+swap; high OOM risk! Reduce VM_MEM_PCT (currently ${VM_MEM_PCT}%)")"
    elif [ "$peak_kb" -gt "$TOTAL_MEM_KB" ]; then
        gap_kb=$(( capability_kb - peak_kb ))
        log "$(m "[WARN] 峰值估算超过物理内存, 将依赖 swap 兜底 (剩余 headroom $(( gap_kb / 1024 / 1024 )) GB)" "[WARN] Peak estimate exceeds physical memory; will rely on swap (headroom left $(( gap_kb / 1024 / 1024 )) GB)")"
        log "$(m "       内存稳定性压测建议前置执行 swapoff -a, 或下调 VM_MEM_PCT" "       For memory stability test, run swapoff -a first, or reduce VM_MEM_PCT")"
    else
        gap_kb=$(( TOTAL_MEM_KB - peak_kb ))
        log "$(m "OOM 预算检查通过, 物理内存内剩余 headroom: $(( gap_kb / 1024 / 1024 )) GB" "OOM budget check passed; headroom inside physical memory: $(( gap_kb / 1024 / 1024 )) GB")"
    fi

    # 输出 overcommit / swap 相关内核参数, 便于事后分析 mmap 失败
    local oc mf sw
    oc=$(sysctl -n vm.overcommit_memory 2>/dev/null || echo "?")
    mf=$(sysctl -n vm.min_free_kbytes 2>/dev/null || echo "?")
    sw=$(awk '/SwapTotal/{print $2}' /proc/meminfo 2>/dev/null || echo "?")
    log "$(m "内核参数: vm.overcommit_memory=${oc}, vm.min_free_kbytes=${mf} kB, SwapTotal=${sw} kB" "Kernel params: vm.overcommit_memory=${oc}, vm.min_free_kbytes=${mf} kB, SwapTotal=${sw} kB")"
}

# 检测 stress-ng 是否支持某参数 (老版本如 0.15.00 不支持 --vm-stride 等)
stress_ng_supports() {
    "$ENGINE" --help 2>&1 | grep -q -- "$1"
}

# 启动压测: $1 = 本轮运行时长(秒), $2 = 本轮内存占用比例(%)
start_stress() {
    local run_sec="$1"
    local pct="$2"

    STRESS_MEM_KB=$(compute_stress_mem_kb "$pct")
    VM_WORKERS=$(calc_vm_workers "$STRESS_MEM_KB")
    local mem_b=$(( STRESS_MEM_KB * 1024 ))
    local vm_bytes_per_worker_kb=$(( STRESS_MEM_KB / VM_WORKERS ))

    log "$(m "启动 ${ENGINE} 压测 (本轮 ${run_sec}s, 内存配额 ${pct}% ≈ $(( STRESS_MEM_KB / 1024 / 1024 )) GB, ${VM_WORKERS} workers)..." "Starting ${ENGINE} stress (run ${run_sec}s, memory quota ${pct}% ~ $(( STRESS_MEM_KB / 1024 / 1024 )) GB, ${VM_WORKERS} workers)...")"

    # CPU 满载: --cpu 使用全部逻辑核(动态), stress-ng 额外用 --cpu-method all 轮换算法
    # 内存满载: --vm ${VM_WORKERS} 个 worker(动态) + --vm-bytes 传总量
    #           (stress-ng 把总量均分给各 worker; 切勿传"每 worker 量"否则内存压不满)
    #           stress-ng 用 --vm-keep 保持占用; GNU stress 用 --vm-hang 保持占用
    # --oom-avoid: 让 stress-ng 主动规避 OOM, 防止 vm worker 因分配失败提前退出
    # --timeout: 控制本轮运行时长
    if [ "$ENGINE" = "stress-ng" ]; then
        local -a SNG_ARGS=()
        SNG_ARGS+=(--cpu "$CPU_CORES")
        SNG_ARGS+=(--cpu-method all)
        SNG_ARGS+=(--cpu-load 100)
        SNG_ARGS+=(--vm "$VM_WORKERS")
        SNG_ARGS+=(--vm-bytes "${mem_b}"B)
        SNG_ARGS+=(--vm-keep)
        if stress_ng_supports "oom-avoid"; then
            SNG_ARGS+=(--oom-avoid)
        fi
        if [ -n "$VM_METHOD" ] && stress_ng_supports "vm-method"; then
            SNG_ARGS+=(--vm-method "$VM_METHOD")
        fi
        if stress_ng_supports "vm-stride"; then
            SNG_ARGS+=(--vm-stride 4096)
        else
            log "$(m "[提示] 当前 stress-ng 版本不支持 --vm-stride, 已自动跳过 (不影响内存满载)" "[INFO] Current stress-ng lacks --vm-stride; skipped automatically (no impact on memory load)")"
        fi
        SNG_ARGS+=(--metrics-brief)
        SNG_ARGS+=(--timeout "$run_sec")
        if stress_ng_supports "temp-path"; then
            SNG_ARGS+=(--temp-path "$LOG_DIR")
        fi
        SNG_ARGS+=(--log-file "$LOG_FILE")
        # 屏蔽 stress-ng 的 info 级别日志刷屏 (如 256 个 cpu worker 因 --cpu-method all
        # 各打印一条提示), 仅保留 warn/error 与最终 metrics;
        # 完整日志 (含 info 与 metrics) 已由 --log-file 写入文件, 不影响事后排查
        stress-ng "${SNG_ARGS[@]}" 2> >(grep --line-buffered -v 'stress-ng: info:' >&2) &
    else
        # GNU stress 1.0.4 参数: --vm-hang 让 worker 分配后挂起 60s, 保持内存占用
        stress \
            --cpu "$CPU_CORES" \
            --vm "$VM_WORKERS" \
            --vm-bytes "${vm_bytes_per_worker_kb}"K \
            --vm-hang 60 \
            --timeout "$run_sec" &
    fi

    local pid=$!
    echo "$pid" > "$PID_FILE"
    log "$(m "${ENGINE} 已启动, PID: ${pid}" "${ENGINE} started, PID: ${pid}")"
    log "$(m "PID 文件: ${PID_FILE}" "PID file: ${PID_FILE}")"

    # 等待几秒确认进程存活
    sleep 3
    if kill -0 "$pid" 2>/dev/null; then
        log "$(m "${ENGINE} 进程运行正常" "${ENGINE} process is running")"
    else
        log "$(m "[ERROR] ${ENGINE} 启动失败! 请检查日志: ${LOG_FILE}" "[ERROR] ${ENGINE} failed to start! Check log: ${LOG_FILE}")"
        return 1
    fi
    return 0
}

stop_stress() {
    if [ -f "$PID_FILE" ]; then
        local pid=$(cat "$PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            log "$(m "停止 ${ENGINE} (PID: ${pid})..." "Stopping ${ENGINE} (PID: ${pid})...")"
            kill -TERM "$pid" 2>/dev/null || true
            sleep 5
            kill -KILL "$pid" 2>/dev/null || true
            log "$(m "${ENGINE} 已停止" "${ENGINE} stopped")"
        else
            log "$(m "${ENGINE} 进程已不存在" "${ENGINE} process no longer exists")"
        fi
        rm -f "$PID_FILE"
    fi

    # 兜底: 杀死所有残留压测进程 (兼容 stress-ng 与 GNU stress)
    pkill -f "stress-ng.*--cpu" 2>/dev/null || true
    pkill -f "stress --cpu" 2>/dev/null || true
    log "$(m "清理完成" "Cleanup done")"
}

show_summary() {
    log "============================================================"
    log "$(m "  压测结束时间: $(date '+%Y-%m-%d %H:%M:%S')" "  End time: $(date '+%Y-%m-%d %H:%M:%S')")"
    log "$(m "  详细日志: ${LOG_FILE}" "  Detail log: ${LOG_FILE}")"
    log "============================================================"

    # 输出系统状态快照
    log "$(m "--- 系统状态快照 ---" "--- System status snapshot ---")"
    log "$(m "CPU 使用率:" "CPU usage:")"
    top -bn1 | head -5 | tee -a "$LOG_FILE"
    log "$(m "内存使用:" "Memory usage:")"
    free -h | tee -a "$LOG_FILE"
    log "$(m "系统负载:" "Load average:")"
    cat /proc/loadavg | tee -a "$LOG_FILE"

    # OOM / 分配失败排查线索
    log "$(m "--- OOM / 内存分配失败线索 ---" "--- OOM / allocation failure clues ---")"
    local oom_hit=0
    if dmesg -T 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process' | tail -20 | tee -a "$LOG_FILE"; then
        oom_hit=1
    fi
    if [ "$oom_hit" = "0" ]; then
        log "$(m "(dmesg 中未检索到 OOM 记录, 或当前无 dmesg 权限)" "(no OOM records in dmesg, or no dmesg permission)")"
    fi
    log "$(m "温度传感器 (如可用):" "Temperature sensors (if available):")"
    sensors 2>/dev/null | tee -a "$(m "$LOG_FILE" || log "(sensors 未安装, 跳过温度读取)" "(sensors not installed; skip temperature)")"
}

#------------------------------- 信号处理 -------------------------------------
trap 'log "$(m "收到中断信号, 停止压测..." "Received signal, stopping stress test...")"; stop_stress; show_summary; exit 130' SIGINT SIGTERM

#------------------------------- 主流程 ---------------------------------------
# 循环守护: stress-ng 若因内存分配失败提前退出 (finished prematurely),
# 自动降配 5% 后重启, 直到累计跑满计划时长; 避免因一次失败导致 24h 压测作废
main() {
    show_header
    check_prerequisites

    local deadline=$(( $(date +%s) + DURATION_SEC ))
    local attempt=0
    local pct=$VM_MEM_PCT
    local rc=0

    while :; do
        local now remain
        now=$(date +%s)
        remain=$(( deadline - now ))
        if [ "$remain" -le 0 ]; then break; fi

        attempt=$(( attempt + 1 ))
        log "$(m "===== 第 ${attempt} 轮压测: 计划剩余 ${remain}s, 内存配额 ${pct}% =====" "===== Round ${attempt}: remaining ${remain}s, memory quota ${pct}% =====")"

        if ! start_stress "$remain" "$pct"; then
            log "$(m "[ERROR] 第 ${attempt} 轮启动失败, 终止" "[ERROR] Round ${attempt} failed to start; aborting")"
            rc=1
            break
        fi

        local pid
        pid=$(cat "$PID_FILE")
        wait "$pid" 2>/dev/null || true

        remain=$(( deadline - $(date +%s) ))
        if [ "$remain" -le 15 ]; then
            log "$(m "第 ${attempt} 轮正常结束, 已跑满计划时长 ${DURATION_HOURS} 小时" "Round ${attempt} finished normally; full planned duration ${DURATION_HOURS} hours reached")"
            break
        fi

        log "$(m "[WARN] ${ENGINE} 第 ${attempt} 轮提前退出 (距计划结束还剩 ${remain}s)" "[WARN] ${ENGINE} round ${attempt} exited early (${remain}s left before planned end)")"
        log "$(m "[WARN] 若上方出现 'calloc failed on vm_swap' / 'gave up trying to mmap', 即为内存配额过高" "[WARN] If 'calloc failed on vm_swap' / 'gave up trying to mmap' appears above, memory quota is too high")"
        stop_stress

        if [ "$AUTO_RETRY" != "1" ]; then
            log "$(m "[ERROR] AUTO_RETRY=0, 不自动重启; 未跑满计划时长即终止" "[ERROR] AUTO_RETRY=0; no auto restart; abort before planned duration")"
            rc=1
            break
        fi
        local next_pct=$(( pct - VM_MEM_PCT_STEP ))
        if [ "$next_pct" -lt "$VM_MEM_PCT_MIN" ]; then
            log "$(m "[ERROR] 内存配额已降至下限 ${VM_MEM_PCT_MIN}% 仍无法维持, 停止重试 (请检查内存硬件/EDAC)" "[ERROR] Memory quota already at lower bound ${VM_MEM_PCT_MIN}% and still unstable; stop retrying (check memory/EDAC)")"
            rc=1
            break
        fi
        pct=$next_pct
        log "$(m "[INFO] 10 秒后以 ${pct}% 内存配额重启第 $((attempt+1)) 轮压测..." "[INFO] Restarting round $((attempt+1)) in 10s with ${pct}% memory quota...")"
        sleep 10
    done

    rm -f "$PID_FILE"
    show_summary
    return $rc
}

#------------------------------- 入口 -----------------------------------------
case "${1:-}" in
    --stop)
        stop_stress
        ;;
    --status)
        if [ -f "$PID_FILE" ]; then
            pid=$(cat "$PID_FILE")
            if kill -0 "$pid" 2>/dev/null; then
                echo "$(m "${ENGINE} 运行中, PID: ${pid}" "${ENGINE} running, PID: ${pid}")"
                ps -p "$pid" -o pid,etime,%cpu,%mem,cmd --no-headers
                exit 0
            fi
        fi
        echo "$(m "${ENGINE} 未运行" "${ENGINE} not running")"
        exit 1
        ;;
    --help|-h)
        echo "$(m "用法: bash stress_test.sh [持续时间小时数, 0.1~48, 支持小数]" "Usage: bash stress_test.sh [duration_hours, 0.1~48, decimals allowed]")"
        echo "$(m "  默认: 24 (24小时)" "  Default: 24 (24 hours)")"
        echo "$(m "  --stop   停止压测" "  --stop   stop stress test")"
        echo "$(m "  --status 查看状态" "  --status show status")"
        echo ""
        echo "$(m "可用环境变量 (内存配额调优):" "Environment variables (memory quota tuning):")"
        echo "$(m "  VM_MEM_PCT=90        占用物理内存比例上限 (%), 建议 85~90" "  VM_MEM_PCT=90        memory usage limit (% of physical), recommended 85~90")"
        echo "$(m "  RESERVE_GB=8         至少保留给系统的内存 (GB)" "  RESERVE_GB=8         memory kept for the system (GB)")"
        echo "$(m "  VM_WORKER_MAX_GB=128 单个 vm worker 最大分配量 (GB)" "  VM_WORKER_MAX_GB=128 max allocation per vm worker (GB)")"
        echo "$(m "  VM_MEM_PCT_MIN=70    自愈降配下限 (%)" "  VM_MEM_PCT_MIN=70    lower bound for self-healing quota reduction (%)")"
        echo "$(m "  VM_MEM_PCT_STEP=5    每轮自愈降配步长 (%)" "  VM_MEM_PCT_STEP=5    quota reduction step per round (%)")"
        echo "$(m "  AUTO_RETRY=1         提前退出是否自动降配重启 (1/0)" "  AUTO_RETRY=1         auto restart with lower quota on early exit (1/0)")"
        echo "$(m "  VM_METHOD=           指定 stress-ng --vm-method (留空=默认 all)" "  VM_METHOD=           stress-ng --vm-method (empty=default all)")"
        ;;
    *)
        main
        ;;
esac
