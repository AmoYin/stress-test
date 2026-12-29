# 系统满负载压测工具链（脚本 + 离线软件包 融合版）

> 适用：任意 x86_64 服务器 / RHEL 8.x / Rocky Linux 8.x / AlmaLinux 8
> 打包日期：2026-09-04　|　最近更新：2026-12-29（v3.4：rpms/ 补齐 stress-ng 0.21.04 完整功能构建依赖，162 个 RPM 离线闭环）

---

## 一、目录结构

```
stress_test_full/
├── run_all.sh              # 一键主控：装依赖 → 环境检查 → 压测+监控 → 出报告
├── install.sh              # 独立一键安装：只装依赖（含 EDAC 工具链），不跑压测 (v3.0 新增)
├── stress_test.sh          # 压测核心（stress-ng 优先，自动回退 GNU stress）
├── monitor.sh              # 监控（每 10s 采集 CPU/内存/温度/功耗/ECC 计数 → CSV）
├── generate_report.py      # 报告生成（纯标准库，输出 HTML 图表报告）
├── rpms/                   # 162 个离线 RPM（stress-ng 0.21.04 完整构建依赖 + 压测/监控/EDAC，内网闭环；stress-ng 0.15 仅作兜底）
├── src/
│   └── stress-ng-0.21.04.tar.gz   # 源码包（默认版本，安装时自动编译）
└── SHA256SUMS.txt          # 全部文件 SHA-256 校验清单
```

---

## 二、快速开始

```bash
tar xzf stress_test_full.tar.gz      # 解包后得到 stress_test_full/ 目录
cd stress_test_full
bash run_all.sh               # 直接运行即可, 非 root 自动 sudo 提权
                              # 回车默认 24h，也可输入 12h / 30m / 2d 或秒数
```

> **v3.3 起无需手写 `sudo`**：`bash run_all.sh` / `bash install.sh` 直接跑，
> 检测到当前非 root 时会自动 `sudo` 重新执行自身（原参数与常用环境变量一并带过去，可能提示输入密码）；
> 系统没有 `sudo` 时才提示先切 root。`--check`、`-h` 不需要 root、也不会提权。
>
> 若拿到的是**旧版扁平包**（解包后脚本直接铺在当前目录，没有 `stress_test_full/`），
> 不要 `cd stress_test_full`，直接 `bash run_all.sh` 即可 ——
> 脚本用自身所在路径定位 `rpms/` 与 `src/`，与解包位置无关。

`run_all.sh` 与 `install.sh` 启动时**自动先安装依赖**，stress-ng 安装策略一致（v3.2 起两个脚本统一）：

1. **stress-ng 源码优先编译 0.21.04**：同目录存在 `src/stress-ng-0.21.04.tar.gz` → 用 `make -j$(nproc)` 多核编译安装；gcc/make 缺失时脚本先自动补装工具链（离线包优先），多核失败自动降级单核重试
2. **离线 RPM 兜底**：源码编译确实失败 → 回退 `rpms/` 里的 `stress-ng-0.15.00` RPM（其余依赖包仍离线安装）
3. **GNU stress 兜底**：再不行用 `stress` 1.0.4 作为压测引擎
4. **在线兜底（默认关闭）**：仅显式 `--online` / `ALLOW_ONLINE=1` 且本地包装完仍缺依赖时才联网（RHEL 8 会先装 EPEL）

> **v3.4 起 `rpms/` 已是「完整功能构建」依赖集**（162 个 RPM）：除 gcc/gcc-c++/make/binutils 工具链外，
> 还带齐 stress-ng `make` 全部可选库里能装的头文件与链接库（`-devel` 包）：`Judy-devel`、`libaio-devel`、
> `lksctp-tools-devel`、`eigen3-devel`、`mpfr-devel`、`gmp-devel`、`zlib-devel`、`xz-devel`、`xxhash-devel`、
> `libmd-devel`、`libacl-devel`、`libcap-devel`、`keyutils-libs-devel`、`kmod-devel`、`libnl3-devel`、
> `libbsd-devel`、`libjpeg-turbo-devel`、`libgbm-devel`、`libglvnd-devel`、`libglvnd-core-devel`、
> `libX11-devel`、`libXau-devel`、`libxcb-devel`、`xorg-x11-proto-devel`。源码编译不再被静默裁剪功能，
> 详见「八、源码编译」。

> **v3.3 起默认纯本地，不再"先联网再卡住"**：本地 `rpms/` 存在时，dnf/yum 一律带
> `--disablerepo='*'` 纯本地事务安装（不探测网络、不刷元数据、不访问任何在线源），失败则多轮 rpm 逐个装；
> 网络只在显式 `--online`（或 `ALLOW_ONLINE=1`）时才作为兜底，且本地包装完仍缺依赖才触发。
>
> ```bash
> bash run_all.sh 24 -d --online        # 本地优先, 仍缺依赖才联网
> ALLOW_ONLINE=1 bash run_all.sh 24 -d  # 同上 (环境变量方式)
> ```

### 独立一键安装（v3.0 新增；v3.2 起 stress-ng 源码优先；v3.3 起免 sudo + 纯本地优先）

若只需装依赖、不跑压测（例如现场先把 EDAC 工具链装好，用 `edac-util` 核对 CE/UE 基线），
用独立的 `install.sh`：

```bash
bash install.sh                       # 全量本地安装 + 源码编译 stress-ng 0.21.04 (自动 sudo 提权)
bash install.sh --check               # 先看各依赖状态, 不安装 (不需要 root)
bash install.sh --edac-only           # 只装 EDAC 工具链 (现场快速修复 edac-util 依赖)
bash install.sh --online              # 本地装完仍缺依赖时, 才允许联网兜底 (默认关闭)
```

> **v3.3 变更**：`install.sh` 与 `run_all.sh` 一样默认纯本地（`dnf --disablerepo='*'` 优先），
> 仅 `--online` / `ALLOW_ONLINE=1` 且本地装完仍缺包时才联网兜底；非 root 直接运行会自动 `sudo` 提权，
> `--check` 只读且不提权。

> **v3.2 变更**：此前 `install.sh` 批量安装 rpms/ 时会直接装上 `stress-ng-0.15.00`；
> 现将该 RPM 从批量事务中排除，改为**优先源码编译 `src/stress-ng-0.21.04.tar.gz`**，
> 仅源码包缺失或编译失败时才回退 `stress-ng-0.15.00-1.el8.x86_64.rpm`。
> 源码编译日志：`/var/log/stress_test/build_stress_ng.log`；可用 `STRESS_NG_SRC`、`MAKE_JOBS`、`FORCE_SOURCE=1` 控制。
> 因源码编译直接覆盖 `/usr/bin/stress-ng`，`rpm -q stress-ng` 仍可能显示 0.15.00，
> 判断实际版本请用 `stress-ng --version`（`install.sh --check` 也会打印运行版本）。

