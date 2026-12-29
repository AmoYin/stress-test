#!/bin/bash
#=============================================================================
# run_all.sh — 一键执行: 依赖安装 -> 环境检查 -> 压测 + 监控 -> 报告生成
# 用法: 直接 bash run_all.sh 即可, 无需手写 sudo (非 root 时脚本自动 sudo 提权)
#   bash run_all.sh                 # 交互输入压测时长(小时), 回车默认 24h, 需 y 确认
#   bash run_all.sh 24              # 直接开始 24 小时压测 (跳过确认, 前台)
#   bash run_all.sh 1.5             # 支持小数 (范围 0.1 ~ 48 小时, 可带 h 后缀)
#   bash run_all.sh 24 -d           # 后台守护运行, 脱离 SSH 会话, 断开不中断 (推荐)
#   bash run_all.sh --online 24     # 本地装完仍缺依赖时, 才允许联网兜底 (默认关闭)
#   bash run_all.sh -h              # 查看帮助
# 适用: 任意 x86_64 服务器 / RHEL 8.x (非 root 自动 sudo 提权)
# 压测规模 (CPU 核心数/内存总量) 全部运行时动态获取
#
# 依赖安装策略 (v3.4 起: 本地包优先、全程纯本地; 网络仅作显式兜底):
#   1) 同目录存在 rpms/ 离线包时, 纯本地安装 (--disablerepo='*', 不探测网络、不刷元数据)
#      安装 gcc/gcc-c++/make/sysstat/lm_sensors/ipmitool/dmidecode 及 stress-ng 完整
#      构建依赖 (-devel 头文件/库, 162 个 RPM 闭环) 等全部依赖
#   2) 默认不联网; 仅 --online / ALLOW_ONLINE=1 且本地装完仍缺依赖时, 才联网兜底
#
# stress-ng 安装策略 (源码优先):
#   1) 优先源码编译 src/stress-ng-0.21.04.tar.gz —— make -j$(nproc) 多核加速
#      - 已装版本 >= 0.21 则跳过; FORCE_SOURCE=1 强制重编译
#      - 并发数可用 MAKE_JOBS 覆盖 (小内存机器如 -j4 可避免编译期 OOM)
#      - 多核失败自动降级 make -j1 重试; 编译日志: /var/log/stress_test/build_stress_ng.log
#   2) 源码编译失败才回退离线 RPM 0.15.00 -> GNU stress -> 在线 EPEL
#=============================================================================

set -euo pipefail

#--- 中文 locale 自愈 (v3.0): 终端 locale 为 C/POSIX 时, bash 会把 UTF-8 中文提示
#    按单字节解释导致乱码。当前非 UTF-8 时切到 C.UTF-8 (glibc 2.28+ 内置, RHEL8 自带),
#    已设 UTF-8 则尊重用户设置, 不覆盖。---
_ensure_utf8_locale() {
    case "${LC_ALL:-${LANG:-}}" in
        *UTF-8*|*utf8*|*UTF8*|*utf-8*) return 0 ;;
    esac
    local cand
    for cand in C.UTF-8 C.utf8 zh_CN.UTF-8 en_US.UTF-8; do
        if locale -a 2>/dev/null | grep -qiFx "$cand"; then
            export LANG="$cand" LC_ALL="$cand"
            return 0
        fi
    done
    export LANG=C.UTF-8 LC_ALL=C.UTF-8
}
_ensure_utf8_locale

