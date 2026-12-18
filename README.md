# GOST SOCKS5 管理脚本

在 Linux 终端管理需要账号认证的 SOCKS5 服务。安装和管理只需 `install_gost_socks5.sh` 一个文件。脚本 v2.0.0 默认使用 [GOST v3.2.6](https://github.com/go-gost/gost/releases/tag/v3.2.6)，和旧版使用同一服务名 `gost`。

## 快速使用

把脚本复制到目标 Linux 主机，检查内容后以 root 运行。使用普通账号时可以执行以下命令。

```sh
sudo sh install_gost_socks5.sh
```

已经是 root 时直接执行 `sh install_gost_socks5.sh`。选 **1 安装或迁移**，按提示输入端口、监听地址、账号和密码。安装成功后执行 `sudo /usr/local/sbin/gost-socks` 再次打开菜单。脚本不改防火墙，也没有网页管理端。

```text
GOST  /  SOCKS5     账号与服务管理   v2.0.0
────────────────────────────────────────────
systemd   运行中   开机自启
2 个监听端口   3 个账号
────────────────────────────────────────────
1 安装或迁移    2 新增账号      3 查询列表
4 修改账号      5 删除账号      6 检查监听
7 服务管理      0 退出
选择 ›
```

以上为示例数据。终端窄于 48 列时菜单改为单列。可用 `NO_COLOR=1` 关闭颜色。

- 新端口默认使用 `127.0.0.1:22026`，只能本机访问。远程使用时明确选择本机的内网地址或其他合适的监听地址，限制可信来源。SOCKS5 用户名密码认证本身不提供传输加密。
- 同一端口可添加多个账号，每个账号有自己的密码。一个端口对应一个监听地址。不同端口可使用同名账号。
- 修改时选中列表序号，回车保留原值。移动到其他端口时请核对监听地址。删除最后一个账号会停止服务并取消开机启动，再次添加首个账号时恢复启动和自启。
- 所有端口共用一个 GOST 进程。变更运行中的配置会重启服务，已有连接可能中断。手动停止的非空服务保持停止。内容未变化时跳过写入和重启。
- 新建账号没有默认密码。建议使用密码管理器生成至少 16 位随机密码。账号和密码各限 1 至 255 个 UTF-8 字节。支持中文和特殊字符，密码输入不回显。

## 从 v1.0.1 迁移

先保存原配置，再用**新脚本**选择 1。仅识别 v1.0.1 原样生成的 systemd 或 OpenRC 服务。识别失败时不会自动覆盖。迁移保留账号、密码、端口和原来的通配监听地址 `:端口`。菜单中显示为 `*:端口`，可能同时接受 IPv4 和 IPv6 连接。请核对两类防火墙规则。`0.0.0.0` 仅监听 IPv4。

旧版使用过公开的默认密码，并会在终端和进程参数里显示密码。迁移后建议立即通过选项 4 更新密码。脚本不会清理既有历史记录或日志。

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

备份同样含密码，仅限 root 读取。不要将配置、备份或命令历史上传到仓库。迁移后原来的 `gost.env` 只保留在备份中。不要再次执行旧脚本。

## 命令行

下列示例假设已切换到 root。建议提前用安全方式准备仅 root 可读的单行密码文件 `/run/gost-pass`，权限设为 0600。下例的用户名和端口仅供演示。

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

运行需要 Linux、root、Python 3.6+ 标准库和运行中的 systemd 或 OpenRC。缺 Python 时，安装入口按可用命令选择 apk、apt-get、dnf、yum、pacman 或 zypper 安装 Python 和 CA 证书。若已有 Python 但系统证书缺失，请先安装 `ca-certificates`。不依赖 jq、curl 或 wget。

| 目标系统 | 管理方式 |
| --- | --- |
| Debian、Ubuntu、Rocky、AlmaLinux、RHEL、Fedora、使用 systemd 的 Arch 与 openSUSE | systemd，异常退出后自动重启 |
| Alpine 等使用 OpenRC 的 Linux | 需要 supervise-daemon，带重启间隔和次数限制 |
| 无服务管理器的容器、非 Linux、未识别架构 | 停止并提示，不启动临时后台进程 |

内置 Linux 发行包映射覆盖 amd64、arm64、386、armv5、armv6、armv7、riscv64、s390x 和 loong64。发行包存在不等于在每种 CPU、内核与发行版都已实机验证。

## 异常恢复

写入前检查端口、配置结构和 GOST 解析结果。使用进程锁、重新读取原状态、同目录临时文件和原子替换。首次安装和删空后重新添加账号时，先启动并在同一轮检查中核实所有端口要求账号认证，再开启自启。手动启动失败会尝试停服并核实结果。若 systemd 明确报告达到启动上限，回退时仅对该服务重置一次失败计数。

- OpenRC 仅在状态码为 `3`（stopped）时确认停服。`16`（inactive）、`32`（crashed）、`64`（unsupervised）以及启停中的状态都不能用于清理接管文件。未确认状态时不会删除最后一个账号。
- 已确认停服但取消自启失败时，更新操作仍会尽力恢复并核对原文件，保留恢复记录且不重启。首装没有旧服务可恢复，会保留管理文件。**自启可能仍开着，重启机器前请先核实磁盘配置和开机设置。**
- `socks.pending` 存在时禁止写入账号、启动、重启及开启自启。即使配置不完整，只要服务文件仍与脚本模板完全一致，也可以用 `gost-socks stop` 和 `gost-socks disable` 控制服务。若管理命令尚未写入，可用新脚本加相同子命令。

1. 先查看 `gost-socks status` 和 `gost-socks check`。systemd 可在本机查看 `journalctl -u gost -n 50 --no-pager`，OpenRC 可查看 `rc-service gost status`。发布日志前先脱敏。
2. 确认没有正在执行的管理操作，限制外部访问，先保留现状。确认是目标服务后执行停服和取消自启。systemd 用 `systemctl status gost` 和 `systemctl is-enabled gost` 核实，OpenRC 用 `rc-service gost status` 和 `rc-update show default` 核实。若不能确认，请保留程序、管理命令、配置与服务文件，先处理服务状态。
3. 按 `/etc/gost/socks.pending` 的 `backup` 找到备份。根据 `manifest.json` 核对每个原文件的 SHA256、原权限和位置。`null` 表示该文件先前不存在。新清单中 `gost.binary` 对应 `/usr/local/bin/gost`，`gost` 对应 `/etc/init.d/gost`。若旧首装清单只有一个同名的 `gost` 键，请逐一确认两个路径，不能据此删除文件。轮转时发现旧备份有额外文件或内容与清单不一致，会保留并显示其位置。只恢复对应的托管文件，不要覆盖同目录的其他内容。恢复非空配置时不应保留空账号标记。恢复旧版需配套使用旧服务文件及适用的环境文件。
4. 确认文件与原状态一致后，systemd 需执行 `systemctl daemon-reload`。将 `socks.pending` 移到私有备份目录留档，再按记录恢复服务和开机设置。首次安装前若没有托管服务，请先确认未留下进程或同名接管文件。恢复后应再次核对监听和账号认证。

## 验证

```sh
sh -n install_gost_socks5.sh
python3 -B -m unittest discover -s tests -v
```

测试使用 Python 3.7+ 和临时目录，模拟下载、初始化系统和服务状态。GitHub Actions 的 Linux compatibility 在 `feat/socks5-manager` 分支更新脚本、测试或工作流时运行，保留手动入口。在 Debian 12、Ubuntu 24.04、Alpine 3.22 和 Rocky Linux 9 容器中检查脚本与单元测试。单独的认证任务核验固定版本的 Linux 发行包后，在断开外部网络的非特权容器中运行 GOST。实际开机恢复和长时间运行仍需目标系统实测。

可选的 `python3 -B tests/live_gost.py /path/to/gost` 使用已核验、获准运行的本地程序，临时监听两个 IPv4 回环端口，以示例账号验证登录、跨端口隔离、改密、删除和本机双向转发。测试不会向外部地址发起代理连接。
