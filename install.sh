#!/bin/bash
#=============================================================================
# install.sh — 依赖一键安装 (独立脚本; 只装依赖, 不跑压测、不生成报告)
#
# 用途: 现场单独安装 stress-test 的全部离线依赖, 尤其是 EDAC 工具链
#       (sysfsutils -> libedac -> edac-util -> edac-utils), 便于在压测前
#       先用 edac-util -s/-v 核对内存 CE/UE 基线; stress-ng 优先源码编译 0.21.04。
#
# 用法: 直接 bash install.sh 即可, 无需手写 sudo (非 root 时脚本自动 sudo 提权)
#   bash install.sh                      # 安装全部离线依赖 + 源码编译 stress-ng 0.21.04
#   bash install.sh --edac-only          # 只装 EDAC 工具链 (现场快速修复依赖)
#   bash install.sh --check              # 只检查不安装, 打印各依赖状态 (不需 root)
#   bash install.sh --online             # 本地装完仍缺依赖时才允许联网兜底 (慢, 默认关闭)
#   bash install.sh -h|--help            # 帮助
#
# 环境变量:
#   ALLOW_ONLINE=1      同 --online (默认 0: 全程纯本地, 不探测网络、不访问网络)
#   NET_PROBE_SEC=4     网络探测单主机连接超时 (秒, 仅 --online 时使用)
#   NET_TIMEOUT_SEC=10  dnf/yum 单请求超时 (秒, 仅 --online 时使用)
#   NET_RETRIES=1       dnf/yum 重试次数
#   STRESS_NG_SRC=路径  覆盖 src/stress-ng-0.21.04.tar.gz 位置
#   MAKE_JOBS=N         源码编译并发数 (默认 nproc; 小内存机器可调小)
#   FORCE_SOURCE=1      已装 >= 0.21 仍强制重新源码编译
#   LC_ALL=C.UTF-8      v3.0 起脚本自动修正 C/POSIX locale, 一般无需手动设
#
# 依赖安装策略 (v3.4 起: 本地包优先、全程纯本地; 网络仅作显式兜底):
#   1) dnf/yum 纯本地事务 (--disablerepo='*') 安装 rpms/ 全部包, 不探测网络、不刷元数据
#      (不含 stress-ng 0.15 RPM, 自动解析依赖顺序)
#   2) 失败回退 rpm 逐个安装, 多轮循环处理依赖顺序
#   3) edac 链单独按 sysfsutils -> libedac -> edac-util -> edac-utils 顺序强装
#      (EPEL8 自 0.18-18 起拆分, 缺 libedac 会报 "libedac.so.1 is needed by")
#   4) stress-ng 优先源码编译 src/stress-ng-0.21.04.tar.gz (make -jN, 失败单核重试);
#      仅当源码包缺失或编译失败时才回退 rpms/stress-ng-0.15.00-1.el8.x86_64.rpm
#   5) 网络仅当显式 --online / ALLOW_ONLINE=1 且本地没装全时才作为兜底尝试
#
# v3.4: rpms/ 补齐 stress-ng 0.21.04 "完整功能构建" 全部依赖:
#       gcc-c++ + eigen3-devel; Judy/libaio/lksctp/mpfr/gmp/zlib/xz/xxhash/libmd/
#       libacl/libcap/keyutils/kmod/libnl3/libbsd/libjpeg-turbo/libgbm/libglvnd/
#       libX11/libxcb 等全部 -devel 头文件与链接库; 并补齐 gcc 8.5.0-31/glibc
#       2.28-251.el8_10.55.1/gcc-c++/libstdc++-devel 等工具链配套版本, 以及
#       edac-ctl/pkgconf-pkg-config/perl-interpreter/info 等安装期闭环依赖。
#       离线包共 162 个 RPM, 互相依赖闭环, 安装不再需要联网。
#
# 适用: RHEL 8.x / Rocky 8.x (x86_64); 非 root 自动 sudo 提权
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
SRC_DIR="${SRC_DIR:-${SCRIPT_DIR}/src}"
LOG_DIR="${LOG_DIR:-/var/log/stress_test}"
PKG_LOG="${LOG_DIR}/install_deps.log"
BUILD_LOG="${LOG_DIR}/build_stress_ng.log"
STRESS_NG_SRC="${STRESS_NG_SRC:-${SRC_DIR}/stress-ng-0.21.04.tar.gz}"
STRESS_NG_RPM_NAME="stress-ng-0.15.00-1.el8.x86_64.rpm"
mkdir -p "$LOG_DIR"