> **EDAC 工具链依赖链**（EPEL8 自 0.18-18 起拆分，顺序不能乱）：
> `sysfsutils`(提供 `libsysfs.so.2`) → `libedac`(提供 `libedac.so.1`) → `edac-util`(命令行) → `edac-utils`(元包)。
> 缺 `libedac` 会报 `libedac.so.1()(64bit) is needed by`（v2.8 曾漏带，v2.9 补齐）。
> `install.sh --edac-only` 严格按此顺序强装并自动跑 `edac-util -s` 验证。

### 中文提示乱码：自动英文降级（v3.1）

**v3.0 的做法（只改 locale）实测无效**：`echo` 输出的是脚本里的 UTF-8 字节，
能否正常显示取决于**终端/控制台如何解码**，改服务器端 `LANG` 改变不了它。
现场本地 Linux 控制台（`TERM=linux`，默认字体无 CJK 字形）或 GBK 编码的 SSH 客户端
照样把中文显示成乱码。

v3.1 起改为「**终端不能显示中文 → 自动切换英文（纯 ASCII）**」：

- `run_all.sh`、`install.sh`、`stress_test.sh` 开头检测：`TERM=linux/dumb` 或当前
  `locale charmap` 非 UTF-8 → `_STRESS_ZH=0`，所有提示走英文文案；否则中文。
- 可用 `STRESS_LANG=auto|zh|en` 强制指定语言（`auto` 为默认）。
- 仍保留 v3.0 的 locale 自愈（只对依赖 locale 的外部命令如 ipmitool/dnf 有作用）。

```bash
STRESS_LANG=en bash run_all.sh 24    # 强制英文（任何终端绝无乱码）
STRESS_LANG=zh bash run_all.sh       # 强制中文（终端须为 UTF-8 且含中文字体）
# 本地 console 直接运行：自动判定 -> 英文
```

> 只影响脚本向终端/日志输出的提示文案，不改监控 CSV、HTML 报告（二者本就是 UTF-8）。
> `monitor.sh` 的日志写入独立文件，不直接显示在终端，未做双语改造。

---

## 三、依赖包清单（rpms/ 内 162 个，v3.4 完整功能构建）

> 162 个 RPM 来自 Rocky Linux 8.10（BaseOS / AppStream / PowerTools）+ EPEL8，全部为 x86_64/noarch，
> 已按 RPM 元数据做过完整依赖闭包，包内除系统基础包（bash/coreutils/systemd/pam/dbus/expat/libselinux 等
> 目标机自带）外**无未满足依赖**。分组：编译工具链 25 + stress-ng 完整构建依赖 64 + 压测引擎与监控 8
> + EDAC 7 + 安装期闭环 58。

### 3.1 编译工具链（25 个；gcc 8.5.0-31 / glibc 2.28-251.el8_10.55.1 配套版本）

| 包 | 作用 |
|---|---|
| `gcc-8.5.0-31` + `gcc-c++-8.5.0-31` + `cpp-8.5.0-31` | C/C++ 编译器 + 预处理器 |
| `libstdc++-8.5.0-31` + `libstdc++-devel-8.5.0-31` | C++ 运行库 + 头文件（gcc-c++ 需要） |
| `libgcc-8.5.0-31` + `libgomp-8.5.0-31` + `libatomic-8.5.0-31` | gcc 运行库 / OpenMP / 原子操作 |
| `binutils-2.30` | 汇编器 / 链接器 |
| `make-4.2.1` | 构建工具 |
| `glibc-devel` + `glibc-headers` | C 头文件 + 链接脚本（编译必需） |
| `glibc-2.28-251.el8_10.55.1` + `glibc-common` + `glibc-minimal-langpack` | 与 devel 头文件**精确同版本**的 glibc 主包（v3.4 起随包提供，离线升级到一致版本，不再 `--nodeps` 硬装） |
| `kernel-headers` | 内核头文件（编译必需，与 glibc .55.1 配套） |
| `libxcrypt` + `libxcrypt-devel` | 口令加密库 + 开发头（glibc-devel 依赖，同版本配套） |
| `gmp` + `gmp-devel` + `gmp-c++` + `mpfr` + `mpfr-devel` + `libmpc` + `isl` | gcc 编译数学库及其开发头 |

> v3.4 起把工具链整体对齐到仓库最新配套版本（gcc 8.5.0-31 / glibc 2.28-251.el8_10.55.1 /
> kernel-headers 4.18.0-553.201.1 / sysstat 11.7.3-13），`glibc-devel` 的 `glibc = 2.28-251.el8_10.55.1`
> 等精确依赖在离线包内即可满足。

### 3.2 stress-ng 0.21.04 完整功能构建依赖（64 个：`-devel` 头文件/链接库 + 对应运行库）

| 能力 | 包（`-devel` 为编译所需头文件/`.so` 链接） |
|---|---|
| 稀疏矩阵 / 排序 | `Judy` + `Judy-devel`（提供 `libJudy.so.1`、`Judy.h`） |
| 异步 IO | `libaio` + `libaio-devel` |
| SCTP | `lksctp-tools` + `lksctp-tools-devel` |
| C++ stressor | `gcc-c++` + `eigen3-devel`（`Eigen/Core`） |
| 数学（factor/prime） | `mpfr` + `mpfr-devel`、`gmp` + `gmp-devel` |
| 压缩 / 哈希 | `zlib` + `zlib-devel`、`xz-libs` + `xz-devel` + `xz`、`xxhash-libs` + `xxhash-devel` |
| 校验 / digests | `libmd` + `libmd-devel` |
| ACL / 属主 | `libacl` + `libacl-devel`、`libattr` + `libattr-devel` |
| capability | `libcap` + `libcap-devel` |
| keyctl | `keyutils-libs` + `keyutils-libs-devel` |
| 内核模块 | `kmod` + `kmod-libs` + `kmod-devel` |
| netlink | `libnl3` + `libnl3-cli` + `libnl3-devel` |
| BSD 排序 / 字符串 | `libbsd` + `libbsd-devel` + `libffi` |
| JPEG | `libjpeg-turbo` + `libjpeg-turbo-devel` |
| GPU / EGL / GLES | `mesa-libgbm` + `mesa-libgbm-devel` + `mesa-libGL` + `mesa-libEGL` + `mesa-libglapi`、`libglvnd` + `libglvnd-{egl,gles,glx,opengl}` + `libglvnd-devel` + `libglvnd-core-devel`、`libdrm` + `libpciaccess` + `libwayland-client` + `libwayland-server` + `libxshmfence` |
| X11 / xcb | `libX11` + `libX11-common` + `libX11-devel` + `libX11-xcb` + `libXau` + `libXau-devel` + `libxcb` + `libxcb-devel` + `xorg-x11-proto-devel` + `libXext` + `libXfixes` + `libXxf86vm` |

> 编译前会以 `pkg-config`/头文件探测决定启用的 stressor；`sys/capability.h`（`glibc` 系带）、
> `sys/xattr.h`（`glibc-headers` 带）、`linux/seccomp.h`（`kernel-headers` 带）因此也已就绪。
> `libapparmor-devel`、`libipsec-mb` 为 RHEL 8 仓库不提供，属预期不启用项。