#--- 显示语言自愈 (v3.1): 终端无法显示中文时自动改用英文, 彻底避免乱码 ---
# 说明: echo/printf 输出的是 UTF-8 字节, 能否显示取决于终端/控制台解码, 改 LANG 无效。
#       本地 Linux 控制台 (TERM=linux, 默认字体无 CJK 字形) 或 GBK 编码的 SSH 客户端
#       都会把中文显示成乱码 -> 检测到这类终端时自动改用 ASCII 英文提示。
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
# m "中文" "English": 按当前显示语言选取提示文本
m() { if [ "$_STRESS_ZH" = "1" ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }

#------------------------------- 配置区 ---------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${LOG_DIR:-/var/log/stress_test}"     # 可覆盖: 便于非 root 环境自测
mkdir -p "$LOG_DIR"

REPORT_DIR="${SCRIPT_DIR}/report"
mkdir -p "$REPORT_DIR"

#------------------------------- 网络安装限制 ---------------------------------
# v3.3 起默认纯本地: 本地 rpms/ 存在时全程用 --disablerepo='*' 安装, 不探测网络、
# 不访问网络、不刷元数据 -> 不会出现"先联网再卡在元数据刷新"的情况。
# 网络仅在显式 --online / ALLOW_ONLINE=1 且本地装完仍缺依赖时才作为兜底启用,
# 且仍有三层限制:
#   1) net_available 连通性预探测 (纯 bash /dev/tcp, 不依赖 curl/wget),
#      未允许在线时直接返回 1 (不发起任何连接); 探测失败同样跳过全部在线尝试
#   2) _dnf/_yum 包装: --setopt=timeout/retries 压缩单请求耗时,
#      探测漏网的慢网/半死网络也不会长时间挂住
#   3) OFFLINE_ONLY=1 强制纯本地 (与默认一致, 保留兼容)
# 探测端口默认 443, 可用 NET_PROBE_PORT 覆盖 (便于测试)
NET_PROBE_SEC="${NET_PROBE_SEC:-4}"        # 每个探测主机的连接超时 (秒)
NET_PROBE_PORT="${NET_PROBE_PORT:-443}"    # 探测端口
NET_TIMEOUT_SEC="${NET_TIMEOUT_SEC:-10}"   # dnf/yum 单请求超时 (秒)
NET_RETRIES="${NET_RETRIES:-1}"            # dnf/yum 网络重试次数
OFFLINE_ONLY="${OFFLINE_ONLY:-0}"          # 1 = 跳过一切在线尝试
ALLOW_ONLINE="${ALLOW_ONLINE:-0}"          # 1 = 本地装完仍缺依赖时才联网兜底 (默认 0 纯本地)
NET_PROBE_HOSTS="${NET_PROBE_HOSTS:-mirrors.aliyun.com mirrors.cloud.tencent.com mirrors.rockylinux.org}"

# 后台守护模式相关路径
DAEMON_LOG="${LOG_DIR}/run_all_daemon.log"
DAEMON_PID_FILE="${LOG_DIR}/run_all.pid"

#------------------------------- 函数区 ---------------------------------------
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

# 简易超时包装: -s KILL 保证挂死的连接一定被杀 (默认 TERM 对阻塞中的进程不一定生效)
_to() {
    local secs="$1"; shift
    if command -v timeout &>/dev/null; then
        timeout -s KILL "$secs" "$@"
    else
        "$@"
    fi
}

# 连通性探测: 任一探测主机 443 端口可建立 TCP 连接即视为在线
# 返回 0=在线, 1=离线 / OFFLINE_ONLY=1 / 未显式允许在线 (ALLOW_ONLINE!=1)
# 默认纯本地 (ALLOW_ONLINE=0) 时直接返回 1, 不发起任何网络探测
net_available() {
    [ "${OFFLINE_ONLY}" = "1" ] && return 1
    [ "${ALLOW_ONLINE}" = "1" ] || return 1
    local h
    for h in ${NET_PROBE_HOSTS}; do
        if _to "${NET_PROBE_SEC}" bash -c "exec 3<>/dev/tcp/${h}/${NET_PROBE_PORT}" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

# dnf/yum 包装: 附带单请求超时与重试限制
# 注: 本地 RPM 安装也会先刷新元数据, 所以本地包安装同样要走这层包装
_dnf() {
    command -v dnf &>/dev/null || return 127
    dnf --setopt=timeout="${NET_TIMEOUT_SEC}" --setopt=retries="${NET_RETRIES}" "$@"
}
_yum() {
    command -v yum &>/dev/null || return 127
    yum --setopt=timeout="${NET_TIMEOUT_SEC}" --setopt=retries="${NET_RETRIES}" "$@"
}

# 在线安装统一入口: 仅在显式 --online/ALLOW_ONLINE=1 时生效; 先探测, 不可达即放弃
# 用法: net_install <包名或URL>...   调用处按需接 || true
net_install() {
    if [ "${ALLOW_ONLINE}" != "1" ]; then
        log "$(m "  [跳过在线] 纯本地模式 (未指定 --online), 不联网安装: $*" "  [skip online] Local-only mode (no --online); online install skipped: $*")"
        return 1
    fi
    if ! net_available; then
        log "$(m "  [跳过在线] 网络不可用 (或 OFFLINE_ONLY=1), 放弃在线安装: $*" "  [skip online] Network unavailable (or OFFLINE_ONLY=1); online install skipped: $*")"
        return 1
    fi
    _dnf install -y "$@" || _yum install -y "$@"
}

#--------------------------- 参数解析与守护模式 --------------------------------
DAEMON_MODE=0
SHOW_HELP=0
DURATION_ARGS=()
ORIG_ARGS=()

usage() {
    if [ "$_STRESS_ZH" = "1" ]; then
        cat <<EOF
用法: bash run_all.sh [时长(小时)] [-d|--daemon] [--online] [-h|--help]
      (直接运行即可, 非 root 自动 sudo 提权)

  时长  0.1 ~ 48 小时, 支持小数, 可带 h 后缀 (交互输入时默认 24)
        直接给出时长参数 = 显式意图, 跳过 y/n 确认, 适合后台/自动化调用
  -d, --daemon    后台守护运行: setsid + nohup 脱离当前 SSH 会话,
                  输出写入日志, 父进程立即返回, 断开终端不影响压测
  --online        允许联网兜底: 仅本地 rpms/ 装完仍缺依赖时才联网 (默认关闭, 全程纯本地)
  -h, --help      显示本帮助

环境变量:
  MAKE_JOBS=N         编译 stress-ng 的并行度, 默认 \$(nproc); 小内存机器可设 4
  FORCE_SOURCE=1      已装 stress-ng >= 0.21 也强制重新源码编译
  VM_MEM_PCT=90       压测内存占物理内存比例 (%)
  ALLOW_ONLINE=1      同 --online: 本地装完仍缺依赖时才联网兜底 (默认 0 纯本地)
  OFFLINE_ONLY=1      强制纯本地 (与默认一致, 保留兼容)
  NET_PROBE_SEC=4     网络探测单主机连接超时 (秒), 探测失败即跳过在线安装
  NET_TIMEOUT_SEC=10  dnf/yum 单请求超时 (秒), 避免无网络时刷元数据久挂
  NET_RETRIES=1       dnf/yum 网络重试次数 (系统默认 10 次)

示例:
  bash run_all.sh                交互输入时长, 需键入 y 确认
  bash run_all.sh 24             立即开始 24 小时压测 (前台, 无确认)
  bash run_all.sh 24 -d          后台守护运行 24 小时, 断开 SSH 不中断
  bash run_all.sh 0.5 --daemon   后台跑 30 分钟

守护模式常用命令:
  查看进度  tail -f ${LOG_DIR}/run_all_daemon.log
  查看 PID  cat ${LOG_DIR}/run_all.pid
  停止压测  kill \\\$(cat ${LOG_DIR}/run_all.pid)
            或 pkill -f run_all.sh && pkill -f monitor.sh && pkill -f stress-ng
  报告目录  ${REPORT_DIR}
EOF
    else
        cat <<EOF
Usage: bash run_all.sh [duration(hours)] [-d|--daemon] [--online] [-h|--help]
       (run directly; auto-elevates via sudo when not root)

  duration  0.1 ~ 48 hours, decimals allowed, optional 'h' suffix (prompted default: 24)
            giving duration on command line = explicit intent; skips y/n confirmation
  -d, --daemon    Run as background daemon: setsid + nohup, detached from SSH session;
                  output goes to log, parent returns immediately; closing SSH won't stop it
  --online        Allow online fallback only if local rpms/ left deps missing (default: off)
  -h, --help      Show this help

Environment variables:
  MAKE_JOBS=N         Parallel make jobs for stress-ng build (default \$(nproc); 4 on small RAM)
  FORCE_SOURCE=1      Rebuild stress-ng from source even if >= 0.21 already installed
  VM_MEM_PCT=90       Memory usage as % of physical RAM (%)
  ALLOW_ONLINE=1      same as --online: network fallback only when local install left gaps
  OFFLINE_ONLY=1      Force local-only (same as default; kept for compatibility)
  NET_PROBE_SEC=4     Per-host TCP probe timeout (s); failed probe skips online install
  NET_TIMEOUT_SEC=10  dnf/yum single request timeout (s); avoids long hangs without network
  NET_RETRIES=1       dnf/yum network retries (system default: 10)
  STRESS_LANG=auto    auto | zh (force Chinese) | en (force English/ASCII)
                      auto switches to English on terminals that cannot show Chinese
                      (local Linux console, GBK SSH client, etc.)

Examples:
  bash run_all.sh                Prompt for duration interactively, type y to confirm
  bash run_all.sh 24             Start 24h stress test immediately (foreground, no confirm)
  bash run_all.sh 24 -d          Run 24h as background daemon, survives SSH disconnect
  bash run_all.sh 0.5 --daemon   Run 30 minutes in background

Daemon mode commands:
  progress  tail -f ${LOG_DIR}/run_all_daemon.log
  PID       cat ${LOG_DIR}/run_all.pid
  stop      kill \\\$(cat ${LOG_DIR}/run_all.pid)
            or pkill -f run_all.sh && pkill -f monitor.sh && pkill -f stress-ng
  reports   ${REPORT_DIR}
EOF
    fi
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -d|--daemon|-b|--background) DAEMON_MODE=1 ;;
            --online|-o)                 ALLOW_ONLINE=1 ;;
            -h|--help)                   SHOW_HELP=1 ;;
            *)                           DURATION_ARGS+=("$1") ;;
        esac
        shift
    done
    if [ "$SHOW_HELP" -eq 1 ]; then
        usage
        exit 0
    fi
}

# 后台守护: 以 setsid + nohup 重启自身并脱离终端会话, 父进程立即返回。
# 子进程带 STRESS_DAEMON_CHILD=1 标记, 避免无限递归。
maybe_daemonize() {
    [ "$DAEMON_MODE" -eq 1 ] || return 0
    if [ "${STRESS_DAEMON_CHILD:-0}" = "1" ]; then
        return 0
    fi

    local script
    script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

    log "$(m "以后台守护模式启动 (脱离当前终端, 断开 SSH 不影响压测)" "Starting in daemon mode (detached from this terminal; closing SSH will not stop the test)")"
    : > "$DAEMON_LOG"
    if command -v setsid &>/dev/null; then
        STRESS_DAEMON_CHILD=1 setsid nohup bash "$script" "${ORIG_ARGS[@]}" \
            >> "$DAEMON_LOG" 2>&1 < /dev/null &
    else
        STRESS_DAEMON_CHILD=1 nohup bash "$script" "${ORIG_ARGS[@]}" \
            >> "$DAEMON_LOG" 2>&1 < /dev/null &
    fi
    local pid=$!
    echo "$pid" > "$DAEMON_PID_FILE"
    disown "$pid" 2>/dev/null || true

    echo "=========================================================="
    echo "$(m "  压测已在后台启动 (守护进程, 与当前终端已分离)" "  Stress test started in background (daemon, detached from terminal)")"
    echo "$(m "  PID      : ${pid}   (已写入 ${DAEMON_PID_FILE})" "  PID      : ${pid}   (written to ${DAEMON_PID_FILE})")"
    echo "$(m "  日志     : ${DAEMON_LOG}" "  Log      : ${DAEMON_LOG}")"
    echo "$(m "  查看进度 : tail -f ${DAEMON_LOG}" "  Progress : tail -f ${DAEMON_LOG}")"
    echo "$(m "  停止压测 : kill ${pid}" "  Stop     : kill ${pid}")"
    echo "$(m "  报告目录 : ${REPORT_DIR}" "  Reports  : ${REPORT_DIR}")"
    echo "=========================================================="
    exit 0
}

