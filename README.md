# GOST SOCKS5 一键安装与管理

在 Linux 终端里安装带账号认证的 SOCKS5 服务。用中文菜单管理多个端口和账号，支持改密、迁移旧配置、开机自启和失败回退。只需一个[安装脚本](./install_gost_socks5.sh)。

**脚本 v2.0.0** · 默认使用 [GOST v3.2.6](https://github.com/go-gost/gost/releases/tag/v3.2.6) · [菜单说明](#菜单说明) · [旧版迁移](#旧版迁移) · [命令行](#命令行) · [异常恢复](#异常恢复)

## 一键安装

在有交互终端的 Linux 主机上执行。需要 root 权限和运行中的 systemd 或 OpenRC。以下命令会以管理员权限执行本仓库 `main` 分支的脚本，请先[检查脚本内容](./install_gost_socks5.sh)。已有 v1.0.1 服务时，请先看[迁移说明](#旧版迁移)。

**root 用户**

```sh
curl -fsSL https://raw.githubusercontent.com/echo00023/gost_socks_install/main/install_gost_socks5.sh | sh -s -- menu
```

**普通用户（sudo）**

```sh
curl -fsSL https://raw.githubusercontent.com/echo00023/gost_socks_install/main/install_gost_socks5.sh | sudo sh -s -- menu
```

**只有 wget 时（root）**

```sh
wget -O - https://raw.githubusercontent.com/echo00023/gost_socks_install/main/install_gost_socks5.sh | sh -s -- menu
```

1. 选择 **1 安装或迁移**。首次安装时依次填写端口、监听 IP、用户名和密码。密码输入时不会显示字符。
2. 核对监听地址与用户名，输入 `y` 确认。脚本会下载并校验 GOST，验证所有端口要求账号认证后再开启自启。
3. 安装完成后用 **6 检查监听**。下次直接运行下面的命令打开菜单，无需重新下载。普通用户在命令前加 `sudo`。

```sh
/usr/local/sbin/gost-socks menu
```

> **默认只允许本机连接**，地址为 `127.0.0.1:22026`。其他设备需要访问时，选择服务器上可达的内网或 VPN 地址，并用防火墙仅放行可信来源。脚本不会自动开放防火墙。SOCKS5 用户名密码认证本身不加密流量。

<details>
<summary>固定版本安装 · 先下载并核对 SHA256</summary>

以下命令适用于已切换到 root 的用户，需要 `curl`、`mktemp` 和 `sha256sum`。固定下载已验证的 v2.0.0 脚本，只有校验通过才打开菜单。退出后自动删除临时脚本。

```sh
(
  set -eu
  f=$(mktemp)
  trap 'rm -f "$f"' EXIT
  curl -fsSL https://raw.githubusercontent.com/echo00023/gost_socks_install/bc7ea8126ae30fbc719725941657479d09e828fb/install_gost_socks5.sh -o "$f"
  printf '%s  %s\n' '16274572f86131f6649f1189f296b2530c59ce2e004bf7512cfe257e046e2636' "$f" | sha256sum -c -
  sh "$f" menu
)
```

已下载脚本时，也可在脚本所在目录执行 `sh install_gost_socks5.sh menu`。首次安装仍需访问 GitHub 下载对应架构的 GOST 发行包。

</details>

## 菜单说明

![中文终端菜单示例，展示两个监听端口和三个示例账号](docs/menu.png)

| 选项 | 用法 |
| --- | --- |
| 1 安装或迁移 | 首次安装，或识别 v1.0.1 的标准服务文件并迁移 |
| 2 新增账号 | 输入已有端口时沿用该端口的监听地址，也可以新建端口 |
| 3 查询列表 | 回车列出全部账号，或按账号、IP、端口筛选。列表不显示密码 |
| 4 修改账号 | 选序号修改用户名、密码、地址或端口。回车保留当前值 |
| 5 删除账号 | 按序号选择并确认。删除最后一个账号会停服并取消自启 |
| 6 检查监听 | 逐端口检查 SOCKS5 认证协商，不发送密码 |
| 7 服务管理 | 启动、停止、重启、设置或取消开机自启 |
| 0 退出 | 退出管理菜单，保持服务当前状态 |

- 同一端口可以有多个账号，共用一个监听地址。不同端口可以使用同名账号。删除最后一个账号后，再次添加首个账号会恢复服务和自启。
- 账号和密码各限 1 至 255 个 UTF-8 字节，支持中文和特殊字符。没有默认密码，建议用密码管理器生成至少 16 位的随机密码。
- 所有端口共用一个 GOST 进程。运行中修改配置会重启服务，已有连接可能中断。手动停止的非空服务保持停止。内容相同时跳过写入和重启。
- 菜单在窄于 48 列的终端中自动改为单列。设置 `NO_COLOR=1` 可关闭颜色。

## 旧版迁移

1. **先备份**原来的服务文件，以及 systemd 使用的 `/etc/gost/gost.env`。在维护时段运行上面的一键命令，选择 **1 安装或迁移**，核对原账号和端口再确认。
2. 只识别 v1.0.1 原样生成的 systemd 或 OpenRC 服务。识别失败会停止，避免覆盖手工配置。迁移沿用原 GOST 程序、账号、密码、端口及运行和自启状态。
3. 原版的 `:端口` 监听在菜单中显示为 `*:端口`，可能同时接受 IPv4 和 IPv6 连接。请核实两类防火墙规则。旧版使用过公开默认密码，并可能在终端和进程参数中显示密码，建议迁移后立即选择 **4** 改密。

### 文件位置

| 文件 | 用途 |
| --- | --- |
| `/usr/local/bin/gost` | GOST 主程序。迁移时使用原程序 |
| `/usr/local/sbin/gost-socks` | 管理命令，安装后可以独立运行 |
| `/etc/gost/socks5.json` | 唯一生效配置，权限 0600，含明文认证信息 |
| `/etc/gost/socks5.empty` | 正常删除最后一个账号时创建的标记 |
| `/etc/systemd/system/gost.service` 或 `/etc/init.d/gost` | 常驻服务 |
| `/etc/gost/socks-v1-backup/` | 原版服务文件和适用的 gost.env，再次迁移时可能带随机后缀 |
| `/etc/gost/socks-previous/` | 最近一次变更前的文件副本，后续操作会更新 |
| `/etc/gost/socks.pending` | 操作进行中或中断时的恢复记录，包含备份目录名、原运行和开机状态 |

备份同样可能含有密码，请仅允许 root 读取。不要将配置、备份或命令历史上传到仓库。迁移后原来的 `gost.env` 只保留在备份中。不要再次执行旧脚本。

## 命令行

下列命令是独立示例，请按需选择。以 root 运行，先将示例账号和端口换成自己的。首次安装示例在脚本目录中执行。请提前为用到的密码文件写入单行密码，权限设为 0600，仅允许 root 读取。

```sh
SOCKS_USER=alice SOCKS_PORT=22026 SOCKS_PASS_FILE=/run/gost-pass sh install_gost_socks5.sh install
SOCKS_USER=bob SOCKS_PORT=22026 SOCKS_PASS_FILE=/run/another-pass gost-socks add
gost-socks list
gost-socks list alice
SOCKS_PORT=22027 SOCKS_USER=alice2 gost-socks edit 22026 alice
SOCKS_PASS_FILE=/run/new-pass gost-socks edit 22027 alice2
gost-socks delete 22026 bob --yes
gost-socks status
gost-socks check
```

- 保留旧版 `SOCKS_USER`、`SOCKS_PORT`、`SOCKS_PASS` 和 `GOST_VERSION` 传参。无子命令且传入账号相关变量时走安装逻辑。环境变量方式可能留在历史记录中，建议用密码文件。两种密码来源不能同时使用。
- `SOCKS_BIND` 控制监听 IP，支持 IPv4 和 IPv6。向已有端口添加账号时默认继承该端口地址。重复添加相同记录会跳过，发生冲突时必须显式使用 `edit`。
- `install` 在首次安装时下载 GOST，同一版本日常增删改查不会触发下载。自定义正式版 `GOST_VERSION=3.x.y` 可同时指定 `GOST_SHA256`，否则读取对应版本官方清单。默认版本固定使用脚本内校验值。更新环境变量不会替换已经安装的程序。
- 非交互迁移需执行 `sh install_gost_socks5.sh migrate --yes`。删除必须指定旧端口、旧用户名并传入 `--yes`。
- `start`、`stop`、`restart` 管理进程，`enable`、`disable` 只切换开机设置。`status` 显示状态，`check` 会对本机监听地址检查 SOCKS5 用户名密码协商，不会发送真实密码或测试外网访问。
- 可用 `sh install_gost_socks5.sh --help` 查看命令。管理命令默认安装到 `/usr/local/sbin`，若 PATH 未包含该目录请使用完整路径。

## 平台与服务

运行需要 Linux、root、Python 3.6+ 标准库和运行中的 systemd 或 OpenRC。缺 Python 时，安装入口按可用命令选择 apk、apt-get、dnf、yum、pacman 或 zypper 安装 Python 和 CA 证书。若已有 Python 但系统证书缺失，请先安装 `ca-certificates`。安装脚本自身不依赖 jq、curl 或 wget。一键下载命令需要 curl 或 wget。

| 目标系统 | 管理方式 |
| --- | --- |
| Debian、Ubuntu、Rocky、AlmaLinux、RHEL、Fedora、使用 systemd 的 Arch 与 openSUSE | systemd，异常退出后自动重启 |
| Alpine 等使用 OpenRC 的 Linux | 需要 supervise-daemon，带重启间隔和次数限制 |
| 无服务管理器的容器、非 Linux、未识别架构 | 停止并提示，不启动临时后台进程 |

内置 Linux 发行包映射覆盖 amd64、arm64、386、armv5、armv6、armv7、riscv64、s390x 和 loong64。发行包存在不等于在每种 CPU、内核与发行版都已实机验证。

## 常见问题

**下载失败或没有出现菜单**

确认终端能访问 `raw.githubusercontent.com` 和 GitHub Releases，并检查时间、DNS 和 CA 证书。也可以先下载脚本再运行。无交互终端的自动化任务请使用[命令行](#命令行)子命令。

**本机检查通过，其他设备仍然连不上**

用 `gost-socks list` 查看监听地址。若是 `127.0.0.1` 或 `::1`，只有本机可用。需要远程连接时先限制可信来源，再调整监听 IP，并检查云安全组与主机防火墙。`check` 只验证本机认证协商，不会测试外部网络。

**修改账号后服务没有自动启动**

手动停止过的非空服务会保持停止。先执行 `gost-socks status`。确认配置无误且没有恢复记录后，再执行 `gost-socks start` 和 `gost-socks check`。

## 异常恢复

写入前检查端口、配置结构和 GOST 解析结果。使用进程锁、重新读取原状态、同目录临时文件和原子替换。首次安装和删空后重新添加账号时，先启动并在同一轮检查中核实所有端口要求账号认证，再开启自启。手动启动失败会尝试停服并核实结果。若 systemd 明确报告达到启动上限，回退时仅对该服务重置一次失败计数。

- OpenRC 仅在状态码为 `3`（stopped）时确认停服。`16`（inactive）、`32`（crashed）、`64`（unsupervised）以及启停中的状态都不能用于清理接管文件。未确认状态时不会删除最后一个账号。
- 如果停服和取消自启同时失败，新配置可能仍在运行，也可能在下次开机时再次生效。请先限制外部访问，保留程序、配置和恢复记录，确认服务已停且自启已关闭后再恢复文件。
- 已确认停服但取消自启失败时，更新操作仍会尽力恢复并核对原文件，保留恢复记录且不重启。首装没有旧服务可恢复，会保留管理文件。**自启可能仍开着，重启机器前请先核实磁盘配置和开机设置。**
- `socks.pending` 存在时禁止写入账号、启动、重启及开启自启。即使配置不完整，只要服务文件仍与脚本模板完全一致，也可以用 `gost-socks stop` 和 `gost-socks disable` 控制服务。若管理命令尚未写入，可用新脚本加相同子命令。

1. 先查看 `gost-socks status` 和 `gost-socks check`。systemd 可在本机查看 `journalctl -u gost -n 50 --no-pager`，OpenRC 可查看 `rc-service gost status`。发布日志前先脱敏。
2. 确认没有正在执行的管理操作，限制外部访问，先保留现状。确认是目标服务后执行停服和取消自启。systemd 用 `systemctl status gost` 和 `systemctl is-enabled gost` 核实，OpenRC 用 `rc-service gost status` 和 `rc-update show default` 核实。若不能确认，请保留程序、管理命令、配置与服务文件，先处理服务状态。
3. 按 `/etc/gost/socks.pending` 的 `backup` 找到备份。根据 `manifest.json` 核对每个原文件的 SHA256、原权限和位置。`null` 表示该文件先前不存在。新清单中 `gost.binary` 对应 `/usr/local/bin/gost`，`gost` 对应 `/etc/init.d/gost`。若旧首装清单只有一个同名的 `gost` 键，请逐一确认两个路径，不能据此删除文件。轮转时发现旧备份有额外文件或内容与清单不一致，会保留并显示其位置。只恢复对应的托管文件，不要覆盖同目录的其他内容。恢复非空配置时不应保留空账号标记。恢复旧版需配套使用旧服务文件及适用的环境文件。
4. 确认文件与原状态一致后，systemd 需执行 `systemctl daemon-reload`。将 `socks.pending` 移到私有备份目录留档，再按记录恢复服务和开机设置。首次安装前若没有托管服务，请先确认未留下进程或同名接管文件。恢复后应再次核对监听和账号认证。

## 开发验证

[查看 Linux 自动测试记录](https://github.com/echo00023/gost_socks_install/actions/workflows/compat.yml)

```sh
sh -n install_gost_socks5.sh
python3 -B -m unittest discover -s tests -v
```

测试使用 Python 3.7+ 和临时目录，模拟下载、初始化系统和服务状态。GitHub Actions 的 Linux compatibility 在 `main` 或 `feat/socks5-manager` 分支更新脚本、测试或工作流时运行，保留手动入口。在 Debian 12、Ubuntu 24.04、Alpine 3.22 和 Rocky Linux 9 容器中检查脚本与单元测试。单独的认证任务核验固定版本的 Linux 发行包后，在断开外部网络的非特权容器中运行 GOST。实际开机恢复和长时间运行仍需目标系统实测。

可选的 `python3 -B tests/live_gost.py /path/to/gost` 使用已核验、获准运行的本地程序，临时监听两个 IPv4 回环端口，以示例账号验证登录、跨端口隔离、改密、删除和本机双向转发。测试不会向外部地址发起代理连接。
