#!/bin/bash
#=============================================================================
# install.sh — 依赖一键安装 (独立脚本; 只装依赖, 不跑压测、不生成报告)
#
# 用途: 现场单独安装 stress-test 的全部离线依赖, 尤其是 EDAC 工具链
#       (sysfsutils -> libedac -> edac-util -> edac-utils), 便于在压测前
#       先用 edac-util -s/-v 核对内存 CE/UE 基线。
#
# 用法:
#   sudo bash install.sh                 # 安装全部离线依赖 (交互确认)
#   sudo bash install.sh --edac-only     # 只装 EDAC 工具链 (现场快速修复依赖)
#   sudo bash install.sh --check         # 只检查不安装, 打印各依赖状态
#   sudo bash install.sh --offline       # 纯内网: 跳过一切在线尝试与网络探测
#   sudo bash install.sh -h|--help       # 帮助
#
# 环境变量:
#   OFFLINE_ONLY=1      同 --offline
#   NET_PROBE_SEC=4     网络探测单主机连接超时 (秒)
#   NET_TIMEOUT_SEC=10  dnf/yum 单请求超时 (秒)
#   NET_RETRIES=1       dnf/yum 重试次数
#   LC_ALL=C.UTF-8      v3.0 起脚本自动修正 C/POSIX locale, 一般无需手动设
#
# 依赖安装策略 (离线优先):
#   1) dnf/yum 批量事务安装 rpms/ 全部包 (自动解析依赖顺序)
#   2) 失败回退 rpm 逐个安装, 多轮循环处理依赖顺序
#   3) edac 链单独按 sysfsutils -> libedac -> edac-util -> edac-utils 顺序强装
#      (EPEL8 自 0.18-18 起拆分, 缺 libedac 会报 "libedac.so.1 is needed by")
#   4) 在线兜底仅在检测到达网络时才尝试, 且带超时/重试上限
#
# 适用: RHEL 8.x / Rocky 8.x (x86_64), 需 root 或 sudo
#=============================================================================

# 注意: 不用 set -e —— 安装过程大量命令预期失败 (探测/版本比较/回退),
# set -e 会在失败处静默终止。全程显式判断返回码。
set -uo pipefail

#------------------------------- 中文 locale 自愈 --------------------------------
# 现象: 终端 locale 为 C/POSIX 时, bash 把脚本里的 UTF-8 中文提示按单字节解释,
#       read -p / echo / printf 输出成乱码 (方块或 \xxx)。
# 处理: 若当前 locale 非 UTF-8, 优先切到 C.UTF-8 (glibc 2.28+ 内置, RHEL8 自带),
#       其次 zh_CN.UTF-8 / en_US.UTF-8。用户已显式设 UTF-8 时不覆盖。
_ensure_utf8_locale() {
    local cur="${LC_ALL:-${LANG:-}}"
    case "$cur" in
        *UTF-8*|*utf8*|*UTF8*|*utf-8*) return 0 ;;   # 已是 UTF-8, 尊重用户设置
    esac
    local cand
    for cand in C.UTF-8 C.utf8 zh_CN.UTF-8 en_US.UTF-8; do
        if locale -a 2>/dev/null | grep -qiFx "$cand"; then
            export LANG="$cand"
            export LC_ALL="$cand"
            return 0
        fi
    done
    # 兜底: 即使 locale -a 查不到也强设 C.UTF-8 (多数现代 glibc 可用)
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
RPM_DIR="${RPM_DIR:-${SCRIPT_DIR}/rpms}"
LOG_DIR="${LOG_DIR:-/var/log/stress_test}"
PKG_LOG="${LOG_DIR}/install_deps.log"
mkdir -p "$LOG_DIR"

NET_PROBE_SEC="${NET_PROBE_SEC:-4}"
NET_PROBE_HOSTS="${NET_PROBE_HOSTS:-mirrors.aliyun.com mirrors.cloud.tencent.com mirrors.rockylinux.org}"
NET_PROBE_PORT="${NET_PROBE_PORT:-443}"
NET_TIMEOUT_SEC="${NET_TIMEOUT_SEC:-10}"
NET_RETRIES="${NET_RETRIES:-1}"
OFFLINE_ONLY="${OFFLINE_ONLY:-0}"

EDAC_ONLY=0
CHECK_ONLY=0