### 3.3 压测引擎与监控（8 个）

| 包 | 作用 | 是否必需 |
|---|---|---|
| `stress-ng-0.15.00` | 压测引擎（离线 RPM 兜底；默认用源码编译 0.21.04） | 二选一 |
| `stress-1.0.4` | 压测引擎（最终回退） | 二选一 |
| `judy-fk` | 提供 `libjudyfk.so.1`（其自身 requires `libJudy.so.1`；**不提供** `libJudy.so.1`） | 必需 |
| `sysstat` | mpstat/sar 监控 | 可选 |
| `lm_sensors` + `lm_sensors-libs` | 温度监控 | 可选 |
| `ipmitool` | 功耗/温度（BMC） | 可选 |
| `dmidecode` | 序列号读取 / lm_sensors 依赖 | 可选 |

### 3.4 EDAC 工具链（7 个）

| 包 | 作用 |
|---|---|
| `edac-utils` + `edac-util` + `edac-ctl` + `libedac` + `sysfsutils` + `libsysfs` + `hwdata` | `edac-util -s/-v` 快速核对 EDAC CE/UE（与 monitor.sh 的 sysfs 直读交叉验证） |

> edac-util 依赖链（EPEL8 0.18 起拆分）：`sysfsutils`（提供 `libsysfs.so.2`）→ `libedac`（提供 `libedac.so.1`）→ `edac-util`（命令行）→ `edac-utils`（元包，要求 `edac-ctl`）。**v2.8 曾漏带 `libedac`，导致 `rpm -ivh` 报 `libedac.so.1()(64bit) is needed by`；v2.9 已补齐。v3.4 补 `edac-ctl`（及 `hwdata`/`kmod`/perl 依赖），`edac-utils` 的依赖终于闭环、无需 `--nodeps`。**
>
> edac-util 用法（v2.8 起随离线包提供，来源 EPEL8 0.18-27）：
>
> ```bash
> edac-util -s          # 无输出 + 退出码 0 = EDAC 就绪且无错误; "No memory controller data found" = 驱动未加载
> edac-util -v          # 逐 mc/dimm 列出 ce/ue 计数, 与报告的 ECC 错误定位卡相互印证
> ```

### 3.5 安装期闭环依赖（58 个：RPM scriptlet / Requires 所需，最小化系统常缺）

| 组件 | 包 | 备注 |
|---|---|---|
| `pkg-config` | `pkgconf` + `pkgconf-pkg-config` + `pkgconf-m4` + `libpkgconf` | `libxcrypt-devel` 及全部 `-devel` 包需要 `/usr/bin/pkg-config` |
| `info` | `info` + `readline` + `ncurses` | `gcc`/`binutils`/`make`/`glibc-devel` 等 scriptlet 需要 `/sbin/install-info` |
| `perl` | `perl-interpreter` + `perl-libs` + `perl-macros` + 30 余个 `perl-*` | `lm_sensors` scriptlet、`edac-ctl` 需要；随依赖闭包带入 |
| `openssl` | `openssl` + `openssl-libs` + `crypto-policies` + `ca-certificates` + `p11-kit*` + `libtasn1` | `ipmitool` 需要 `libcrypto.so.1.1` |
| 其它 | `gdbm-libs`、`groff-base`、`findutils` | perl / perldoc / sysstat 依赖 |

> `generate_report.py` 纯标准库，无三方依赖；`top/free/nproc/awk` 系统自带。
> 系统基础包（bash/coreutils/systemd/pam/dbus/expat/libselinux/glibc 的 soname 等）假定目标机自带，**不打包**。

---

## 四、压测时长与后台运行

时长统一按**小时**输入，范围 **0.1 ~ 48 小时**（支持小数，如 `0.5` = 30 分钟）。

| 方式 | 命令 | 行为 |
|---|---|---|
| 交互输入 | `bash run_all.sh` | 提示输入时长（回车默认 24），需键入 `y` 确认 |
| 指定时长 | `bash run_all.sh 24` | 直接开始 24 小时，**跳过确认**（视为显式意图） |
| 后台守护 | `bash run_all.sh 24 -d` | 脱离 SSH 会话后台运行，**断开终端不中断**（推荐） |

### 后台守护模式（`-d` / `--daemon`）

以 `setsid` + `nohup` 重启自身并脱离当前终端会话，父进程立即返回，
SSH 断开、网络闪断均不影响压测继续。

```bash
bash run_all.sh 24 -d        # 后台跑 24 小时，立即回到命令提示符
```

常用命令：

```bash
tail -f /var/log/stress_test/run_all_daemon.log    # 实时查看进度
cat /var/log/stress_test/run_all.pid               # 查看守护进程 PID
kill $(cat /var/log/stress_test/run_all.pid)       # 停止压测
# 强制清理
pkill -f run_all.sh; pkill -f monitor.sh; pkill -f stress-ng
```

> 说明：带时长参数时视为显式意图，不再二次确认；非交互环境（无终端）同样跳过确认。
> 因此 `nohup` / 定时任务 / 自动化调用都不会因「默认 n 取消」而空跑退出。

---

## 五、内存配额策略（防止 vm worker 提前退出）

### 现象（v2.0 及更早版本）

```
stress-ng: fail:  [86833] vm: calloc failed on vm_swap
stress-ng: error: [98379] vm: gave up trying to mmap, no available memory
stress-ng: warn:  [86826] vm: WARNING: finished prematurely after just 9321.15s (2 hours, 35 mins, 21.15 secs)
```

### 根因

内存配额取 `MemAvailable - 4GB`，在空闲机器上 `MemAvailable ≈ MemTotal`，即占用物理内存 **99.8%**。
由此触发 `global OOM`：

```
Out of memory: Killed process 86838 (stress-ng-vm) anon-rss:259081616kB, oom_score_adj:1000
```

关键在 `oom_score_adj`：stress-ng 给 **vm worker 设 +1000**、cpu worker 设 **−1000**，
内存一旦触顶，OOM Killer 必然优先杀 vm worker；vm worker 死亡后 stress-ng 判定不可恢复，
整个 24h 计划随之作废。实测单个 vm worker `anon-rss` = 247 GiB，与
`(MemAvailable-4GB) ÷ 8 workers = 248.9 GiB` 完全吻合，佐证上述推算。

### 当前策略（v2.2）

| 项 | v2.0（旧） | v2.2（新） |
|---|---|---|
| 配额基准 | `MemAvailable`（空闲时≈MemTotal） | **一律 `MemTotal`** |
| 内存配额 | `MemAvailable - 4GB`（≈99.8%） | `min(MemTotal × 90%, MemAvailable - 8GB)` |
| 单 worker 分配上限 | 256 GB | 128 GB（单次 mmap 更小，成功率更高） |
| OOM 规避 | 无 | 自动追加 `--oom-avoid`（版本支持时） |
| OOM 预算核算 | 无 | 启动时按 `配额 × 1.09` 估算峰值并预警 |
| 提前退出 | 直接终止，24h 计划作废 | 自动降配 5% 重启，直至跑满计划时长 |