NET_PROBE_SEC="${NET_PROBE_SEC:-4}"
NET_PROBE_HOSTS="${NET_PROBE_HOSTS:-mirrors.aliyun.com mirrors.cloud.tencent.com mirrors.rockylinux.org}"
NET_PROBE_PORT="${NET_PROBE_PORT:-443}"
NET_TIMEOUT_SEC="${NET_TIMEOUT_SEC:-10}"
NET_RETRIES="${NET_RETRIES:-1}"
OFFLINE_ONLY="${OFFLINE_ONLY:-0}"
ALLOW_ONLINE="${ALLOW_ONLINE:-0}"   # 1 = 本地装完仍缺依赖时才联网兜底 (默认 0 纯本地)

EDAC_ONLY=0
CHECK_ONLY=0
ORIG_ARGS=()

#------------------------------- 函数区 ---------------------------------------
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# 自动提权: 直接 `bash install.sh` 即可, 非 root 时自动通过 sudo 重新执行自身
# 用法: need_root "$@"   (调用处传原始参数, 提权后原样带回)
need_root() {
    [ "$(id -u)" -eq 0 ] && return 0
    local self
    self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    if command -v sudo &>/dev/null; then
        log "$(m "[提示] 当前非 root, 自动通过 sudo 提权重新执行 (可能要求输入密码)..." "[INFO] Not root; re-running via sudo automatically (may prompt for password)...")"
        local -a envs=()
        local v
        for v in STRESS_LANG ALLOW_ONLINE OFFLINE_ONLY NET_PROBE_SEC NET_PROBE_HOSTS NET_PROBE_PORT \
                 NET_TIMEOUT_SEC NET_RETRIES MAKE_JOBS FORCE_SOURCE RPM_DIR SRC_DIR LOG_DIR STRESS_NG_SRC; do
            if [ -n "${!v:-}" ]; then envs+=("$v=${!v}"); fi
        done
        if [ "${#envs[@]}" -gt 0 ]; then
            exec sudo -- env "${envs[@]}" bash "$self" "$@"
        else
            exec sudo -- bash "$self" "$@"
        fi
    fi
    log "$(m "[错误] 需要 root 权限, 但系统没有 sudo; 请先切换到 root (su -) 再执行" "[ERROR] Root required but sudo is not available; switch to root (su -) and rerun")"
    exit 1
}

_to() {
    local secs="$1"; shift
    if command -v timeout &>/dev/null; then
        timeout -s KILL "$secs" "$@"
    else
        "$@"
    fi
}

# 连通性探测: 仅当显式允许在线兜底 (--online / ALLOW_ONLINE=1) 时才会探测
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

# 版本比较: version_ge a b -> a >= b (三段数字)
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