#------------------------------- 函数区 ---------------------------------------
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        log "$(m "[错误] 请用 root 运行: sudo bash install.sh" "[ERROR] Run as root: sudo bash install.sh")"
        exit 1
    fi
}

_to() {
    local secs="$1"; shift
    if command -v timeout &>/dev/null; then
        timeout -s KILL "$secs" "$@"
    else
        "$@"
    fi
}

net_available() {
    [ "${OFFLINE_ONLY}" = "1" ] && return 1
    local h
    for h in ${NET_PROBE_HOSTS}; do
        if _to "${NET_PROBE_SEC}" bash -c "exec 3<>/dev/tcp/${h}/${NET_PROBE_PORT}" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

_dnf() {
    command -v dnf &>/dev/null || return 127
    dnf --setopt=timeout="${NET_TIMEOUT_SEC}" --setopt=retries="${NET_RETRIES}" "$@"
}
_yum() {
    command -v yum &>/dev/null || return 127
    yum --setopt=timeout="${NET_TIMEOUT_SEC}" --setopt=retries="${NET_RETRIES}" "$@"
}

# 读取 RPM 包名 / 版本-发行号
rpm_name()    { rpm -qp --qf '%{NAME}' "$1" 2>/dev/null || true; }
rpm_version() { rpm -qp --qf '%{VERSION}-%{RELEASE}' "$1" 2>/dev/null || true; }

# 已安装包的版本-发行号
installed_version() {
    local n="$1"
    rpm -q --qf '%{VERSION}-%{RELEASE}' "$n" 2>/dev/null || echo ""
}

usage() {
    if [ "$_STRESS_ZH" = "1" ]; then
        cat <<EOF
用法: sudo bash install.sh [选项]

选项:
  --edac-only    只安装 EDAC 工具链 (sysfsutils/libedac/edac-util/edac-utils)
  --check        只检查依赖状态, 不安装
  --offline      纯内网模式, 跳过一切在线尝试与网络探测
  -h, --help     显示本帮助

环境变量:
  OFFLINE_ONLY=1      同 --offline
  NET_PROBE_SEC=4     网络探测单主机连接超时 (秒)
  NET_TIMEOUT_SEC=10  dnf/yum 单请求超时 (秒)
  NET_RETRIES=1       dnf/yum 重试次数
  RPM_DIR=路径        覆盖 rpms/ 目录位置

示例:
  sudo bash install.sh --check           # 先看缺什么
  sudo bash install.sh --edac-only       # 现场快速修复 edac-util 依赖
  sudo bash install.sh --offline         # 纯内网全量安装
  sudo OFFLINE_ONLY=1 bash install.sh    # 同上

日志: ${PKG_LOG}
EOF
    else
        cat <<EOF
Usage: sudo bash install.sh [options]

Options:
  --edac-only    Install only the EDAC toolchain (sysfsutils/libedac/edac-util/edac-utils)
  --check        Only check dependency status; do not install
  --offline      Offline mode: skip all online attempts and network probe
  -h, --help     Show this help

Environment:
  OFFLINE_ONLY=1      same as --offline
  NET_PROBE_SEC=4     per-host network probe timeout (s)
  NET_TIMEOUT_SEC=10  dnf/yum single request timeout (s)
  NET_RETRIES=1       dnf/yum retries
  RPM_DIR=PATH        override rpms/ location
  STRESS_LANG=auto    auto | zh | en (auto uses English on non-UTF-8 consoles)

Examples:
  sudo bash install.sh --check           # list what is missing
  sudo bash install.sh --edac-only       # quick-fix edac-util deps on site
  sudo bash install.sh --offline         # full offline install
  sudo OFFLINE_ONLY=1 bash install.sh    # same as above

Log: ${PKG_LOG}
EOF
    fi
}

# 检查单个依赖包状态 (名字 / 是否已装 / 目标版本)
check_one() {
    local rpmfile="$1"
    local name ver cur
    name=$(rpm_name "$rpmfile")
    [ -n "$name" ] || { printf "$(m '  [?] %-28s (无法读取包名)\n' '  [?] %-28s (unreadable package)\n')" "$(basename "$rpmfile")"; return; }
    ver=$(rpm_version "$rpmfile")
    cur=$(installed_version "$name")
    if [ -z "$cur" ]; then
        printf "$(m '  [ ] %-28s 未安装 (目标 %s)\n' '  [ ] %-28s not installed (target %s)\n')" "$name" "$ver"
    elif [ "$cur" = "$ver" ]; then
        printf '  [OK] %-28s %s\n' "$name" "$cur"
    else
        printf "$(m '  [~] %-28s 已装 %s (目标 %s)\n' '  [~] %-28s installed %s (target %s)\n')" "$name" "$cur" "$ver"
    fi
}

# 全量状态检查
do_check() {
    log "$(m "========== 依赖状态检查 (rpm 源: ${RPM_DIR}) ==========" "========== Dependency status (rpms: ${RPM_DIR}) ==========")"
    if [ ! -d "$RPM_DIR" ]; then
        log "$(m "[错误] 未找到 rpms/ 目录: ${RPM_DIR}" "[ERROR] rpms/ directory not found: ${RPM_DIR}")"
        return 1
    fi
    printf "$(m '  [状态] 包名                          版本信息\n' '  [STAT] Package                        Version\n')"
    printf '  ------------------------------------------------------------\n'
    local f
    for f in "${RPM_DIR}"/*.rpm; do
        [ -f "$f" ] || continue
        check_one "$f"
    done
    printf '  ------------------------------------------------------------\n'
    printf "$(m '  图例: [OK]=已装且版本一致  [~]=版本不同  [ ]=未安装  [?]=无法读取\n' '  Legend: [OK]=installed & matches  [~]=version differs  [ ]=not installed  [?]=unreadable\n')"
    echo ""
    log "$(m "--- EDAC 工具命令 ---" "--- EDAC tools ---")"
    if command -v edac-util &>/dev/null; then
        log "$(m "edac-util: 已安装 ($(command -v edac-util))" "edac-util: installed ($(command -v edac-util))")"
        edac-util -s 2>&1 | head -3 || true
    else
        log "$(m "edac-util: 未安装" "edac-util: not installed")"
    fi
    log "$(m "--- 其他关键命令 ---" "--- Other key commands ---")"
    local cmd
    for cmd in gcc make stress-ng stress mpstat sensors ipmitool dmidecode; do
        if command -v "$cmd" &>/dev/null; then
            log "  [OK] ${cmd}"
        else
            log "$(m "  [ ] ${cmd} 缺失" "  [ ] ${cmd} missing")"
        fi
    done
}

# 安装单个 RPM: 已装同版本跳过 / 否则升级 / 失败回退 --nodeps
install_one() {
    local f="$1" name ver cur
    name=$(rpm_name "$f")
    [ -n "$name" ] || { log "$(m "[警告] 无法读取包名, 跳过: $(basename "$f")" "[WARN] Cannot read package name; skipping: $(basename "$f")")"; return 1; }
    ver=$(rpm_version "$f")
    cur=$(installed_version "$name")
    if [ -n "$cur" ] && [ "$cur" = "$ver" ]; then
        log "$(m "  已安装: ${name}-${ver} (跳过)" "  Installed: ${name}-${ver} (skipped)")"
        return 0
    fi
    if [ -n "$cur" ]; then
        if rpm -Uvh --replacepkgs --replacefiles "$f" >>"${PKG_LOG}" 2>&1; then
            log "$(m "  已升级: ${name} (${cur} -> ${ver})" "  Upgraded: ${name} (${cur} -> ${ver})")"
            return 0
        fi
    else
        if rpm -Uvh "$f" >>"${PKG_LOG}" 2>&1; then
            log "$(m "  已安装: ${name}-${ver}" "  Installed: ${name}-${ver}")"
            return 0
        fi
    fi
    # 依赖/版本冲突回退
    if rpm -Uvh --nodeps "$f" >>"${PKG_LOG}" 2>&1; then
        log "$(m "  已安装(忽略依赖): ${name}-${ver}" "  Installed (deps ignored): ${name}-${ver}")"
        return 0
    fi
    log "$(m "  [警告] 安装失败: $(basename "$f") (详见 ${PKG_LOG})" "  [WARN] Install failed: $(basename "$f") (see ${PKG_LOG})")"
    return 1
}

# EDAC 工具链专项安装: 严格按依赖顺序 (EPEL8 0.18 拆分后的闭环)
install_edac_chain() {
    log "$(m "==> EDAC 工具链专项安装 (sysfsutils -> libedac -> edac-util -> edac-utils)" "==> EDAC toolchain install (sysfsutils -> libedac -> edac-util -> edac-utils)")"
    local -a chain=(
        "sysfsutils-2.1.0-25.el8.x86_64.rpm"
        "libedac-0.18-27.el8.x86_64.rpm"
        "edac-util-0.18-27.el8.x86_64.rpm"
        "edac-utils-0.18-27.el8.x86_64.rpm"
    )
    local f found=0 rc=0
    for f in "${chain[@]}"; do
        if [ -f "${RPM_DIR}/${f}" ]; then
            found=$((found + 1))
            install_one "${RPM_DIR}/${f}" || rc=1
        else
            log "$(m "  [警告] 离线包缺失: ${f}" "  [WARN] Missing offline package: ${f}")"
            rc=1
        fi
    done
    [ "$found" -eq 0 ] && { log "$(m "[警告] rpms/ 未找到任何 EDAC 相关 RPM" "[WARN] No EDAC-related RPMs found in rpms/")"; return 1; }

    # 验证
    echo ""
    log "$(m "--- EDAC 验证 ---" "--- EDAC verify ---")"
    if command -v edac-util &>/dev/null; then
        log "$(m "edac-util 已就绪: $(command -v edac-util)" "edac-util ready: $(command -v edac-util)")"
        local out
        out=$(edac-util -s 2>&1)
        local erc=$?
        if [ "$erc" -eq 0 ] && [ -z "$out" ]; then
            log "$(m "  edac-util -s: EDAC 就绪, 无错误" "  edac-util -s: EDAC ready, no errors")"
        elif echo "$out" | grep -qi "No memory controller data found"; then
            log "$(m "  edac-util -s: 驱动未加载 (No memory controller data found), 不影响工具本身" "  edac-util -s: driver not loaded (No memory controller data found); tool itself is OK")"
        else
            log "$(m "  edac-util -s 输出: ${out}" "  edac-util -s output: ${out}")"
        fi
        log "$(m "  逐 mc/dimm 计数: edac-util -v" "  Per mc/dimm counts: edac-util -v")"
    else
        log "$(m "  [警告] edac-util 命令仍不可用, 请检查 ${PKG_LOG}" "  [WARN] edac-util command still unavailable; check ${PKG_LOG}")"
        rc=1
    fi
    return "$rc"
}

# 全量离线安装
install_all_offline() {
    if [ ! -d "$RPM_DIR" ]; then
        log "$(m "[错误] 未找到 rpms/ 目录: ${RPM_DIR}" "[ERROR] rpms/ directory not found: ${RPM_DIR}")"
        return 1
    fi
    local -a rpms=() dev_pkgs=() f
    for f in "${RPM_DIR}"/*.rpm; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in
            glibc-devel-*|glibc-headers-*|libxcrypt-devel-*) dev_pkgs+=("$f") ;;
            *) rpms+=("$f") ;;
        esac
    done
    [ "${#rpms[@]}" -gt 0 ] || [ "${#dev_pkgs[@]}" -gt 0 ] || { log "$(m "[错误] rpms/ 内无 RPM 文件" "[ERROR] No RPM files in rpms/")"; return 1; }
    log "$(m "==> 检测到离线 RPM: 常规 ${#rpms[@]} + 开发头 ${#dev_pkgs[@]} 个" "==> Offline RPMs: ${#rpms[@]} regular + ${#dev_pkgs[@]} dev-header")"

    local failed=0
    local -a all_pkgs=("${rpms[@]}" "${dev_pkgs[@]}")

    # 1) dnf/yum 批量事务
    if command -v dnf &>/dev/null; then
        if net_available; then
            log "$(m "网络探测通过, 允许在线补依赖 (超时 ${NET_TIMEOUT_SEC}s / 重试 ${NET_RETRIES})" "Network probe OK; online deps allowed (timeout ${NET_TIMEOUT_SEC}s / retries ${NET_RETRIES})")"
            if _dnf install -y "${all_pkgs[@]}" >"${PKG_LOG}" 2>&1; then
                log "$(m "依赖安装完成 (dnf, 在线补依赖)" "Dependency install done (dnf, with online fallback)")"
            elif _dnf install -y --disablerepo='*' "${all_pkgs[@]}" >>"${PKG_LOG}" 2>&1; then
                log "$(m "依赖安装完成 (dnf, 纯本地)" "Dependency install done (dnf, local only)")"
            else
                log "$(m "[警告] dnf 批量安装未完全成功, 回退 rpm 逐个安装" "[WARN] dnf batch install incomplete; falling back to rpm one-by-one")"
                failed=1
            fi
        else
            log "$(m "网络探测失败 (或 --offline), 直接纯本地安装" "Network probe failed (or --offline); local install only")"
            if _dnf install -y --disablerepo='*' "${all_pkgs[@]}" >"${PKG_LOG}" 2>&1; then
                log "$(m "依赖安装完成 (dnf, 纯本地)" "Dependency install done (dnf, local only)")"
            else
                log "$(m "[警告] dnf 本地安装未完全成功, 回退 rpm 逐个安装" "[WARN] dnf local install incomplete; falling back to rpm one-by-one")"
                failed=1
            fi
        fi
    elif command -v yum &>/dev/null; then
        if net_available && _yum install -y "${all_pkgs[@]}" >"${PKG_LOG}" 2>&1; then
            log "$(m "依赖安装完成 (yum, 在线补依赖)" "Dependency install done (yum, with online fallback)")"
        elif _yum install -y --disablerepo='*' "${all_pkgs[@]}" >>"${PKG_LOG}" 2>&1; then
            log "$(m "依赖安装完成 (yum, 纯本地)" "Dependency install done (yum, local only)")"
        else
            log "$(m "[警告] yum 批量安装未完全成功, 回退 rpm 逐个安装" "[WARN] yum batch install incomplete; falling back to rpm one-by-one")"
            failed=1
        fi
    else
        log "$(m "[警告] 系统无 dnf/yum, 直接回退 rpm 逐个安装" "[WARN] No dnf/yum; falling back to rpm one-by-one")"
        failed=1
    fi

    # 2) rpm 多轮逐个安装 (处理依赖顺序)
    if [ "$failed" -eq 1 ]; then
        log "$(m "--- rpm 逐个安装 (多轮处理依赖顺序) ---" "--- rpm one-by-one (multiple rounds for dependency order) ---")"
        local progress=1
        while [ "$progress" -eq 1 ]; do
            progress=0
            for f in "${rpms[@]}"; do
                local name cur ver
                name=$(rpm_name "$f")
                [ -n "$name" ] || continue
                cur=$(installed_version "$name")
                ver=$(rpm_version "$f")
                if [ -n "$cur" ] && [ "$cur" = "$ver" ]; then
                    continue
                fi
                if install_one "$f"; then
                    progress=1
                fi
            done
        done
    fi

    # 3) EDAC 链专项 (确保依赖顺序正确, 修复 v2.8 漏带 libedac 的问题)
    echo ""
    install_edac_chain || failed=1

    return "$failed"
}

# 全量状态汇总
summary() {
    echo ""
    log "$(m "========== 安装后状态 ==========" "========== Status after install ==========")"
    do_check
}

#------------------------------- 参数解析 -------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        --edac-only) EDAC_ONLY=1 ;;
        --check)     CHECK_ONLY=1 ;;
        --offline)   OFFLINE_ONLY=1 ;;
        -h|--help)   usage; exit 0 ;;
        *) log "$(m "[警告] 忽略未知参数: $1" "[WARN] Ignoring unknown option: $1")" ;;
    esac
    shift
done

#------------------------------- 主流程 ---------------------------------------
need_root

if [ "$CHECK_ONLY" -eq 1 ]; then
    do_check
    exit 0
fi

echo "=========================================================="
echo "$(m "  stress-test 依赖一键安装 (v3.1)" "  stress-test dependency installer (v3.1)")"
echo "$(m "  终端无法显示中文时自动切换英文提示 (STRESS_LANG=auto|zh|en)" "  English messages auto-selected when terminal cannot display Chinese")"
echo "=========================================================="

rc=0
if [ "$EDAC_ONLY" -eq 1 ]; then
    install_edac_chain || rc=1
else
    install_all_offline || rc=1
fi

summary
if [ "$rc" -eq 0 ]; then
    log "$(m "[完成] 依赖安装结束, 无致命错误 (个别可选包失败不影响压测)" "[DONE] Dependency install finished without fatal errors (optional package failures do not block stress test)")"
else
    log "$(m "[完成] 依赖安装结束, 但有部分包未成功, 请检查 ${PKG_LOG}" "[DONE] Dependency install finished, but some packages failed; check ${PKG_LOG}")"
fi
exit "$rc"