**为什么默认 90% 而不是 95%：** 实测单 vm worker 的 `anon-rss` 比理论配额高约 **9%**（额外 `calloc`、页表、`vm_swap` 开销）。以 2003 GiB 机器为例：

| VM_MEM_PCT | 配额 | 峰值估算（×1.09） | 是否安全 |
|---|---|---|---|
| 99.8（旧） | 1999 GB | 2179 GB | ❌ global OOM，vm worker 被 kill |
| 95 | 1903 GB | 2075 GB | ⚠️ 需吃掉全部 128 GB swap 才不 OOM |
| **90（默认）** | **1803 GB** | **1965 GB** | ✅ 留在物理内存内，余 38 GB + swap 兜底 |
| 85（保守） | 1703 GB | 1855 GB | ✅ 余 148 GB，内存硬件可疑时推荐 |

> 不建议依赖 swap 兜底：换页抖动会显著拖慢 `--vm-method` 的访问速率，使"满载"失真。
> 纯内存稳定性压测建议压测前 `swapoff -a` 并配合 `VM_MEM_PCT=85`。

自愈流程：某轮未跑满即退出 → 清理残留进程 → 内存配额 −5% → 10 秒后重启下一轮，
配额降至 70% 下限仍失败则停止并报错（提示检查内存硬件 / EDAC）。

### 可调环境变量

```bash
VM_MEM_PCT=90         # 占用物理内存比例上限 (%)，默认 90，建议范围 85~90
RESERVE_GB=8          # 至少保留给系统的内存 (GB)，默认 8
VM_WORKER_MAX_GB=128  # 单个 vm worker 最大分配量 (GB)，默认 128
VM_MEM_PCT_MIN=70     # 自愈降配下限 (%)，默认 70
VM_MEM_PCT_STEP=5     # 每轮自愈降配步长 (%)，默认 5
AUTO_RETRY=1          # 提前退出是否自动降配重启 (1/0)，默认 1
VM_METHOD=            # 指定 stress-ng --vm-method，留空为默认 all

# 示例：内存硬件可疑、需要更保守的场合
VM_MEM_PCT=85 AUTO_RETRY=1 bash run_all.sh 24 -d
```

---

## 六、产物位置

| 产物 | 路径 |
|---|---|
| 监控 CSV / 压测日志 | `/var/log/stress_test/` |
| 守护模式运行日志 | `/var/log/stress_test/run_all_daemon.log` |
| 守护进程 PID 文件 | `/var/log/stress_test/run_all.pid` |
| HTML 报告 | `report/stress_report_<时间戳>.html` |

### 单独/补生成报告

CSV 内嵌了 CPU 型号、SN、OS、计划时长等元数据，因此**脱离服务器也能重新出报告**，
不会显示 "未知 CPU / N/A"：

```bash
python3 generate_report.py /var/log/stress_test/monitor_20260915_150556.csv report.html \
    --duration 86400      # 计划压测秒数（缺省时读 CSV 元数据 plan_duration_hours）
    --rc 1                # 压测退出码（0=正常跑满；非 0 标记"压测异常退出"）
    --note "备注结论，支持 \n 换行"   # 可选，渲染为报告顶部的"备注/结论"卡片
    --stress-log stress_20260915_150556.log   # 可选，抽取 bogo ops / passed / failed 进报告
    --base-freq 2450      # 可选，离线生成报告时指定基础频率(MHz)，用于降频判定
```

报告端统计口径（v2.6 起）：默认**剔除首尾空载过渡样本**后计算 min/avg/max 与判定
（压测启动前的空闲点、结束后的降温点）。采样点稀疏时（见 9.6）这两个点足以把
平均值拉低 5~10 个百分点，把一次满载通过的压测误判成 "未达标"；图表仍画完整窗口，
`--no-steady` 可恢复旧行为（不剔除）。被压测机上没装 python3 时，把 CSV 拷回
办公机执行即可 —— 纯标准库，无第三方依赖。

---

## 七、完整性校验

```bash
cd stress_test_full
sha256sum -c SHA256SUMS.txt   # 全部 OK 即文件完整
```

---

## 八、默认且优先：源码编译 stress-ng 0.21.04

`run_all.sh` 与 `install.sh` 的 stress-ng 安装优先级一致（源码优先，逐级回退；v3.2 起 `install.sh` 也纳入该策略）：

| 优先级 | 路径 | 触发条件 |
|---|---|---|
| 1 | **源码编译 0.21.04**（`make -j$(nproc)`） | 存在 `src/stress-ng-0.21.04.tar.gz`；gcc/make 缺失时脚本会先自动补装工具链 |
| 2 | 离线 RPM `stress-ng-0.15.00` | 源码编译失败，或工具链确实装不上 |
| 3 | GNU `stress` 1.0.4 | 上述都不可用 |
| 4 | 在线源 / EPEL | 有外网时兜底 |

> 0.21.04 无 EL8 官方 rpm，只能源码编译，因此**源码路径即默认路径**；已装版本 ≥ 0.21 时跳过编译。

### 编译细节

- **多核加速**：`make -j$(nproc)`（256 核机器上约 1–2 分钟内完成）
- **并发度可调**：`MAKE_JOBS=4 bash run_all.sh 24 -d` 或 `MAKE_JOBS=4 bash install.sh`（小内存机器避免编译期 OOM）
- **强制重编译**：`FORCE_SOURCE=1 bash run_all.sh 24 -d` 或 `FORCE_SOURCE=1 bash install.sh`（已装 ≥0.21 也重新编译）
- **失败自动降级**：`make -j$(nproc)` 失败 → 自动 `make clean && make -j1` 单核重试（排除并发 race / 编译期内存不足）
- **日志落盘**：`/var/log/stress_test/build_stress_ng.log`；失败时终端打印尾部 25 行报错，源码目录保留供排查
- **源码目录定位（v2.5 修复）**：解压到临时目录后按「含 `Makefile` 的顶层目录」识别源码根，
  不依赖目录名与压缩包名一致；解压后找不到 `Makefile` 会打印顶层内容并明确报错，
  不再静默回退 RPM。启动日志会打印 `源码目录: ...` 与 `构建步骤: cd ... && make -jN`，
  可直接确认到底进了哪个目录。

前置条件：`gcc` + `make`（**已含在 `rpms/` 离线包里，脚本会自动离线安装**）。若离线包缺失且系统无编译工具，脚本自动回退到 `rpms/` 里的 0.15.00 RPM。

手动编译（可选）：

```bash
tar -xzf src/stress-ng-0.21.04.tar.gz
cd stress-ng-0.21.04 && make -j$(nproc) && make install
```

### 完整功能构建依赖（v3.4）