# 解析时长: 统一按小时输入, 支持小数 (如 0.1 / 1.5 / 24 / 48, 可带 h 后缀), 返回小时数; 非法返回 -1
parse_duration() {
    local val="$1"
    val=$(echo "$val" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
    val="${val%h}"
    if [[ "$val" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        echo "$val"
    else
        echo "-1"
    fi
}

# 校验小时数是否在合法范围 (0.1 ~ 48), 合法返回 0, 非法返回 1
valid_hours() {
    awk -v v="$1" 'BEGIN{ exit !(v >= 0.1 && v <= 48.0) }'
}

# 压测时长: 命令行参数优先, 否则交互输入 (回车默认 24 小时); 统一按小时输入, 范围 0.1 ~ 48
prompt_duration() {
    local hours=""
    local from_cli=0

    if [ $# -gt 0 ]; then
        hours=$(parse_duration "$1")
        if ! valid_hours "$hours"; then
            log "$(m "[ERROR] 无效的压测时长: $1 (请输入 0.1 ~ 48 小时, 支持小数, 如: 24 / 1.5 / 0.1)" "[ERROR] Invalid duration: $1 (enter 0.1 ~ 48 hours, decimals allowed, e.g. 24 / 1.5 / 0.1)")"
            exit 1
        fi
        from_cli=1
    else
        while true; do
            if ! read -r -p "$(m "请输入压测时长(小时, 0.1~48) [回车=24]: " "Enter test duration in hours (0.1~48) [Enter=24]: ")" input; then
                # 非交互环境 (nohup 后台 / SSH 断开 / stdin 关闭) 自动默认 24h
                log "$(m "[提示] 非交互环境, 自动使用默认时长 24 小时" "[INFO] Non-interactive environment; using default 24 hours")"
                hours=24
                break
            fi
            input=${input:-24}
            hours=$(parse_duration "$input")
            if ! valid_hours "$hours"; then
                echo "$(m "[ERROR] 无效输入 '$input', 请重新输入 (0.1 ~ 48 小时, 支持小数)" "[ERROR] Invalid input '$input'; please retry (0.1 ~ 48 hours, decimals allowed)")"
                continue
            fi
            break
        done
    fi

    # 单位转化: 小时 -> 秒 (浮点乘法, awk 四舍五入; 供 stress-ng --timeout 使用)
    DURATION_HOURS=$hours
    DURATION_SEC=$(awk -v v="$hours" 'BEGIN{ printf "%.0f", v*3600 }')
    log "$(m "压测时长: ${hours} 小时 (${DURATION_SEC} 秒)" "Duration: ${hours} hours (${DURATION_SEC} s)")"

    # 以下两种情况跳过交互确认 —— 否则 nohup/后台/定时任务下 ans 恒为空,
    # 会被"默认 n"判定为取消, 导致脚本什么都没做就退出
    if [ "$from_cli" -eq 1 ]; then
        log "$(m "[提示] 命令行已指定时长, 视为显式意图, 跳过交互确认" "[INFO] Duration given on command line; skipping interactive confirmation")"
        return 0
    fi
    if [ ! -t 0 ]; then
        log "$(m "[提示] 非交互环境 (无终端), 跳过交互确认" "[INFO] Non-interactive (no terminal); skipping confirmation")"
        return 0
    fi

    # 交互确认: 键入 y 继续, 键入 n 或直接回车(默认)取消
    local ans=""
    read -r -p "$(m "确认开始压测? 键入 y 继续 / 回车或 n 取消 [y/N]: " "Confirm start? type y to continue / Enter or n to cancel [y/N]: ")" ans || true
    case "$ans" in
        [yY]|[yY][eE][sS]) log "$(m "已确认, 开始压测" "Confirmed; starting stress test")" ;;
        *)    log "$(m "已取消 (默认 n)" "Cancelled (default n)")"; exit 1 ;;
    esac
}

# 自动提权: 直接 `bash run_all.sh ...` 即可, 非 root 时自动通过 sudo 重新执行自身
# 用法: need_root "$@"   (调用处传原始参数, 提权后原样带回)
need_root() {
    if [ "$(id -u)" -eq 0 ]; then
        return 0
    fi
    local self
    self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    if command -v sudo &>/dev/null; then
        log "$(m "[提示] 当前非 root, 自动通过 sudo 提权重新执行 (可能要求输入密码)..." "[INFO] Not root; re-running via sudo automatically (may prompt for password)...")"
        local -a envs=()
        local v
        for v in STRESS_LANG ALLOW_ONLINE OFFLINE_ONLY NET_PROBE_SEC NET_PROBE_HOSTS NET_PROBE_PORT \
                 NET_TIMEOUT_SEC NET_RETRIES MAKE_JOBS FORCE_SOURCE VM_MEM_PCT LOG_DIR STRESS_DAEMON_CHILD; do
            if [ -n "${!v:-}" ]; then envs+=("$v=${!v}"); fi
        done
        if [ "${#envs[@]}" -gt 0 ]; then
            exec sudo -- env "${envs[@]}" bash "$self" "$@"
        else
            exec sudo -- bash "$self" "$@"
        fi
    fi
    log "$(m "[ERROR] 需要 root 权限, 但系统没有 sudo; 请先切换到 root (su -) 再执行" "[ERROR] Root required but sudo is not available; switch to root (su -) and rerun")"
    exit 1
}

# 版本号比较: $1 >= $2 返回 0, 否则返回 1 (三段式, 前导零安全)
version_ge() {
    local a b i x y
    IFS=. read -r -a a <<< "$1"
    IFS=. read -r -a b <<< "$2"
    for i in 0 1 2; do
        x=${a[$i]:-0}; y=${b[$i]:-0}
        (( 10#$x > 10#$y )) && return 0
        (( 10#$x < 10#$y )) && return 1
    done
    return 0
}

# 从本地 rpms/ 目录离线安装依赖 (内网/离线环境优先; stress-ng 单独处理, 默认源码编译 0.21.04)
install_from_offline() {
    local RPM_DIR="${SCRIPT_DIR}/rpms"
    [ -d "$RPM_DIR" ] || return 1
    # 排除 stress-ng RPM (默认走源码编译 0.21.04, 见 ensure_stress_ng)
    # 分离"开发头文件"包 (glibc-devel/glibc-headers/libxcrypt-devel): 它们精确依赖同版本 glibc 主包,
    # 若系统 glibc 版本不同会装不上, 但编译 stress-ng 用的头文件/链接脚本在 glibc 2.28 各小版本间
    # ABI 兼容, 故用 --nodeps 兜底安装 (不动系统 glibc 主包, 避免升级风险)
    local rpms=() dev_pkgs=() f
    for f in "${RPM_DIR}"/*.rpm; do
        [ -f "$f" ] || continue          # glob 无匹配时展开为字面量, 显式跳过
        case "$f" in
            *stress-ng*) continue ;;
        esac
        case "$(basename "$f")" in
            glibc-devel-*|glibc-headers-*|libxcrypt-devel-*)
                dev_pkgs+=("$f") ;;
            *)
                rpms+=("$f") ;;
        esac
    done
    [ "${#rpms[@]}" -gt 0 ] || [ "${#dev_pkgs[@]}" -gt 0 ] || return 1

    log "$(m "==> 检测到离线 RPM 包 (常规 ${#rpms[@]} + 开发头 ${#dev_pkgs[@]} 个, 已排除 stress-ng), 优先离线安装..." "==> Offline RPMs found (${#rpms[@]} regular + ${#dev_pkgs[@]} dev-header, stress-ng excluded); installing offline first...")"

    local failed=0
    local pkg_log="${LOG_DIR}/pkg_offline_install.log"

    # 1) 批量安装: 优先 dnf/yum (自动解析依赖排序, 已装包自动跳过)
    #    关键 A: dev 头文件包必须一起交给 dnf。dnf 是事务性的 —— gcc 依赖
    #            glibc-devel / libxcrypt-devel, 若把 dev 包拆出去单独装, 事务会因
    #            依赖不满足而"整批失败(一个都不装)"。交给 dnf 一次性解析最稳。
    #    关键 B: 先允许在线仓库补依赖; 失败再用 --disablerepo='*' 纯本地重试,
    #            避免离线机仓库不可达/元数据过期时卡在刷新元数据后整批失败。
    local all_pkgs=("${rpms[@]}" "${dev_pkgs[@]}")
    if [ "${#all_pkgs[@]}" -gt 0 ]; then
        # 纯本地事务: --disablerepo='*' 不刷元数据、不访问网络 (默认路径, 不会卡住)
        # 仅显式 --online / ALLOW_ONLINE=1 且本地装完仍有缺口时, 才联网兜底
        if command -v dnf &>/dev/null; then
            if _dnf install -y --disablerepo='*' "${all_pkgs[@]}" >"${pkg_log}" 2>&1; then
                log "$(m "本地依赖安装完成 (dnf 纯本地)" "Local dependency install done (dnf, local only)")"
            elif [ "${ALLOW_ONLINE}" = "1" ] && net_available && _dnf install -y "${all_pkgs[@]}" >>"${pkg_log}" 2>&1; then
                log "$(m "本地安装仍有缺口, 在线兜底完成 (dnf 联网补依赖)" "Local install left gaps; online fallback done (dnf with repos)")"
            else
                log "$(m "[WARN] dnf 安装未完全成功, 回退 rpm 逐个安装..." "[WARN] dnf install incomplete; falling back to rpm one-by-one...")"
                log "$(m "       完整日志: ${pkg_log}" "       Full log: ${pkg_log}")"
                local err_lines
                err_lines=$(grep -iE "error|problem|conflict|cannot|failed|no match" "${pkg_log}" 2>/dev/null | head -5 || true)
                if [ -n "$err_lines" ]; then
                    log "$(m "       dnf 关键报错摘要:" "       Key dnf errors:")"
                    echo "$err_lines" | while IFS= read -r line; do log "         | ${line}"; done
                fi
                failed=1
            fi
        elif command -v yum &>/dev/null; then
            if _yum install -y --disablerepo='*' "${all_pkgs[@]}" >"${pkg_log}" 2>&1; then
                log "$(m "本地依赖安装完成 (yum 纯本地)" "Local dependency install done (yum, local only)")"
            elif [ "${ALLOW_ONLINE}" = "1" ] && net_available && _yum install -y "${all_pkgs[@]}" >>"${pkg_log}" 2>&1; then
                log "$(m "本地安装仍有缺口, 在线兜底完成 (yum 联网补依赖)" "Local install left gaps; online fallback done (yum with repos)")"
            else
                log "$(m "[WARN] yum 安装未完全成功, 回退 rpm 逐个安装..." "[WARN] yum install incomplete; falling back to rpm one-by-one...")"
                log "$(m "       完整日志: ${pkg_log}" "       Full log: ${pkg_log}")"
                failed=1
            fi
        else
            failed=1
        fi
        if [ "$failed" -eq 1 ] && [ "${ALLOW_ONLINE}" != "1" ]; then
            log "$(m "[提示] 当前为纯本地模式 (未指定 --online), 不访问网络; 继续用本地 rpm 回退" "[INFO] Local-only mode (no --online), no network access; retrying with local rpms")"
        fi
    fi

    # 2) 开发头文件包: 先正常装, 失败用 --nodeps (跳过 glibc 主包精确版本匹配)
    #    必须排在常规包 rpm 回退之前 —— gcc/cpp 依赖 glibc-devel, dev 包不先就位,
    #    常规包在后面的多轮回退里会因依赖缺失反复装不上
    if [ "${#dev_pkgs[@]}" -gt 0 ]; then
        local dname
        for f in "${dev_pkgs[@]}"; do
            dname=$(rpm -qp --qf '%{NAME}' "$f" 2>/dev/null || true)
            if [ -z "$dname" ]; then
                continue
            fi
            if rpm -q "$dname" &>/dev/null; then
                local dcur dtgt
                dcur=$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$dname" 2>/dev/null || echo "")
                dtgt=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$f" 2>/dev/null || echo "")
                if [ -n "$dtgt" ] && [ "$dcur" = "$dtgt" ]; then
                    continue
                fi
                if rpm -Uvh --replacepkgs "$f" >>"${pkg_log}" 2>&1; then
                    log "$(m "  已升级: $(basename "$f") (${dcur:-未知} -> ${dtgt})" "  Upgraded: $(basename "$f") (${dcur:-unknown} -> ${dtgt})")"
                    continue
                fi
            fi
            if rpm -Uvh "$f" >>"${pkg_log}" 2>&1; then
                log "$(m "  已安装: $(basename "$f")" "  Installed: $(basename "$f")")"
            elif rpm -Uvh --nodeps "$f" >>"${pkg_log}" 2>&1; then
                log "$(m "  已安装(跳过 glibc 版本匹配): $(basename "$f")" "  Installed (glibc version check skipped): $(basename "$f")")"
            else
                log "$(m "[WARN] 安装失败: $(basename "$f")" "[WARN] Install failed: $(basename "$f")")"
                failed=1
            fi
        done
    fi

    # 3) 常规包 rpm 回退: 多轮循环处理依赖顺序 (每轮装上一轮满足依赖的包), 跳过已装
    #    仅在 dnf/yum 批量阶段失败时执行。注意: 函数末尾 return "$failed" 可能为非 0,
    #    调用处必须写成 'install_from_offline || true', 否则在 set -e 下脚本会静默终止
    #    (此前"打印 WARN 后直接回到命令提示符、无任何报错"即由此导致)
    if [ "$failed" -eq 1 ] && [ "${#rpms[@]}" -gt 0 ]; then
        local progress=1 pkgname cur_ver tgt_ver
        while [ "$progress" -eq 1 ]; do
            progress=0
            for f in "${rpms[@]}"; do
                pkgname=$(rpm -qp --qf '%{NAME}' "$f" 2>/dev/null || true)
                if [ -z "$pkgname" ]; then
                    log "$(m "[WARN] 无法读取包名, 跳过: $(basename "$f")" "[WARN] Cannot read package name; skipping: $(basename "$f")")"
                    continue
                fi
                if rpm -q "$pkgname" &>/dev/null; then
                    # 关键: 同名包已安装时不能直接跳过 —— 若系统里是旧版本
                    # (如 libgcc-8.5.0-21.el8) 而离线包是新版 (8.5.0-28.el8_10),
                    # 跳过会让 gcc 的 "libgcc >= 8.5.0-28.el8_10" 依赖永远无法满足,
                    # 进而导致 gcc 装不上、stress-ng 无法源码编译 (2026-09-22 现场案例)。
                    # 只有"版本-发行号完全一致"才真正跳过。
                    cur_ver=$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$pkgname" 2>/dev/null || echo "")
                    tgt_ver=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$f" 2>/dev/null || echo "")
                    if [ -n "$tgt_ver" ] && [ "$cur_ver" = "$tgt_ver" ]; then
                        continue
                    fi
                    if rpm -Uvh --replacepkgs "$f" >>"${pkg_log}" 2>&1; then
                        log "$(m "  已升级: $(basename "$f") (${cur_ver:-未知} -> ${tgt_ver})" "  Upgraded: $(basename "$f") (${cur_ver:-unknown} -> ${tgt_ver})")"
                        progress=1
                    fi
                    continue
                fi
                if rpm -Uvh "$f" >>"${pkg_log}" 2>&1; then
                    log "$(m "  已安装: $(basename "$f")" "  Installed: $(basename "$f")")"
                    progress=1
                fi
            done
        done

        # 兜底: 互为升级前提的包 (libgcc 与 libgomp 需同事务升级) 逐个装会互相阻塞,
        # 收集版本不一致者放入同一事务一次性升级即可解开死结
        local pending=()
        for f in "${rpms[@]}"; do
            pkgname=$(rpm -qp --qf '%{NAME}' "$f" 2>/dev/null || true)
            [ -z "$pkgname" ] && continue
            if rpm -q "$pkgname" &>/dev/null; then
                cur_ver=$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$pkgname" 2>/dev/null || echo "")
                tgt_ver=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$f" 2>/dev/null || echo "")
                if [ -n "$tgt_ver" ] && [ "$cur_ver" != "$tgt_ver" ]; then
                    pending+=("$f")
                fi
            fi
        done
        if [ "${#pending[@]}" -gt 0 ]; then
            log "$(m "  检测到 ${#pending[@]} 个包存在版本差异, 尝试同事务批量升级..." "  ${#pending[@]} packages differ in version; trying batch upgrade in one transaction...")"
            if rpm -Uvh --replacepkgs --replacefiles "${pending[@]}" >>"${pkg_log}" 2>&1; then
                log "$(m "  批量升级完成" "  Batch upgrade done")"
            else
                log "$(m "[WARN] 批量升级仍有失败, 详见: ${pkg_log}" "[WARN] Batch upgrade still failing; see: ${pkg_log}")"
            fi
        fi

        # 汇总仍未装上的包, 便于现场定位依赖缺口
        local not_installed=()
        for f in "${rpms[@]}"; do
            pkgname=$(rpm -qp --qf '%{NAME}' "$f" 2>/dev/null || true)
            if [ -n "$pkgname" ]; then
                if ! rpm -q "$pkgname" &>/dev/null; then
                    not_installed+=("$(basename "$f")")
                fi
            fi
        done
        if [ "${#not_installed[@]}" -gt 0 ]; then
            log "$(m "[WARN] 以下 ${#not_installed[@]} 个包未能离线安装 (依赖缺失或版本冲突):" "[WARN] ${#not_installed[@]} packages could not be installed offline (missing deps or conflicts):")"
            for f in "${not_installed[@]}"; do
                log "       - ${f}"
            done
        fi
    fi

    return "$failed"
}

# 源码编译安装 stress-ng 0.21.04 (默认且优先路径)
# 编译: make -j$(nproc) 多核加速; 可用 MAKE_JOBS 覆盖并发数; 失败自动单核重试
# 全过程日志落盘, 失败时打印尾部报错, 便于现场诊断
install_stress_ng_source() {
    local tgz="$1"
    local build_dir tmp_base="${TMPDIR:-/tmp}"
    # 构建目录名刻意不用 stress-ng-* 前缀: 定位源码目录时会按该前缀匹配,
    # 构建目录自己一旦匹配上, head -1 取到的就是空目录 (v2.3 及更早版本的 bug)
    # /tmp 不可写时依次回退 TMPDIR / LOG_DIR
    build_dir=$(mktemp -d "${tmp_base%/}/sng-build.XXXXXX" 2>/dev/null) \
        || build_dir=$(mktemp -d "${LOG_DIR}/sng-build.XXXXXX" 2>/dev/null) \
        || { log "$(m "[WARN] 无法创建临时构建目录 (TMPDIR=${tmp_base}, LOG_DIR=${LOG_DIR})" "[WARN] Cannot create temporary build dir (TMPDIR=${tmp_base}, LOG_DIR=${LOG_DIR})")"; return 1; }
    local build_log="${LOG_DIR}/build_stress_ng.log"

    # 并行度: 默认 = CPU 逻辑核心数, 可用 MAKE_JOBS 覆盖 (小内存机器可调小避免编译 OOM)
    local jobs="${MAKE_JOBS:-$(nproc)}"
    case "$jobs" in
        ''|*[!0-9]*) jobs=$(nproc) ;;
    esac
    [ "$jobs" -ge 1 ] 2>/dev/null || jobs=1

    log "$(m "==> 源码编译安装 stress-ng 0.21.04 (优先路径, 会覆盖旧版本)..." "==> Building stress-ng 0.21.04 from source (preferred path, overwrites older version)...")"
    log "$(m "    编译器  : $(gcc --version 2>/dev/null | head -1)" "    Compiler : $(gcc --version 2>/dev/null | head -1)")"
    log "$(m "    构建工具: $(make --version 2>/dev/null | head -1)" "    Make     : $(make --version 2>/dev/null | head -1)")"
    log "$(m "    并行编译: make -j${jobs}  (CPU 逻辑核心 $(nproc))" "    Parallel : make -j${jobs}  (logical CPUs: $(nproc))")"
    log "$(m "    构建日志: ${build_log}" "    Build log: ${build_log}")"
    log "$(m "    可选依赖: libaio/judy/sctp 等缺失仅禁用对应 stressor, 不影响 CPU/内存压测" "    Optional deps: missing libaio/judy/sctp only disables those stressors; CPU/memory tests unaffected")"

    tar -xzf "$tgz" -C "$build_dir" || { rm -rf "$build_dir"; return 1; }

    # ---- 定位解压出的源码目录 ----
    # 顶层目录名不一定等于压缩包名 (个别包会去掉版本号或直接铺开), 统一按"存在 Makefile"判定
    # 关键: -mindepth 1 不能省 —— find 会把起始目录本身按 depth 0 参与 -name 匹配,
    #       少了它就会把 build_dir 自己当成源码目录, 进而在空目录里 make 而失败
    local src_dir=""
    if [ -f "${build_dir}/Makefile" ]; then
        src_dir="$build_dir"          # 压缩包没有顶层目录, 文件直接铺开在根
    else
        src_dir=$(find "$build_dir" -mindepth 1 -maxdepth 1 -type d -name 'stress-ng*' 2>/dev/null | head -1)
        if [ -z "$src_dir" ]; then
            # 目录名前缀被改掉时, 仅当顶层只有一个子目录才采用它 (避免误判)
            local subdirs sub_n
            subdirs=$(find "$build_dir" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
            sub_n=$(printf '%s\n' "$subdirs" | grep -c . 2>/dev/null || true)
            if [ "${sub_n:-0}" = "1" ]; then
                src_dir="$subdirs"
            fi
        fi
    fi

    if [ -z "$src_dir" ] || [ ! -f "${src_dir}/Makefile" ]; then
        log "$(m "[WARN] 源码包解压后未找到 Makefile, 顶层内容如下:" "[WARN] No Makefile found after extracting source archive; top-level content:")"
        find "$build_dir" -mindepth 1 -maxdepth 1 2>/dev/null | sed 's/^/        | /' | head -20
        log "$(m "        请确认该文件是 stress-ng 源码包: ${tgz}" "        Please verify this is a stress-ng source archive: ${tgz}")"
        rm -rf "$build_dir"
        return 1
    fi
    log "$(m "    源码目录: ${src_dir}" "    Source dir: ${src_dir}")"
    log "$(m "    构建步骤: cd ${src_dir} && make -j${jobs}" "    Build cmd : cd ${src_dir} && make -j${jobs}")"

    # 1) 多核编译 (日志落盘; if 条件内避免 set -e 直接中止)
    local rc=0
    if ! {
        echo "$(m "### $(date '+%F %T') make -j${jobs}  (nproc=$(nproc), 源码: ${src_dir})" "### $(date '+%F %T') make -j${jobs}  (nproc=$(nproc), source: ${src_dir})")"
        ( cd "$src_dir" && make -j"${jobs}" )     # 子 shell: 避免 cd 污染脚本工作目录
    } >"$build_log" 2>&1; then
        rc=1
    fi

    # 2) 多核失败 -> 单核重试 (排除 Makefile 并发 race / 并行编译内存不足)
    if [ "$rc" -ne 0 ] && [ "$jobs" -gt 1 ]; then
        log "$(m "[WARN] make -j${jobs} 失败, 改用单核 make -j1 重试 ..." "[WARN] make -j${jobs} failed; retrying single-threaded make -j1 ...")"
        if ! {
            echo "$(m "### $(date '+%F %T') 单核重试: make clean && make -j1" "### $(date '+%F %T') single-thread retry: make clean && make -j1")"
            ( cd "$src_dir" && make clean && make -j1 )
        } >>"$build_log" 2>&1; then
            rc=1
        else
            rc=0
        fi
    fi

    if [ "$rc" -ne 0 ] || [ ! -x "${src_dir}/stress-ng" ]; then
        log "$(m "[WARN] stress-ng 编译失败, 构建日志尾部:" "[WARN] stress-ng build failed; tail of build log:")"
        tail -n 25 "$build_log" 2>/dev/null | sed 's/^/        | /'
        log "$(m "        完整日志: ${build_log}" "        Full log: ${build_log}")"
        log "$(m "        源码目录保留供排查: ${src_dir}" "        Source dir kept for inspection: ${src_dir}")"
        return 1
    fi

    # 直接安装编译产物 (单文件二进制), 不依赖 Makefile 的 install 目标细节
    if ! install -m 755 "${src_dir}/stress-ng" /usr/bin/stress-ng 2>/dev/null; then
        log "$(m "[WARN] stress-ng 安装失败 (install 到 /usr/bin)" "[WARN] stress-ng install failed (install to /usr/bin)")"
        return 1
    fi
    rm -rf "$build_dir"

    local new_ver
    new_ver=$(stress-ng --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    if [ -z "$new_ver" ]; then
        log "$(m "[WARN] stress-ng 安装后无法读取版本号, 视为失败" "[WARN] Cannot read stress-ng version after install; treat as failure")"
        return 1
    fi
    log "$(m "==> stress-ng 源码编译安装完成: $(stress-ng --version 2>/dev/null | head -1)" "==> stress-ng built and installed from source: $(stress-ng --version 2>/dev/null | head -1)")"
    return 0
}

# 尽量补齐编译工具链 (gcc + make), 供源码编译路径使用; 幂等, 失败返回 1
ensure_toolchain() {
    command -v gcc &>/dev/null && command -v make &>/dev/null && return 0

    log "$(m "[提示] 编译工具链不完整 (gcc/make), 尝试补齐以启用源码编译 ..." "[INFO] Toolchain incomplete (gcc/make); trying to complete it to enable source build ...")"
    if [ -d "${SCRIPT_DIR}/rpms" ]; then
        # 离线: gcc 依赖链 (libgcc/libgomp 须与 gcc 同版本, 用 -Uvh 升级)
        local f
        for f in "${SCRIPT_DIR}"/rpms/libgcc-*.rpm "${SCRIPT_DIR}"/rpms/libgomp-*.rpm "${SCRIPT_DIR}"/rpms/libatomic-*.rpm \
                 "${SCRIPT_DIR}"/rpms/cpp-*.rpm "${SCRIPT_DIR}"/rpms/gcc-*.rpm "${SCRIPT_DIR}"/rpms/binutils-*.rpm \
                 "${SCRIPT_DIR}"/rpms/glibc-devel-*.rpm "${SCRIPT_DIR}"/rpms/glibc-headers-*.rpm \
                 "${SCRIPT_DIR}"/rpms/kernel-headers-*.rpm "${SCRIPT_DIR}"/rpms/libxcrypt-devel-*.rpm \
                 "${SCRIPT_DIR}"/rpms/gmp-*.rpm "${SCRIPT_DIR}"/rpms/mpfr-*.rpm "${SCRIPT_DIR}"/rpms/libmpc-*.rpm \
                 "${SCRIPT_DIR}"/rpms/isl-*.rpm "${SCRIPT_DIR}"/rpms/make-*.rpm; do
            [ -f "$f" ] || continue
            rpm -Uvh --replacepkgs --replacefiles "$f" >>"${LOG_DIR}/pkg_offline_install.log" 2>&1 || true
        done
    fi
    if ! command -v gcc &>/dev/null; then
        net_install gcc make >>"${LOG_DIR}/pkg_offline_install.log" 2>&1 || true
    fi
    command -v gcc &>/dev/null && command -v make &>/dev/null && return 0
    return 1
}

# 安装 stress-ng: 默认源码编译 0.21.04, 失败回退离线 0.15.00 RPM, 再回退 GNU stress / 在线源
ensure_stress_ng() {
    local SRC_TGZ="${SCRIPT_DIR}/src/stress-ng-0.21.04.tar.gz"
    local RPM_015="${SCRIPT_DIR}/rpms/stress-ng-0.15.00-1.el8.x86_64.rpm"

    # 1. 已装且版本 >= 0.21 → 直接使用 (FORCE_SOURCE=1 可强制重编译)
    if command -v stress-ng &>/dev/null; then
        local cur_ver
        cur_ver=$(stress-ng --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
        log "$(m "stress-ng 已安装: $(stress-ng --version 2>/dev/null | head -1)" "stress-ng installed: $(stress-ng --version 2>/dev/null | head -1)")"
        if [ -n "$cur_ver" ] && version_ge "$cur_ver" "0.21.00" && [ "${FORCE_SOURCE:-0}" != "1" ]; then
            return 0
        fi
        log "$(m "[提示] 当前版本 (${cur_ver:-未知}) 低于 0.21 或指定了 FORCE_SOURCE, 改用源码编译 0.21.04 ..." "[INFO] Current version (${cur_ver:-unknown}) below 0.21, or FORCE_SOURCE set; building 0.21.04 from source ...")"
    fi

    # 2. 默认且优先: 源码编译安装 0.21.04 (需要 gcc + make)
    if [ -f "$SRC_TGZ" ]; then
        if ! command -v gcc &>/dev/null || ! command -v make &>/dev/null; then
            ensure_toolchain || true
        fi
        if command -v gcc &>/dev/null && command -v make &>/dev/null; then
            if install_stress_ng_source "$SRC_TGZ"; then
                return 0
            fi
            log "$(m "[WARN] 源码编译 0.21.04 失败, 回退离线 RPM 0.15.00 ..." "[WARN] Source build 0.21.04 failed; falling back to offline RPM 0.15.00 ...")"
        else
            log "$(m "[WARN] gcc/make 仍不可用, 无法源码编译 0.21.04, 回退离线 RPM 0.15.00" "[WARN] gcc/make still unavailable; cannot build 0.21.04 from source; falling back to offline RPM 0.15.00")"
            log "$(m "       手工编译: tar -xzf src/stress-ng-0.21.04.tar.gz && cd stress-ng-0.21.04 && make -j\$(nproc) && install -m 755 stress-ng /usr/bin/" "       Manual build: tar -xzf src/stress-ng-0.21.04.tar.gz && cd stress-ng-0.21.04 && make -j\\$(nproc) && install -m 755 stress-ng /usr/bin/")"
        fi
    else
        log "$(m "[提示] 未找到源码包 ${SRC_TGZ}, 无法源码编译, 走离线 RPM / 在线源" "[INFO] Source archive ${SRC_TGZ} not found; cannot build from source; using offline RPM / online repo")"
    fi

    # 3. 回退: 离线 RPM 0.15.00 (老版, 功能完整但部分新参数缺失)
    #    优先直接本地 rpm 安装 (不联网); 仅 --online 且本地安装失败时才用 dnf/yum 补
    if [ -f "$RPM_015" ]; then
        if rpm -Uvh --replacepkgs "$RPM_015" &>/dev/null; then
            log "$(m "已安装 stress-ng 0.15.00 (离线 RPM 回退)" "Installed stress-ng 0.15.00 (offline RPM fallback)")"
            return 0
        fi
        if [ "${ALLOW_ONLINE}" = "1" ] && net_available \
           && { _dnf install -y "$RPM_015" &>/dev/null || _yum install -y "$RPM_015" &>/dev/null; }; then
            log "$(m "已安装 stress-ng 0.15.00 (离线 RPM 回退, dnf 在线补依赖)" "Installed stress-ng 0.15.00 (offline RPM fallback, dnf online deps)")"
            return 0
        fi
    fi

    # 4. 回退引擎: GNU stress (stress_test.sh 会自动选择)
    if command -v stress &>/dev/null; then
        log "$(m "stress-ng 不可用, 使用已就绪的 GNU stress ($(stress --version 2>/dev/null | head -1)) 作为回退引擎" "stress-ng unavailable; using ready GNU stress ($(stress --version 2>/dev/null | head -1)) as fallback engine")"
        return 0
    fi

    # 5. 在线兜底 (RHEL 8 默认仓库无 stress-ng, 需 EPEL) — 仅 --online/ALLOW_ONLINE=1 时启用
    if [ "${ALLOW_ONLINE}" != "1" ]; then
        log "$(m "[ERROR] stress-ng / stress 安装失败 (当前为纯本地模式, 未联网兜底)!" "[ERROR] stress-ng / stress install failed (local-only mode, no network fallback)!")"
        log "$(m "        离线处置: 确认 rpms/ 下有 gcc 工具链后用源码编译 0.21.04:" "        Offline fix: ensure gcc toolchain in rpms/, then build 0.21.04 from source:")"
        log "          tar -xzf src/stress-ng-0.21.04.tar.gz && cd stress-ng-0.21.04 && make -j\$(nproc) && make install"
        log "$(m "        或加 --online 允许联网兜底 (需 EPEL)" "        Or add --online to allow network fallback (EPEL required)")"
        exit 1
    fi
    if ! net_available; then
        log "$(m "[ERROR] stress-ng / stress 安装失败 (网络不可用, 在线兜底不可达)!" "[ERROR] stress-ng / stress install failed (network unavailable, online fallback unreachable)!")"
        log "$(m "        离线处置: 确认 rpms/ 下有 gcc 工具链后用源码编译 0.21.04:" "        Offline fix: ensure gcc toolchain in rpms/, then build 0.21.04 from source:")"
        log "          tar -xzf src/stress-ng-0.21.04.tar.gz && cd stress-ng-0.21.04 && make -j\$(nproc) && make install"
        exit 1
    fi
    log "$(m "安装 stress-ng ..." "Installing stress-ng ...")"
    if _dnf install -y stress-ng &>/dev/null; then
        return 0
    fi
    log "$(m "[提示] RHEL 8 官方仓库 (BaseOS/AppStream) 不含 stress-ng, 尝试安装 EPEL 仓库..." "[INFO] RHEL 8 base repos (BaseOS/AppStream) do not provide stress-ng; trying EPEL repo...")"
    if _dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-8.noarch.rpm &>/dev/null \
       || _dnf install -y https://mirrors.aliyun.com/epel/epel-release-latest-8.noarch.rpm &>/dev/null; then
        log "$(m "EPEL 仓库安装成功, 重试安装 stress-ng ..." "EPEL repo installed; retrying stress-ng install ...")"
        if _dnf install -y stress-ng; then
            return 0
        fi
    fi

    log "$(m "[ERROR] stress-ng / stress 安装失败!" "[ERROR] stress-ng / stress installation failed!")"
    log "$(m "        优先: 源码编译 0.21.04 (需 gcc/make):" "        Preferred: build 0.21.04 from source (needs gcc/make):")"
    log "          tar -xzf src/stress-ng-0.21.04.tar.gz && cd stress-ng-0.21.04 && make -j\$(nproc) && make install"
    log "$(m "        备选: 有外网装 EPEL 后:" "        Alternative (with internet): after installing EPEL:")"
    log "          dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-8.noarch.rpm"
    log "          dnf install -y stress-ng"
    exit 1
}

install_deps() {
    log "$(m "==> 检查/安装依赖 (gcc, make, stress-ng, sysstat, lm_sensors, ipmitool, dmidecode)..." "==> Checking/installing dependencies (gcc, make, stress-ng, sysstat, lm_sensors, ipmitool, dmidecode)...")"

    # 离线优先: 同目录存在 rpms/ 离线包且依赖未满足时, 先离线安装
    # 注意: gcc/make 是源码编译 stress-ng 0.21.04 的前置条件, 必须纳入检查
    local need_offline=0
    command -v gcc &>/dev/null || need_offline=1
    command -v make &>/dev/null || need_offline=1
    { command -v stress-ng &>/dev/null || command -v stress &>/dev/null; } || need_offline=1
    command -v mpstat &>/dev/null || need_offline=1
    command -v sensors &>/dev/null || need_offline=1
    command -v ipmitool &>/dev/null || need_offline=1
    command -v dmidecode &>/dev/null || need_offline=1
    if [ "$need_offline" -eq 1 ] && [ -d "${SCRIPT_DIR}/rpms" ] && ls "${SCRIPT_DIR}"/rpms/*.rpm &>/dev/null; then
        # 必须 || true: 该函数以非 0 表示"部分包未装上", 在 set -e 下会直接终止脚本。
        # 后续各依赖检查会再次确认, 缺什么走在线兜底补什么。
        install_from_offline || true
    fi

    # 在线兜底: 仅显式 --online / ALLOW_ONLINE=1 时, 对本地装完仍缺的依赖走在线源
    # 默认纯本地模式: 不探测网络、不调用任何在线安装, 缺项仅汇总提示
    if [ "${ALLOW_ONLINE}" = "1" ]; then
        if ! command -v gcc &>/dev/null; then
            log "$(m "安装 gcc (编译工具链)..." "Installing gcc (toolchain)...")"
            net_install gcc || true
        fi
        if ! command -v make &>/dev/null; then
            log "$(m "安装 make ..." "Installing make ...")"
            net_install make || true
        fi
    fi
    ensure_stress_ng
    if [ "${ALLOW_ONLINE}" = "1" ]; then
        if ! command -v mpstat &>/dev/null; then
            log "$(m "安装 sysstat ..." "Installing sysstat ...")"
            net_install sysstat || true
        fi
        # 温度/功耗/序列号工具可选, 安装失败不阻断
        command -v sensors &>/dev/null || { log "$(m "安装 lm_sensors ..." "Installing lm_sensors ...")"; net_install lm_sensors || true; }
        command -v ipmitool &>/dev/null || { log "$(m "安装 ipmitool ..." "Installing ipmitool ...")"; net_install ipmitool || true; }
        command -v dmidecode &>/dev/null || { log "$(m "安装 dmidecode ..." "Installing dmidecode ...")"; net_install dmidecode || true; }
    else
        local missing=()
        command -v gcc &>/dev/null || missing+=("gcc")
        command -v make &>/dev/null || missing+=("make")
        command -v mpstat &>/dev/null || missing+=("sysstat(mpstat)")
        command -v sensors &>/dev/null || missing+=("lm_sensors")
        command -v ipmitool &>/dev/null || missing+=("ipmitool")
        command -v dmidecode &>/dev/null || missing+=("dmidecode")
        if [ "${#missing[@]}" -gt 0 ]; then
            log "$(m "[提示] 纯本地模式 (未指定 --online), 以下依赖本地包未能装上且不联网兜底: ${missing[*]}" "[INFO] Local-only mode (no --online); these deps were not installed from local packages and no network fallback was attempted: ${missing[*]}")"
            log "$(m "       需要联网兜底请加 --online (先探测网络, 仅补缺失项)" "       Add --online to allow network fallback (probes network, fills gaps only)")"
        fi
    fi

    if command -v stress-ng &>/dev/null; then
        log "$(m "压测引擎: $(stress-ng --version 2>/dev/null | head -1)" "Stress engine: $(stress-ng --version 2>/dev/null | head -1)")"
    elif command -v stress &>/dev/null; then
        log "$(m "压测引擎: $(stress --version 2>/dev/null | head -1)" "Stress engine: $(stress --version 2>/dev/null | head -1)")"
    else
        log "$(m "[WARN] 未检测到压测引擎 (stress-ng / stress), 压测将失败!" "[WARN] No stress engine (stress-ng / stress) detected; stress test will fail!")"
    fi
    log "$(m "依赖检查完成" "Dependency check complete")"
}

check_env() {
    log "$(m "==> 环境检查..." "==> Environment check...")"

    # 系统时钟合理性检查: CMOS 电池失效/未对时的机器常见年份回退到 2018 或更早,
    # 会导致 tar 解包报"时间戳在未来"、make 编译 clock skew、压测日志与报告时间全错
    local sys_year
    sys_year=$(date +%Y 2>/dev/null || echo 0)
    if [ "$sys_year" -lt 2020 ] 2>/dev/null; then
        log "$(m "[WARN] 系统时间异常: $(date '+%Y-%m-%d %H:%M:%S') (年份 ${sys_year})" "[WARN] System clock abnormal: $(date '+%Y-%m-%d %H:%M:%S') (year ${sys_year})")"
        log "$(m "       影响: tar 解包报时间戳在未来 / make 编译 clock skew / 压测日志与报告时间错误" "       Effects: tar 'timestamp in future' / make clock skew / wrong test log and report times")"
        log "$(m "       建议先对时后再跑: date -s 'YYYY-MM-DD HH:MM:SS'" "       Fix clock first, then rerun: date -s 'YYYY-MM-DD HH:MM:SS'")"
        log "$(m "              或: chronyc -a makestep   /   ntpdate -u <NTP 服务器>" "              or: chronyc -a makestep   /   ntpdate -u <NTP server>")"
    fi

    local cores=$(nproc)
    local mem_kb=$(grep MemTotal /proc/meminfo | awk '{print $2}')
    local mem_gb=$((mem_kb / 1024 / 1024))
    local cpu_model=$(grep -m1 "model name" /proc/cpuinfo | cut -d: -f2 | sed 's/^[ \t]*//')

    log "$(m "CPU 型号: ${cpu_model}" "CPU model: ${cpu_model}")"
    log "$(m "CPU 逻辑核心: ${cores}" "Logical CPUs: ${cores}")"
    log "$(m "物理内存: ${mem_gb} GB" "Physical memory: ${mem_gb} GB")"
    # 与 stress_test.sh v2.2 的配额策略保持一致: MemTotal 的 90%, 且至少保留 8GB
    log "$(m "压测将按系统实际资源动态满载: CPU ${cores} 核 / 内存约 $(( mem_gb * 9 / 10 )) GB (占 MemTotal 90%, 保留 >= 8GB)" "Load will use actual resources: CPU cores ${cores} / memory about $(( mem_gb * 9 / 10 )) GB (90% of MemTotal, keep >= 8GB)")"

    # 兜底: 内存过小 (< 8GB) 时提醒, 避免 OOM 影响生产
    if [ "$mem_gb" -lt 8 ]; then
        log "$(m "[WARN] 检测到内存仅 ${mem_gb} GB, 满载压测风险较高!" "[WARN] Only ${mem_gb} GB RAM detected; full-load stress is risky!")"
        # 非交互/守护模式下不读取 stdin, 否则 read 会立即失败或永久阻塞
        if [ -t 0 ] && [ "${STRESS_DAEMON_CHILD:-0}" != "1" ] && [ "$DAEMON_MODE" -eq 0 ]; then
            local ans=""
            read -r -p "$(m "是否继续? (y/N): " "Continue? (y/N): ")" ans || true
            if [[ ! "$ans" =~ ^[Yy]$ ]]; then
                log "$(m "已取消" "Cancelled")"
                exit 1
            fi
        else
            log "$(m "[提示] 非交互/守护模式, 自动继续 (如需中止请 kill 进程)" "[INFO] Non-interactive/daemon mode; continuing automatically (kill the process to abort)")"
        fi
    fi

    # 磁盘空间检查 (报告/日志落盘)
    local avail_gb=$(df -BG "${SCRIPT_DIR}" | awk 'NR==2 {print $4}' | tr -d 'G')
    log "$(m "工作目录剩余空间: ${avail_gb} GB" "Free space in work dir: ${avail_gb} GB")"
    if [ "${avail_gb%G}" -lt 5 ]; then
        log "$(m "[ERROR] 剩余空间不足 5GB!" "[ERROR] Less than 5GB free space!")"
        exit 1
    fi

    # 电源/散热提醒
    log "$(m "[提示] 请确认机房散热与供电充足 (双路 7763 满载功耗约 600~900W)" "[INFO] Ensure adequate cooling and power (dual 7763 full load draws ~600~900W)")"
}

run_stress_and_monitor() {
    log "$(m "==> 启动压测 (${DURATION_HOURS} 小时 / ${DURATION_SEC}s) 与监控..." "==> Starting stress test (${DURATION_HOURS} h / ${DURATION_SEC}s) and monitor...")"

    # 清理可能残留的旧监控进程 (上次运行失败时可能遗留)
    pkill -f "monitor.sh" 2>/dev/null || true
    sleep 1

    # 先启动监控 (后台), 传入采样间隔与计划时长(小时, 写入 CSV 元数据)
    bash "${SCRIPT_DIR}/monitor.sh" 10 "${DURATION_HOURS}" > "${LOG_DIR}/monitor_console.log" 2>&1 &
    MONITOR_PID=$!
    log "$(m "监控已启动, PID: ${MONITOR_PID}, 日志: ${LOG_DIR}/monitor_console.log" "Monitor started, PID: ${MONITOR_PID}, log: ${LOG_DIR}/monitor_console.log")"
    sleep 2

    # 再启动压测 (前台阻塞, --timeout 自动结束)
    # 通过 --log-file 让 stress-ng 写详细日志
    bash "${SCRIPT_DIR}/stress_test.sh" "${DURATION_HOURS}"

    STRESS_RC=$?
    log "$(m "压测进程结束, 退出码: ${STRESS_RC}" "Stress process ended, exit code: ${STRESS_RC}")"

    # 压测异常退出时提示检查, 但继续收集已有数据
    if [ "$STRESS_RC" -ne 0 ]; then
        log "$(m "[WARN] 压测进程退出码非 0, 请检查上方日志!" "[WARN] Stress exit code non-zero; check log above!")"
        log "$(m "       常见原因: stress-ng 参数不兼容 / 内存不足 / 被外部 kill" "       Common causes: incompatible stress-ng args / insufficient memory / killed externally")"
        log "$(m "       若为参数问题, 请确认已使用最新版 stress_test.sh (含参数兼容探测)" "       If an argument issue, ensure latest stress_test.sh is used (includes arg compatibility probe)")"
    fi

    # 压测完成后, 监控继续采集 30 秒再停止 (保留压测结束后的收尾状态)
    log "$(m "压测已结束, 监控继续采集 30 秒后停止..." "Stress finished; monitor continues for 30s then stops...")"
    sleep 30

    # 停止监控
    log "$(m "停止监控 (PID: ${MONITOR_PID})..." "Stopping monitor (PID: ${MONITOR_PID})...")"
    kill -TERM "${MONITOR_PID}" 2>/dev/null || true
    sleep 2
    # 兜底清理
    pkill -f "monitor.sh" 2>/dev/null || true

    # 找最新 CSV
    LATEST_CSV=$(ls -t "${LOG_DIR}"/monitor_*.csv 2>/dev/null | head -1)
    if [ -z "$LATEST_CSV" ]; then
        log "$(m "[ERROR] 未找到监控 CSV!" "[ERROR] Monitor CSV not found!")"
        exit 1
    fi
    log "$(m "监控数据: ${LATEST_CSV}" "Monitor data: ${LATEST_CSV}")"

    # 生成报告 (传入计划压测时长与压测退出码, 用于"系统未崩溃"验收判定)
    local ts=$(date +%Y%m%d_%H%M%S)
    local html="${REPORT_DIR}/stress_report_${ts}.html"
    log "$(m "生成报告: ${html}" "Generating report: ${html}")"
    python3 "${SCRIPT_DIR}/generate_report.py" "${LATEST_CSV}" "${html}" \
        --duration "${DURATION_SEC}" --rc "${STRESS_RC}"

    # 收集 stress-ng 汇总
    local stress_log=$(ls -t "${LOG_DIR}"/stress_*.log 2>/dev/null | grep -v monitor | head -1)
    if [ -n "$stress_log" ]; then
        log "$(m "stress-ng 详细日志: ${stress_log}" "stress-ng detail log: ${stress_log}")"
    fi

    log "=================================================="
    log "$(m "  全部完成!" "  All done!")"
    log "$(m "  HTML 报告: ${html}" "  HTML report : ${html}")"
    log "$(m "  监控 CSV:  ${LATEST_CSV}" "  Monitor CSV : ${LATEST_CSV}")"
    log "$(m "  stress-ng 日志: ${stress_log:-N/A}" "  stress-ng log: ${stress_log:-N/A}")"
    log "=================================================="
}

#------------------------------- 入口 -----------------------------------------
main() {
    ORIG_ARGS=("$@")
    parse_args "$@"
    # 非 root 自动 sudo 提权 (原参数原样带回), 无需手写 sudo bash run_all.sh
    need_root "${ORIG_ARGS[@]}"
    maybe_daemonize

    # ===== 以下为守护态(或前台)实际执行 =====
    trap 'rm -f "$DAEMON_PID_FILE" 2>/dev/null || true' EXIT INT TERM
    echo $$ > "$DAEMON_PID_FILE" 2>/dev/null || true
    log "$(m "==> 系统满负载压测 (stress-ng + 监控 + 报告), PID: $$" "==> Full-load stress test (stress-ng + monitor + report), PID: $$")"

    if [ "${#DURATION_ARGS[@]}" -gt 0 ]; then
        prompt_duration "${DURATION_ARGS[@]}"
    else
        prompt_duration
    fi

    install_deps
    check_env
    run_stress_and_monitor

    rm -f "$DAEMON_PID_FILE" 2>/dev/null || true
}

main "$@"