usage() {
    if [ "$_STRESS_ZH" = "1" ]; then
        cat <<EOF
用法: bash install.sh [选项]        (直接运行即可, 非 root 自动 sudo 提权)

选项:
  --edac-only    只安装 EDAC 工具链 (sysfsutils/libedac/edac-util/edac-utils)
  --check        只检查依赖状态, 不安装 (不需要 root)
  --online       本地包装完仍缺依赖时, 才允许联网兜底 (默认关闭: 全程纯本地)
  --offline      强制纯本地 (与默认行为一致, 保留兼容)
  -h, --help     显示本帮助

说明: 本地 rpms/ 优先纯本地安装, 不探测网络、不刷元数据;
      仅 --online / ALLOW_ONLINE=1 时网络才作为兜底。
      rpms/ 已含 stress-ng 0.21.04 完整构建依赖 (gcc-c++/eigen3 与全部 -devel 头文件库).
      stress-ng 优先源码编译 src/stress-ng-0.21.04.tar.gz;
      源码缺失或编译失败时回退 rpms/stress-ng-0.15.00-1.el8.x86_64.rpm。

环境变量:
  ALLOW_ONLINE=1      同 --online
  NET_PROBE_SEC=4     网络探测单主机连接超时 (秒, 仅 --online)
  NET_TIMEOUT_SEC=10  dnf/yum 单请求超时 (秒, 仅 --online)
  NET_RETRIES=1       dnf/yum 重试次数
  RPM_DIR=路径        覆盖 rpms/ 目录位置
  STRESS_NG_SRC=路径  覆盖源码包位置 (默认 ${STRESS_NG_SRC})
  MAKE_JOBS=N         源码编译并发数 (默认 nproc)
  FORCE_SOURCE=1      已装 >=0.21 仍强制重编译
  STRESS_LANG=auto    auto | zh | en (非 UTF-8 终端自动英文)

示例:
  bash install.sh                        # 全量本地安装 + 源码编译 stress-ng 0.21.04
  bash install.sh --check                # 先看缺什么 (不需 root)
  bash install.sh --edac-only            # 现场快速修复 edac-util 依赖
  bash install.sh --online               # 本地装完仍缺依赖时才联网兜底

日志: ${PKG_LOG} (编译日志: ${BUILD_LOG})
EOF
    else
        cat <<EOF
Usage: bash install.sh [options]    (run directly; auto-elevates via sudo when not root)

Options:
  --edac-only    Install only the EDAC toolchain (sysfsutils/libedac/edac-util/edac-utils)
  --check        Only check dependency status; do not install (no root needed)
  --online       Allow online fallback only if local packages left deps missing (default: off)
  --offline      Force local-only (same as default; kept for compatibility)
  -h, --help     Show this help

Note: local rpms/ are installed purely offline (no network probe, no metadata refresh).
      Network is used as fallback only with --online / ALLOW_ONLINE=1.
      rpms/ ships the full build deps for stress-ng 0.21.04 (gcc-c++/eigen3 + all -devel).
      stress-ng is built from src/stress-ng-0.21.04.tar.gz first;
      falls back to rpms/stress-ng-0.15.00-1.el8.x86_64.rpm if unavailable/failed.

Environment:
  ALLOW_ONLINE=1      same as --online
  NET_PROBE_SEC=4     per-host network probe timeout (s, only with --online)
  NET_TIMEOUT_SEC=10  dnf/yum single request timeout (s, only with --online)
  NET_RETRIES=1       dnf/yum retries
  RPM_DIR=PATH        override rpms/ location
  STRESS_NG_SRC=PATH  override source archive (default ${STRESS_NG_SRC})
  MAKE_JOBS=N         parallel make jobs (default nproc)
  FORCE_SOURCE=1      rebuild from source even if >=0.21 installed
  STRESS_LANG=auto    auto | zh | en (auto uses English on non-UTF-8 consoles)

Examples:
  bash install.sh                        # full local install + build stress-ng 0.21.04
  bash install.sh --check                # list what is missing (no root)
  bash install.sh --edac-only            # quick-fix edac-util deps on site
  bash install.sh --online               # online fallback only if local install left gaps

Log: ${PKG_LOG} (build log: ${BUILD_LOG})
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
    for cmd in gcc g++ make pkg-config perl stress-ng stress mpstat sensors ipmitool dmidecode; do
        if command -v "$cmd" &>/dev/null; then
            log "  [OK] ${cmd}"
        else
            log "$(m "  [ ] ${cmd} 缺失" "  [ ] ${cmd} missing")"
        fi
    done
    # 源码编译会直接覆盖 /usr/bin/stress-ng, 此时 rpm -q 仍显示 0.15.00,
    # 因此额外打印实际运行版本, 避免误判成"装成了 0.15"
    if command -v stress-ng &>/dev/null; then
        log "$(m "stress-ng 运行版本: $(stress-ng --version 2>/dev/null | head -1) (源码优先, 以本行版本为准)" "stress-ng runtime version: $(stress-ng --version 2>/dev/null | head -1) (source-first; this line is authoritative)")"
    fi
    log "$(m "stress-ng 源码包: ${STRESS_NG_SRC} $([ -f "$STRESS_NG_SRC" ] && echo '[就绪]' || echo '[缺失]')" "stress-ng source: ${STRESS_NG_SRC} $([ -f "$STRESS_NG_SRC" ] && echo '[ready]' || echo '[missing]')")"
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

# 源码编译安装 stress-ng 0.21.04 (v3.2 起默认且优先路径)
# 构建目录名刻意不用 stress-ng-* 前缀: 定位源码目录时会按该前缀匹配,
# 避免把起始空目录当成源码目录 (v2.3 及更早版本的 bug)
install_stress_ng_source() {
    local tgz="$1"
    local build_dir tmp_base="${TMPDIR:-/tmp}"
    build_dir=$(mktemp -d "${tmp_base%/}/sng-build.XXXXXX" 2>/dev/null) \
        || build_dir=$(mktemp -d "${LOG_DIR}/sng-build.XXXXXX" 2>/dev/null) \
        || { log "$(m "[WARN] 无法创建临时构建目录 (TMPDIR=${tmp_base}, LOG_DIR=${LOG_DIR})" "[WARN] Cannot create temporary build dir (TMPDIR=${tmp_base}, LOG_DIR=${LOG_DIR})")"; return 1; }

    local jobs="${MAKE_JOBS:-$(nproc 2>/dev/null || echo 1)}"
    case "$jobs" in
        ''|*[!0-9]*) jobs=$(nproc 2>/dev/null || echo 1) ;;
    esac
    [ "$jobs" -ge 1 ] 2>/dev/null || jobs=1

    log "$(m "==> 源码编译安装 stress-ng 0.21.04 (优先路径, 会覆盖旧版本)..." "==> Building stress-ng 0.21.04 from source (preferred path, overwrites older version)...")"
    log "$(m "    编译器  : $(gcc --version 2>/dev/null | head -1)" "    Compiler : $(gcc --version 2>/dev/null | head -1)")"
    log "$(m "    构建工具: $(make --version 2>/dev/null | head -1)" "    Make     : $(make --version 2>/dev/null | head -1)")"
    log "$(m "    并行编译: make -j${jobs}" "    Parallel : make -j${jobs}")"
    log "$(m "    构建日志: ${BUILD_LOG}" "    Build log: ${BUILD_LOG}")"
    log "$(m "    可选依赖: libaio/judy/sctp 等缺失仅禁用对应 stressor, 不影响 CPU/内存压测" "    Optional deps: missing libaio/judy/sctp only disables those stressors; CPU/memory tests unaffected")"

    tar -xzf "$tgz" -C "$build_dir" || { rm -rf "$build_dir"; return 1; }

    # 按"存在 Makefile"判定源码根目录, 不依赖顶层目录名
    local src_dir=""
    if [ -f "${build_dir}/Makefile" ]; then
        src_dir="$build_dir"
    else
        src_dir=$(find "$build_dir" -mindepth 1 -maxdepth 1 -type d -name 'stress-ng*' 2>/dev/null | head -1)
        if [ -z "$src_dir" ]; then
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

    # 1) 多核编译 (日志落盘)
    local rc=0
    if ! {
        echo "$(m "### $(date '+%F %T') make -j${jobs}  (源码: ${src_dir})" "### $(date '+%F %T') make -j${jobs}  (source: ${src_dir})")"
        ( cd "$src_dir" && make -j"${jobs}" )
    } >"$BUILD_LOG" 2>&1; then
        rc=1
    fi

    # 2) 多核失败 -> 单核重试 (排除并发 race / 编译期内存不足)
    if [ "$rc" -ne 0 ] && [ "$jobs" -gt 1 ]; then
        log "$(m "[WARN] make -j${jobs} 失败, 改用单核 make -j1 重试 ..." "[WARN] make -j${jobs} failed; retrying single-threaded make -j1 ...")"
        if ! {
            echo "$(m "### $(date '+%F %T') 单核重试: make clean && make -j1" "### $(date '+%F %T') single-thread retry: make clean && make -j1")"
            ( cd "$src_dir" && make clean && make -j1 )
        } >>"$BUILD_LOG" 2>&1; then
            rc=1
        else
            rc=0
        fi
    fi

    if [ "$rc" -ne 0 ] || [ ! -x "${src_dir}/stress-ng" ]; then
        log "$(m "[WARN] stress-ng 编译失败, 构建日志尾部:" "[WARN] stress-ng build failed; tail of build log:")"
        tail -n 25 "$BUILD_LOG" 2>/dev/null | sed 's/^/        | /'
        log "$(m "        完整日志: ${BUILD_LOG}" "        Full log: ${BUILD_LOG}")"
        log "$(m "        源码目录保留供排查: ${src_dir}" "        Source dir kept for inspection: ${src_dir}")"
        return 1
    fi

    # 直接安装编译产物 (单文件二进制)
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

# stress-ng 安装总入口: 优先源码 0.21.04, 失败才回退 rpms/ 里的 0.15.00
ensure_stress_ng() {
    local cur_ver
    if command -v stress-ng &>/dev/null; then
        cur_ver=$(stress-ng --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
        log "$(m "stress-ng 已安装: $(stress-ng --version 2>/dev/null | head -1)" "stress-ng installed: $(stress-ng --version 2>/dev/null | head -1)")"
        if [ -n "$cur_ver" ] && version_ge "$cur_ver" "0.21.00" && [ "${FORCE_SOURCE:-0}" != "1" ]; then
            return 0
        fi
        log "$(m "[提示] 当前版本 (${cur_ver:-未知}) 低于 0.21 或指定了 FORCE_SOURCE, 改用源码编译 0.21.04 ..." "[INFO] Current version (${cur_ver:-unknown}) below 0.21, or FORCE_SOURCE set; building 0.21.04 from source ...")"
    fi

    # 1) 优先源码编译
    if [ -f "$STRESS_NG_SRC" ]; then
        if ! command -v gcc &>/dev/null || ! command -v make &>/dev/null; then
            log "$(m "[提示] 编译工具链不完整, 尝试从离线包补齐 gcc/make ..." "[INFO] Toolchain incomplete; trying to install gcc/make from offline rpms ...")"
            local f
            for f in "${RPM_DIR}"/libgcc-*.rpm "${RPM_DIR}"/libgomp-*.rpm "${RPM_DIR}"/libatomic-*.rpm \
                     "${RPM_DIR}"/cpp-*.rpm "${RPM_DIR}"/gcc-*.rpm "${RPM_DIR}"/binutils-*.rpm \
                     "${RPM_DIR}"/glibc-devel-*.rpm "${RPM_DIR}"/glibc-headers-*.rpm \
                     "${RPM_DIR}"/kernel-headers-*.rpm "${RPM_DIR}"/libxcrypt-devel-*.rpm \
                     "${RPM_DIR}"/gmp-*.rpm "${RPM_DIR}"/mpfr-*.rpm "${RPM_DIR}"/libmpc-*.rpm \
                     "${RPM_DIR}"/isl-*.rpm "${RPM_DIR}"/make-*.rpm; do
                [ -f "$f" ] || continue
                install_one "$f" || true
            done
        fi
        if command -v gcc &>/dev/null && command -v make &>/dev/null; then
            if install_stress_ng_source "$STRESS_NG_SRC"; then
                return 0
            fi
            log "$(m "[WARN] 源码编译 0.21.04 失败, 回退离线 RPM 0.15.00 ..." "[WARN] Source build 0.21.04 failed; falling back to offline RPM 0.15.00 ...")"
        else
            log "$(m "[WARN] gcc/make 仍不可用, 无法源码编译 0.21.04, 回退离线 RPM 0.15.00" "[WARN] gcc/make still unavailable; cannot build 0.21.04 from source; falling back to offline RPM 0.15.00")"
            log "$(m "       手工编译: tar -xzf src/stress-ng-0.21.04.tar.gz && cd stress-ng-0.21.04 && make -j\$(nproc) && install -m 755 stress-ng /usr/bin/" "       Manual build: tar -xzf src/stress-ng-0.21.04.tar.gz && cd stress-ng-0.21.04 && make -j\\$(nproc) && install -m 755 stress-ng /usr/bin/")"
        fi
    else
        log "$(m "[提示] 未找到源码包 ${STRESS_NG_SRC}, 回退离线 RPM ..." "[INFO] Source archive ${STRESS_NG_SRC} not found; falling back to offline RPM ...")"
    fi

    # 2) 回退: 离线 RPM 0.15.00
    local rpm_f="${RPM_DIR}/${STRESS_NG_RPM_NAME}"
    if [ -f "$rpm_f" ]; then
        install_one "$rpm_f" && return 0
    fi
    log "$(m "[警告] stress-ng 未安装成功 (源码包与离线 RPM 均不可用/失败)" "[WARN] stress-ng installation failed (source archive and offline RPM unavailable/failed)")"
    return 1
}

# 全量离线安装
install_all_offline() {
    if [ ! -d "$RPM_DIR" ]; then
        log "$(m "[错误] 未找到 rpms/ 目录: ${RPM_DIR}" "[ERROR] rpms/ directory not found: ${RPM_DIR}")"
        return 1
    fi
    local -a rpms=() f
    for f in "${RPM_DIR}"/*.rpm; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in
            # stress-ng 0.15 RPM 仅作源码编译失败时的兜底, 不参与批量事务,
            # 避免先装 0.15 再被 0.21.04 覆盖造成 rpm 库与实际二进制版本不一致
            "${STRESS_NG_RPM_NAME}") continue ;;
            # v3.4: 不再拆分 dev 头文件包; glibc-devel/glibc-headers 配套的
            # glibc/glibc-common/glibc-minimal-langpack 同版本已在包内,
            # 一起交给 dnf 事务/多轮 rpm 解析即可
            *) rpms+=("$f") ;;
        esac
    done
    [ "${#rpms[@]}" -gt 0 ] || { log "$(m "[错误] rpms/ 内无 RPM 文件" "[ERROR] No RPM files in rpms/")"; return 1; }
    log "$(m "==> 检测到离线 RPM ${#rpms[@]} 个 (含 stress-ng 完整构建依赖)" "==> Offline RPMs found: ${#rpms[@]} (incl. full stress-ng build deps)")"

    local failed=0
    local -a all_pkgs=("${rpms[@]}")

    # 1) dnf/yum 批量事务: 纯本地优先 (--disablerepo='*' 不刷元数据、不访问网络)
    #    只有显式 --online / ALLOW_ONLINE=1 且本地装完仍有缺口时才联网兜底
    if command -v dnf &>/dev/null; then
        if _dnf install -y --disablerepo='*' "${all_pkgs[@]}" >"${PKG_LOG}" 2>&1; then
            log "$(m "本地依赖安装完成 (dnf 纯本地)" "Local dependency install done (dnf, local only)")"
        elif [ "${ALLOW_ONLINE}" = "1" ] && net_available && _dnf install -y "${all_pkgs[@]}" >>"${PKG_LOG}" 2>&1; then
            log "$(m "本地安装仍有缺口, 在线兜底完成 (dnf 联网补依赖)" "Local install left gaps; online fallback done (dnf with repos)")"
        else
            log "$(m "[警告] dnf 批量安装未完全成功, 回退 rpm 逐个安装" "[WARN] dnf batch install incomplete; falling back to rpm one-by-one")"
            failed=1
        fi
    elif command -v yum &>/dev/null; then
        if _yum install -y --disablerepo='*' "${all_pkgs[@]}" >"${PKG_LOG}" 2>&1; then
            log "$(m "本地依赖安装完成 (yum 纯本地)" "Local dependency install done (yum, local only)")"
        elif [ "${ALLOW_ONLINE}" = "1" ] && net_available && _yum install -y "${all_pkgs[@]}" >>"${PKG_LOG}" 2>&1; then
            log "$(m "本地安装仍有缺口, 在线兜底完成 (yum 联网补依赖)" "Local install left gaps; online fallback done (yum with repos)")"
        else
            log "$(m "[警告] yum 批量安装未完全成功, 回退 rpm 逐个安装" "[WARN] yum batch install incomplete; falling back to rpm one-by-one")"
            failed=1
        fi
    else
        log "$(m "[警告] 系统无 dnf/yum, 直接回退 rpm 逐个安装" "[WARN] No dnf/yum; falling back to rpm one-by-one")"
        failed=1
    fi
    if [ "$failed" -eq 1 ] && [ "${ALLOW_ONLINE}" != "1" ]; then
        log "$(m "[提示] 当前为纯本地模式 (默认不联网), 继续用本地 rpm 回退; 如需联网兜底请加 --online" "[INFO] Local-only mode (no network by default); retrying with local rpms; add --online for network fallback")"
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

    # 4) stress-ng 源码优先 (v3.2): 0.21.04 源码编译, 失败才回退 0.15.00 RPM
    echo ""
    ensure_stress_ng || failed=1

    return "$failed"
}

# 全量状态汇总
summary() {
    echo ""
    log "$(m "========== 安装后状态 ==========" "========== Status after install ==========")"
    do_check
}

#------------------------------- 参数解析 -------------------------------------
ORIG_ARGS=("$@")
while [ $# -gt 0 ]; do
    case "$1" in
        --edac-only) EDAC_ONLY=1 ;;
        --check)     CHECK_ONLY=1 ;;
        --offline)   OFFLINE_ONLY=1 ;;
        --online)    ALLOW_ONLINE=1 ;;
        -h|--help)   usage; exit 0 ;;
        *) log "$(m "[警告] 忽略未知参数: $1" "[WARN] Ignoring unknown option: $1")" ;;
    esac
    shift
done

#------------------------------- 主流程 ---------------------------------------
# --check 只读检查, 不需要 root (也不提权)
if [ "$CHECK_ONLY" -eq 1 ]; then
    do_check
    exit 0
fi

# 非 root 自动 sudo 提权 (原参数原样带回), 无需手写 sudo bash install.sh
need_root "${ORIG_ARGS[@]}"

echo "=========================================================="
echo "$(m "  stress-test 依赖一键安装 (v3.4)" "  stress-test dependency installer (v3.4)")"
echo "$(m "  本地包优先纯本地安装, 不访问网络 (联网兜底需显式 --online)" "  Local packages first, no network access (add --online for network fallback)")"
echo "$(m "  rpms/ 含 stress-ng 0.21.04 完整构建依赖 (gcc-c++/eigen3/全部 -devel)" "  rpms/ includes full build deps for stress-ng 0.21.04 (gcc-c++/eigen3/all -devel)")"
echo "$(m "  stress-ng 优先源码编译 0.21.04 (失败回退 RPM 0.15.00)" "  stress-ng: build 0.21.04 from source first (fallback: RPM 0.15.00)")"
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