`rpms/` 内已备齐 stress-ng 0.21.04 `Makefile.config` 全部可探测库的头文件与 `.so` 链接
（`-devel` 包及其运行库），`make` 编译后 **不会再有 stressor 因缺依赖被静默裁剪**：

| 探测宏（`Makefile.config`） | 需要头文件 / 库 | 包内提供 |
|---|---|---|
| `HAVE_LIB_JUDY` | `Judy.h`, `libJudy.so` | `Judy` + `Judy-devel` |
| `HAVE_LIB_AIO` | `libaio.h`, `libaio.so` | `libaio` + `libaio-devel` |
| `HAVE_LIB_SCTP` | `netinet/sctp.h`, `libsctp.so` | `lksctp-tools` + `lksctp-tools-devel` |
| `HAVE_EIGEN` + C++ | `Eigen/Core`, `g++` | `eigen3-devel` + `gcc-c++` + `libstdc++-devel` |
| `HAVE_LIB_MPFR` / `HAVE_LIB_GMP` | `mpfr.h`, `gmp.h` | `mpfr-devel` + `gmp-devel` |
| `HAVE_LIB_Z` / `HAVE_LIB_LZMA` / `HAVE_LIB_XXHASH` | `zlib.h`, `lzma.h`, `xxhash.h` | `zlib-devel` / `xz-devel` / `xxhash-devel` |
| `HAVE_LIB_MD` | `md5.h` 等 | `libmd-devel` |
| `HAVE_SYS_ACL_H` / `HAVE_ATTR_XATTR_H` | `sys/acl.h`, `sys/xattr.h` | `libacl-devel`（+`libattr-devel`）、`glibc-headers` |
| `HAVE_SYS_CAPABILITY_H` | `sys/capability.h` | `libcap-devel` |
| `HAVE_KEYUTILS_H` | `keyutils.h` | `keyutils-libs-devel` |
| `HAVE_LIB_KMOD` | `libkmod.h` | `kmod-devel` |
| `HAVE_LIB_NL` | `netlink/netlink.h` | `libnl3-devel` |
| `HAVE_LIB_BSD` | `bsd/stdlib.h` 等 | `libbsd-devel` |
| `HAVE_LIB_JPEG` | `jpeglib.h` | `libjpeg-turbo-devel` |
| `HAVE_LIB_GBM` / `EGL` / `GLES2` / `GLVND` | `gbm.h`, `EGL/egl.h`, `GLES2/gl2.h`, `GL/gl.h` | `mesa-libgbm-devel`, `libglvnd-devel`（+`mesa-libGL/EGL`, `libglvnd-*`, `libX11-devel`, `libxcb-devel`, `xorg-x11-proto-devel` 等） |

> 仍不可用的只有 RHEL 8 仓库不提供的项：`libapparmor-devel`（Debian/SUSE 专属）、`libipsec-mb`，
> 对应 stressor 本就不存在于 EL8，属预期。`linux/seccomp.h` 来自 `kernel-headers`，`sys/xattr.h` 来自 `glibc-headers`，
> 均已随工具链带入。

---

## 九、常见现场问题

### 9.1 系统时间不对（日志显示 2018 年等）

**现象**：`tar` 解包刷屏 `time stamp ... is ... s in the future`；压测日志、CSV、HTML 报告的时间全部错误。

**原因**：CMOS 电池失效或未配置 NTP，系统时钟回退到出厂年份。

**处理**（压测前务必先做）：

```bash
date                                  # 确认当前时间
date -s "2026-09-22 14:00:00"         # 手动对时
chronyc -a makestep                   # 或走 chrony
ntpdate -u 192.168.1.1                # 或走 ntpdate
hwclock -w                            # 写回硬件时钟，重启不丢
```

脚本已在环境检查阶段增加时钟校验，年份 < 2020 会打印 `[WARN]` 与对时建议。

> 若暂不能对时，解包时加 `-m` 可消除时间戳告警（用当前时间代替包内 mtime）：
> `tar -zxf stress_test_full.tar.gz -m`

### 9.2 gcc 离线装不上（libgcc / libgomp 版本冲突）

**现象**：

```
error: Failed dependencies:
        libgcc >= 8.5.0-28.el8_10 is needed by gcc-8.5.0-28.el8_10.x86_64
        libgomp = 8.5.0-28.el8_10 is needed by gcc-8.5.0-28.el8_10.x86_64
```

**根因**：系统已装 `libgcc/libgomp-8.5.0-21.el8`，离线包是 `8.5.0-28.el8_10`。
旧版脚本只要 `rpm -q <name>` 命中就跳过，导致低版本库原地不动，gcc 的依赖永远无法满足。
另：`rpm -ivh` 是"安装"，遇到同包旧版本会报文件冲突，必须用 `-Uvh`（升级）。

**v2.3 已修复**：同名包只在「版本-发行号完全一致」时才跳过，否则走 `-Uvh --replacepkgs` 升级；
并对互依赖包（`libgcc` + `libgomp` 需同事务升级）增加批量升级兜底。

**手工解法**（老版本脚本）：

```bash
cd rpms
rpm -Uvh --replacepkgs libgcc-8.5.0-28.el8_10.x86_64.rpm libgomp-8.5.0-28.el8_10.x86_64.rpm
rpm -Uvh gcc-8.5.0-28.el8_10.x86_64.rpm
gcc --version
```

### 9.3 `stress-ng: error while loading shared libraries: libJudy.so.1`

**现象**：运行 `stress-ng` 报 `cannot open shared object file`；或 `dnf` 报
`nothing provides libJudy.so.1()(64bit)`。

**根因**：`libJudy.so.1` 由 **`Judy`** 包（Rocky/RHEL 8 AppStream）提供；
离线包里的 `judy-fk` 只提供 `libjudyfk.so.1`，且它自己与 `stress-ng` 都 requires
`libJudy.so.1`。**v3.0 及以前离线包漏带 `Judy`**，用 `--nodeps` 装上的 stress-ng
运行时会直接起不来。v3.1 已加入 `Judy` 包；v3.4 起随 AppStream 最新 module 版
`Judy-1.0.5-18.module+el8.10.0+40062+b4bfe4b1.x86_64.rpm`（与 `Judy-devel` 配套）。

**处理**（现场临时修复；v3.4 包内文件名如下，旧包用 el8.4.0 的对应文件）：

```bash
rpm -Uvh rpms/Judy-1.0.5-18.module+el8.10.0+40062+b4bfe4b1.x86_64.rpm
ldconfig
stress-ng --version     # 应能正常输出版本号
```

### 9.4 EDAC 计数全是 N/A（没采到 ECC）

**现象**：`monitor.sh` 启动时打印 `[WARN] 未检测到 EDAC (...)`，报告里“内存无 CE / UE”显示 `未采集`。

**原因**：内核未加载 EDAC 驱动，或该平台上 EDAC 只暴露在 `rasdaemon` 侧。

**处理**：

```bash
ls /sys/devices/system/edac/mc/            # 空 = 未加载
modprobe edac_mce_amd                      # AMD EPYC
modprobe skx_edac                          # Intel Skylake-SP 及以后
rasdaemon -r -d                            # 兜底：rasdaemon 记录机制
ls /sys/devices/system/edac/mc/mc0/        # 应出现 ce_count / ue_count / dimm*
```

> 建议写入 `/etc/modules-load.d/edac.conf` 永久生效。
> EDAC 不可用时脚本只降级为 N/A，其余指标采集与压测不受影响。

### 9.5 源码包明明在，却装成了 RPM 0.15.00

**现象**：`src/stress-ng-0.21.04.tar.gz` 存在、`gcc`/`make` 也在，但日志里出现
`[WARN] stress-ng 编译失败` 后紧接着 `已安装 stress-ng 0.15.00 (离线 RPM 回退)`；
`build_stress_ng.log` 内容只有一行 `### ... make -jN (源码: /tmp/stress-ng-build.xxxx)`，
报错是 `make: *** No targets specified and no makefile found.  Stop.`

**根因（v2.3 及更早）**：定位源码目录用的是
`find "$build_dir" -maxdepth 1 -type d -name 'stress-ng-*' | head -1`，
而构建目录本身由 `mktemp -d /tmp/stress-ng-build.XXXXXX` 创建，**目录名就匹配 `stress-ng-*`**。
`find` 会把起始目录按 depth 0 参与匹配并**先**输出它，`head -1` 取到的就是空的构建目录，
于是 `make` 在没有 Makefile 的目录里跑，必然失败并回退 RPM。

**v2.5 修复**：`-mindepth 1` 排除起始目录；构建目录改名 `sng-build.XXXXXX`；
源码根改为「含 `Makefile` 的顶层目录」判定；找不到 Makefile 时打印顶层内容并报错退出。

**现场自证**（无需重装即可判断走的是哪条路）：

```bash
grep -n "源码目录\|构建步骤" /var/log/stress_test/build_stress_ng.log
stress-ng --version                     # 期望 0.21.04；若为 0.15.00 说明走的 RPM 回退
ls -d /tmp/stress-ng-build.* 2>/dev/null # v2.3 遗留的失败构建目录
rpm -q stress-ng                        # 若装着 0.15.00 且 /usr/bin/stress-ng 是 0.21.04, 属正常覆盖
```

强制走源码重编译：

```bash
FORCE_SOURCE=1 bash run_all.sh 24 -d
```

### 9.6 采样间隔从 10s 退化到 2 分钟以上（满负载下才出现）—— v2.6 已修复

**现象**：CSV 实际采样间隔远大于配置的 10s（如 1 小时只有 20~30 个点），
`monitor_console.log` 里两行输出相隔 2 分钟以上。**只在 CPU 满载时出现**，
空载复测间隔正常。2026-10-20 在 R4950 G5 上实测：10s → 平均 139s，1 小时仅 27 个点。

**根因**：`get_power()` 用 `ipmitool sensor` 拉取**全量传感器表**（双路机器数百项：
128 个 Ecore 能量、全部 DIMM 温度、风扇等）。满负载下 BMC 的 KCS 接口与 OS 争抢 CPU，
`ipmitool sensor` 从空载的 ~1s 退化到 1~2 分钟，整个采样循环被这一条命令拖住。

**v2.6 修复**（`monitor.sh`，四个层次）：

| 改动 | 作用 |
|---|---|
| 功耗改走 `ipmitool dcmi power reading` | 单次 IPMI 请求，毫秒级；DCMI 不支持才回退全量 `sensor` |
| 每条采集命令加硬超时 `_tmo`（`CMD_TIMEOUT`，默认 10s，`-s KILL`） | 任何一条命令挂死都不再阻塞整轮 |
| 采集方式缓存到 `$LOG_DIR/.power_method` | 探测只做一次；失败即降级 N/A，不再每轮重试 |
| 每轮记录采集耗时，超阈值告警并指名慢环节 | 现场自证，不用再猜 |

顺带修掉一个被间隔退化放大的统计错误：`cs_rate` 原来用固定 `INTERVAL` 做除数，
间隔被拉长到 139s 时算出的 CS/s **虚高 14 倍**（实测把 1.8k 报成了 24.9k），
现改为按相邻两个采样点的真实时间差计算。

**验证方法**（跑起来看这三处）：

```bash
head -3 /var/log/stress_test/monitor_console.log
# 期望: 功耗采集方式: ipmitool dcmi power reading (单次请求, 毫秒级)

grep '采集耗时' /var/log/stress_test/monitor_console.log | head -3
# 期望: 采集耗时: 十几~几十 ms (而不是 120000ms 级别)

awk -F, 'NR>7{print $1-p; p=$1}' monitor_*.csv | sort -n | tail -1
# 期望: 实际间隔 ≈ 配置的 10s
```

**老版本（v2.5 及之前）的临时规避**：`POWER_METHOD=none` 环境变量直接跳过功耗采集
（CSV 功耗列记 N/A，其余指标照常），或手工把 `get_power()` 里的 `ipmitool sensor`
换成 `ipmitool dcmi power reading`。若 `dcmi` 也不可用，用单点读取加超时：

```bash
ipmitool -N 2 -R 1 sensor get "PSU1 Pwr"
```

---

## 十、内存 ECC（EDAC）采集与判定（v2.4 新增）

### 10.1 为什么要把 ECC 纳入验收

“24h 跑满、系统没挂”只证明**系统没有崩溃**，不证明**内存没有出错**。
持续发生的 ECC 可纠正错误（CE）可以在不影响业务的前提下存在一整晚，
一份判定“通过”的报告会把正在劣化的内存条判成好件，装回客户机器上继续用。

典型现场：H3C R4950 G5（双路 EPYC 7763 + 2TB）在 24h 内存压测中，
`CPU0 channel5（CFD1 槽位）`持续以约 13.5 CE/小时 的速度增长，而 CPU/内存利用率曲线
全程漂亮、无 OOM、无宕机 —— 若只看利用率与温度，这台机器会被判“通过”。

### 10.2 采集来源

| 层级 | sysfs 路径 | 用途 |
|---|---|---|
| 控制器 | `mc/mc*/ce_count`、`mc*/ue_count` | 总量统计（CSV 主字段） |
| DIMM | `mc*/dimm*/dimm_ce_count`、`dimm_ue_count`（新驱动） | 精确定位到具体内存条 |
| 行/通道 | `mc*/csrow*/ce_count`（老驱动兜底） | 无 DIMM 视图时的替代定位 |

新增 CSV 字段（追加在末尾，**向后兼容旧报告**）：

| 字段 | 含义 |
|---|---|
| `edac_ce_total` | CE 累计计数（全控制器求和） |
| `edac_ue_total` | UE 累计计数 |
| `edac_ce_delta` | 本次采样新增 CE（首个采样点为 N/A） |
| `edac_ue_delta` | 本次采样新增 UE |
| `edac_loc` | 受影响位置摘要，按 CE 降序取前 3，如 `mc0/dimm3:1204;mc1/dimm5:16` |

CSV 元数据同时写入 `# edac_available: 0/1` 与 `# edac_mc_count`，
报告据此区分“**0 次错误**”与“**根本没采到**”——这两者在验收上天差地别，不能混为一谈。

### 10.3 判定口径

| 检查项 | 通过 | 告警 | 失败 |
|---|---|---|---|
| 内存无 UE（不可纠正） | 绝对计数 = 0 | — | 绝对计数 ≥ 1（含历史遗留） |
| 内存无 CE（可纠正） | 本次新增 = 0 | 本次新增 ≥ 1 | — |

- **UE 按绝对计数判失败**：UE 计数器自开机累计，压测窗口内读到 >0 就说明本机已发生过
  不可纠正错误。即使本次 24h 无新增（历史遗留），数据完整性风险仍在，不判通过。
- **CE 按增量判告警**：历史累计 CE 可能是几个月前遗留、已做过更换或隔离，不构成本次劣化；
  “本轮只增不减”才是现行问题。绝对值仅作提示文案出现。
- **未采集**：显示灰色 `未采集`，不判通过（不允许“没测”被当成“通过”）。

报告中的呈现：KPI 卡片 `内存 CE / UE 累计`、独立曲线图 `内存 ECC 错误累计 (EDAC)`、
关键指标汇总 4 行（CE/UE 累计与新增的 min/avg/max）、稳定性判定 2 行、以及
`ECC 错误定位（EDAC）` 卡片（列出 CE 最集中的控制器/DIMM）。

### 10.4 怎么读定位结果

| 定位形态 | 优先怀疑 |
|---|---|
| CE 集中在单个 `dimm*` | 该条内存（直接替换复测） |
| 分散在同一 `mc*` 的多个 DIMM | 该侧 CPU 的内存通道 / 插槽 |
| 多个 `mc*` 同时持续增长 | 内存批次、散热或供电（VDIMM/PMIC） |
| CE 与温度峰值在时间上同步 | 散热/风道问题，而非颗粒本身 |

> 判定“CE 集中”要看**增量**而不是累计值：累计 1200 次但 24h 内增量为 0，说明是历史遗留、
> 已被替换或隔离过，本次不算劣化；累计 0 但增量 800，才是本次压测抓到的现行问题。

---

## 十一、版本记录

| 版本 | 日期 | 变更 |
|---|---|---|
| v2.0 | 2026-09-04 | 首个融合版：离线 RPM + 源码包 + 监控 + HTML 报告 |
| v2.1 | 2026-09-16 | 修复长跑提前退出（内存配额改为 `min(MemTotal×PCT, MemAvailable-RESERVE)`）；新增自愈降配重试 |
| v2.2 | 2026-09-16 | 依 hpc13 现场 OOM 证据把默认配额由 95% 下调至 90%，新增 OOM 预算核算与四档安全对比 |
| v2.3 | 2026-09-22 | 同名 RPM 按「版本-发行号」判定是否跳过，修复 gcc 依赖永远无法满足；新增 `--note` 报告备注卡片 |
| v2.4 | 2026-10-20 | 新增内存 ECC（EDAC）采集与报告判定（CE/UE 曲线、定位卡片、判定 2 行） |
| v2.5 | 2026-10-20 | **修复源码安装目录定位 bug**：`mktemp` 构建目录名匹配 `stress-ng-*`，`find` 把起始目录自己当成源码目录 → 在空目录 `make` 失败 → 静默回退 RPM 0.15.00。改为 `-mindepth 1` + 按 `Makefile` 判定 + 明确报错；`SHA256SUMS.txt` 改为覆盖全部文件（含 rpms/src）并统一 LF |
| v2.6 | 2026-10-20 | **修复采样间隔退化（10s → 139s）**：功耗改走 `ipmitool dcmi power reading`（单请求）+ 每条采集命令硬超时 `_tmo`（`-s KILL`）+ 采集方式落盘缓存 + 每轮采集耗时告警并指名慢环节。顺带修复 `cs_rate` 用固定 `INTERVAL` 做除数导致间隔退化时虚高 14 倍。报告端新增：稳态窗口统计（剔除首尾空载点，`--no-steady` 可关）、`--stress-log` 抽取 bogo ops / passed / failed 成卡片、`--base-freq` 及读不到基频时改判「无法判定」 |
| v2.7 | 2026-11-19 | **无网络时在线安装等待过长的限制**：新增连通性预探测 `net_available()`（纯 bash `/dev/tcp`，不依赖 curl），探测失败直接跳过全部在线 `dnf/yum` 尝试；`_dnf`/`_yum` 包装统一附加 `--setopt=timeout/retries` 压缩单请求耗时；新增 `OFFLINE_ONLY=1` 显式纯内网开关。实测离线机 `install_from_offline` 全程从分钟级降至 ~3.5s |
| v2.8 | 2026-11-30 | **离线包新增 edac-util**：`rpms/` 加入 `edac-utils` + `edac-util` 0.18-27（EPEL8）与依赖 `sysfsutils` 2.1.0-25（Rocky AppStream），提供 `edac-util -s/-v` 与 monitor.sh 的 sysfs 直读做交叉验证；`install_from_offline` 按目录自动扫描，无需改代码 |
| v2.9 | 2026-12-02 | **补齐 edac-util 缺失的底层库 `libedac`**：EPEL8 自 0.18-18 起把 edac-utils 拆包，`edac-util` 依赖 `libedac.so.1`（由 `libedac-0.18-27` 提供，再依赖 `sysfsutils` 的 `libsysfs.so.2`）。v2.8 漏带该库导致现场 `rpm -ivh` 报 `libedac.so.1()(64bit) is needed by`。现补齐 `libedac-0.18-27.el8.x86_64.rpm`（29 个），依赖链 sysfsutils → libedac → edac-util → edac-utils 闭环 |
| v3.0 | 2026-12-21 | **新增独立一键安装脚本 `install.sh`**（只装依赖不跑压测，支持 `--check`/`--edac-only`/`--offline`，EDAC 链按依赖顺序强装并自动 `edac-util -s` 验证）；**修复脚本交互提示中文乱码**：`run_all.sh`/`install.sh` 开头自动把 `C`/`POSIX` locale 自愈到 `C.UTF-8`，已设 UTF-8 则不覆盖。独立脚本便于现场在压测前单独核对 ECC 基线 |
| v3.1 | 2026-12-23 | **修 `libJudy.so.1` 缺失**：离线包补 `Judy-1.0.5-18.module+el8.4.0+427+adf35707.x86_64.rpm`（30 个 RPM）。此前误以为 `judy-fk` 能提供 `libJudy.so.1`，实际 `judy-fk` 只给 `libjudyfk.so.1` 且自己也依赖 `libJudy.so.1` → v3.0 现场 `stress-ng` 启动报 `error while loading shared libraries: libJudy.so.1`。**v3.1 重做中文乱码修复**：v3.0 的 locale 自愈实测无效（`echo` 的 UTF-8 字节由终端解码，改 LANG 无用）；改为终端能力自适应——`TERM=linux/dumb` 或 `locale charmap` 非 UTF-8 时自动切换英文（ASCII）提示，`STRESS_LANG=auto|zh|en` 可强制。改造 `run_all.sh`、`install.sh`、`stress_test.sh` 全部输出文案（`m "中文" "English"`） |
| v3.2 | 2026-12-28 | **install.sh 改为优先源码安装 stress-ng 0.21.04**：此前 `install.sh` 把 `rpms/stress-ng-0.15.00` 一并批量安装，导致默认装成 0.15；现排除该 RPM 参与批量事务，改为优先源码编译 `src/stress-ng-0.21.04.tar.gz`（`make -jN` 失败自动单核重试，gcc/make 从离线包自动补齐，编译日志 `/var/log/stress_test/build_stress_ng.log`），仅源码缺失或编译失败才回退 0.15.00 RPM。同步把离线源码包由 0.20.01 升级为 0.21.04（0.21 系列最终版），`run_all.sh` 的源码编译与跳过门槛同步改为 0.21.04 / ≥0.21；`install.sh --check` 增加实际运行版本输出（避免 rpm 库显示 0.15 误判） |
| v3.3 | 2026-12-29 | **交互提权**：`run_all.sh`/`install.sh` 不再要求手写 `sudo`——直接 `bash run_all.sh` / `bash install.sh`，非 root 时自动 `sudo` 重新执行自身（原参数与常用环境变量一并传递），无 sudo 才提示切 root；`--check`/`-h` 不提权。**安装逻辑改为本地纯离线优先**：dnf/yum 批量一律 `--disablerepo='*'` 纯本地事务（不探测网络、不刷元数据），失败回退 rpm 逐个；网络仅显式 `--online` / `ALLOW_ONLINE=1` 且本地装完仍缺依赖时才兜底；`stress-ng` 0.15 RPM 回退改为先本地 `rpm -Uvh`；默认模式缺依赖时仅汇总提示不联网。 |
| v3.4 | 2026-12-29 | **rpms/ 补齐 stress-ng 0.21.04「完整功能构建」依赖（30 → 162 个 RPM）**：按 Rocky 8.10 BaseOS/AppStream/PowerTools + EPEL8 的 repodata 做 RPM 依赖闭包求解，新增 gcc-c++/eigen3-devel，`Judy-devel`/`libaio-devel`/`lksctp-tools-devel`/`mpfr-devel`/`gmp-devel`/`zlib-devel`/`xz-devel`/`xxhash-devel`/`libmd-devel`/`libacl-devel`/`libcap-devel`/`keyutils-libs-devel`/`kmod-devel`/`libnl3-devel`/`libbsd-devel`/`libjpeg-turbo-devel`/`libgbm-devel`/`libglvnd-devel`/`libglvnd-core-devel`/`libX11-devel`/`libXau-devel`/`libxcb-devel`/`xorg-x11-proto-devel` 及全部运行库依赖；工具链对齐到配套最新版（gcc/cpp/libgcc/libgomp/libatomic/libstdc++ 8.5.0-31、glibc/glibc-common/glibc-devel/glibc-headers/glibc-minimal-langpack 2.28-251.el8_10.55.1、kernel-headers 4.18.0-553.201.1、Judy el8.10.0 module、sysstat 11.7.3-13）；补 `edac-ctl`/`hwdata`/`pkgconf-pkg-config`/`info`/`readline`/`perl-interpreter` 等安装期闭环依赖（`edac-utils` 依赖闭环不再需 `--nodeps`）。RPM 头复核：包内 0 个未满足依赖（系统基础包除外）、冲突声明均带版本条件不触发；`install.sh` 不再拆分 dev 头文件包、与 glibc 同事务安装，`--check` 增补 g++/pkg-config/perl 检测 |
| v3.3 | 2026-12-29 | **交互提权**：`run_all.sh`/`install.sh` 不再要求手写 `sudo`——直接 `bash run_all.sh` / `bash install.sh`，非 root 时自动 `sudo` 重新执行自身（原参数与常用环境变量一并传递），无 sudo 才提示切 root；`--check`/`-h` 不提权。**安装逻辑改为本地纯离线优先**：dnf/yum 批量一律 `--disablerepo='*'` 纯本地事务（不探测网络、不刷元数据），失败回退 rpm 逐个；网络仅显式 `--online` / `ALLOW_ONLINE=1` 且本地装完仍缺依赖时才兜底；`stress-ng` 0.15 RPM 回退改为先本地 `rpm -Uvh`；默认模式缺依赖时仅汇总提示不联网。 |

### install.sh 选项（v3.0 新增，v3.3 更新）

| 选项 | 作用 |
|---|---|
| `--check` | 只检查各依赖状态（已装/版本不同/未安装），不安装（不需要 root） |
| `--edac-only` | 只装 EDAC 工具链（现场快速修复 edac-util 依赖） |
| `--online` | 本地包装完仍缺依赖时，才允许联网兜底（默认关闭，纯本地） |
| `--offline` | 强制纯本地（与默认一致，保留兼容） |
| `-h, --help` | 帮助 |

> 安装日志：`/var/log/stress_test/install_deps.log`。可用 `RPM_DIR` 覆盖 rpms/ 位置。

### 网络相关环境变量（v3.3 起默认不联网）

| 变量 | 默认 | 说明 |
|---|---|---|
| `ALLOW_ONLINE` | 0 | 置 1 等同 `--online`：本地装完仍缺依赖时才联网兜底（探测 + 超时限制） |
| `OFFLINE_ONLY` | 0 | 强制纯本地（与默认一致，保留兼容；置于 1 则永不联网） |
| `NET_PROBE_SEC` | 4 | 连通性探测单主机连接超时（秒），探测失败即跳过在线安装 |
| `NET_PROBE_HOSTS` | aliyun / 腾讯云 / rockylinux 镜像 | 探测主机列表，任一可达即视为在线 |
| `NET_PROBE_PORT` | 443 | 探测端口（测试时可覆盖） |
| `NET_TIMEOUT_SEC` | 10 | 交给 dnf/yum 的单请求超时（`--setopt=timeout`） |
| `NET_RETRIES` | 1 | 交给 dnf/yum 的网络重试次数（系统默认 10） |

### v2.6 新增环境变量（monitor.sh）

| 变量 | 默认 | 说明 |
|---|---|---|
| `CMD_TIMEOUT` | 10 | 单条采集命令硬超时（秒），超时即杀并降级 |
| `POWER_METHOD` | auto | `auto` / `dcmi` / `sensor` / `none`，置 `none` 完全跳过功耗采集 |
| `SLOW_WARN_MS` | 5000 | 单轮采集耗时告警阈值（毫秒） |
| `INTERVAL` | 10 | 采样间隔（秒），仍是第 1 个位置参数 |

