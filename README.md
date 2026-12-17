# Mihomo 管理工具

Mihomo（Clash Meta）自动部署与管理工具。支持一行命令在线安装，并通过统一的 `mihomo-manage` 交互式入口管理安装、更新订阅、修改配置、定时更新和卸载。

## 一行命令安装

### Linux（Debian / Ubuntu / Kali，systemd，amd64 / arm64）

```bash
apt update && apt install -y curl ca-certificates && bash <(curl -Ls https://raw.githubusercontent.com/pursork/mihomo-manage/main/install.sh)
```

如果 GitHub 无法直连，可使用 gh-proxy 源：

```bash
apt update && apt install -y curl ca-certificates && bash <(curl -Ls https://gh-proxy.com/https://raw.githubusercontent.com/pursork/mihomo-manage/main/install.sh)
```

### Windows（Windows 10 / 11，PowerShell 5.1，amd64）

以管理员身份打开 PowerShell：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/pursork/mihomo-manage/main/install.ps1 | iex"
```

如果 GitHub 无法直连，可使用 gh-proxy 源：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://gh-proxy.com/https://raw.githubusercontent.com/pursork/mihomo-manage/main/install.ps1 | iex"
```

一行命令会安装 `mihomo-manage` 管理器，并进入交互式安装流程：按提示输入订阅链接、Web 管理密钥、认证信息、UI 目录名称，以及可选扩展配置（端口 / TUN / DNS）。

> 脚本内的资源下载默认直连 GitHub，失败或超时后自动切换 `https://gh-proxy.com/`。
> 可通过环境变量 `MIHOMO_GH_PROXY` 覆盖代理前缀，设为空字符串可禁用代理。

## 管理命令

安装完成后，新开终端运行：

```bash
sudo mihomo-manage      # Linux
```

```powershell
mihomo-manage           # Windows（自动提权）
```

### 菜单选项

| 选项 | 功能 |
|------|------|
| 1 | 安装 / 重新安装 Mihomo 服务（自动在线下载内核、Geo 数据、Web UI、NSSM） |
| 2 | 检查服务状态并按需显示 Web UI 地址 |
| 3 | 卸载服务（可选择保留管理器，或彻底卸载管理器） |
| 4 | 更新订阅（默认使用已保存的订阅链接，可输入新链接） |
| 5 | 修改配置变量（secret / auth / UI / external-controller / external-ui / 端口 / TUN / DNS） |
| 6 | 订阅自动更新设置（关闭 / 每天 / 每 12 小时 / 每周） |
| 7 | 订阅请求设置（HWID 开关 / 手动 HWID / User-Agent / 测试拉取） |
| 0 | 退出 |

### 可靠性设计

- 更新订阅或修改配置前，先用 Mihomo 内核执行配置校验（`mihomo -t`），校验失败不会改动现有配置。
- 修改配置前自动备份 `config.yaml`、`subscription.yaml`、`user-settings.json` 到 `conf/backups/`，保留最近 5 份。
- 写入或重启失败时自动回滚到旧配置并重启旧服务。
- 订阅链接持久化保存在 `user-settings.json`，更新订阅无需重复输入。
- 定时更新失败不会影响正在运行的服务，日志写入：
  - Linux：`/var/log/mihomo-manage/sub-update.log`
  - Windows：`C:\ProgramData\mihomo-manage\logs\sub-update.log`
- Linux 安装目录、配置和备份由 root 独占访问；Windows 安装目录使用 `icacls` 限制为 `SYSTEM` 与 `Administrators`。
- 卸载服务后管理器仍保留，可随时运行 `mihomo-manage` 重新安装；选择“彻底卸载”才会删除管理器、计划任务、状态与日志。

## 默认路径与服务

| 项目 | Linux | Windows |
|------|-------|---------|
| 安装目录 | `/opt/mihomo`（可配置） | `C:\mihomo`（隐藏 + 系统属性，可配置） |
| 配置目录 | `/opt/mihomo/conf` | `C:\mihomo\conf` |
| 服务名称 | `system-secure` | `System-Secure` |
| 服务描述 | `Better Secure System.` | `Better Secure System.` |
| 启动方式 | systemd，网络就绪后自启 | NSSM，延时自启动 |
| 管理器目录 | `/usr/local/lib/mihomo-manage` | `C:\ProgramData\mihomo-manage` |
| 管理器入口 | `/usr/local/bin/mihomo-manage` | `%ProgramData%\mihomo-manage\mihomo-manage.cmd` |

### 自定义服务名与安装目录

安装时可使用环境变量覆盖默认值，配置完成后会保存供后续管理命令使用：

- Linux：`MIHOMO_SERVICE_NAME`、`MIHOMO_TARGET_DIR`
- Windows：`MIHOMO_SERVICE_NAME`、`MIHOMO_TARGET_DIR`

## 配置文件说明

| 文件 | 内容 |
|------|------|
| `config.yaml` | 控制块 + 订阅内容（最终配置，每次组装生成） |
| `subscription.yaml` | 订阅原文（不含控制块） |
| `user-settings.json` | 用户配置持久化（订阅链接、secret、auth、UI 名称、external-controller、external-ui、端口/TUN/DNS、自动更新频率等） |
| `backups/` | 自动备份（保留最近 5 份） |

控制块支持的扩展配置项：`mixed-port`、`allow-lan`、`ipv6`、`tun.enable`、`tun.stack`、`tun.device`、`tun.auto-route`、`dns.enable`、`dns.listen`、`dns.nameserver`、`dns.fallback`。

### Web 管理面板（external-controller / external-ui）

- `external-ui` 默认 `ui`，作为配置目录下的 UI 基础目录；实际 UI 文件位于 `<external-ui>/<external-ui-name>`，控制块会自动合并为 `external-ui: "ui/<external-ui-name>"`（不再单独写 `external-ui-name`，避免 Mihomo 下载路径二次拼接）。
- Web UI 的 HTTP 路由固定挂载在 `/ui`，与目录名无关：例如 `external-controller: 127.0.0.1:19090`、`external-ui-name: RK` 时，访问地址是 `http://127.0.0.1:19090/ui/`，而不是 `/rk/`。
- `external-controller` 默认 `127.0.0.1:9090`，可自定义端口（仅输入端口如 `9091` 会自动补全为 `127.0.0.1:9091`），留空 / `-` / `off` 可关闭。
- 启用前会检测目标端口是否被占用：若被其他进程占用会拒绝保存并提示占用进程；若仅被当前 Mihomo 服务自身占用（更新其他配置）则允许。
- 启用后访问 `http://<external-controller>/ui/`，密钥为 `secret`（例如默认 `http://127.0.0.1:9090/ui/`）。

### HWID 订阅兼容（Remnawave / 3x-ui）

部分面板开启 HWID 设备限制后要求订阅请求携带设备标识，否则返回 404 或空配置。管理器提供选项 7 `订阅请求设置（HWID / User-Agent）`：

- **HWID 默认关闭**；安装时会询问是否开启，也可在选项 7 中随时开关。
- 开启后请求头发送：
  - `x-hwid`：默认按 FlClashX 兼容算法生成（Windows 基于 `MachineGuid`，Linux 基于 `machine-id`，取 SHA-256 前 16 位大写十六进制），同一台机器结果稳定。
  - `x-device-os`、`x-ver-os`、`x-device-model`。
- **手动 HWID 覆盖**：可在选项 7 中填写固定 HWID（10~64 位，仅允许字母、数字、`=`、`-`；输入 `-` 恢复自动生成），用于服务商要求的设备绑定。
- **User-Agent**：内置预设 `FlClashX/0.5.12`（默认），支持自定义或恢复预设。
- 选项 7 提供“测试拉取订阅”，成功时显示 HTTP 状态、内容大小、当前发送的 HWID 与服务端 `x-hwid-active` 状态。
- 服务端返回 `x-hwid-not-supported`、`x-hwid-max-devices-reached`、`x-hwid-limit` 或 HTTP 403/404 时会给出明确提示并保留现有配置，不会覆盖可用订阅。
- 关闭 HWID 时不发送 `x-hwid` 等设备请求头。

## 开发与仓库结构

```text
mihomo-manage/
├── install.sh          # Linux 一行安装 bootstrap
├── install.ps1         # Windows 一行安装 bootstrap
├── mihomo-manage.sh    # Linux 管理器
├── mihomo-manage.ps1   # Windows 管理器
├── VERSION
├── README.md
├── LICENSE
└── .gitignore
```

> 仓库仅包含脚本与文档，不包含二进制内核、Geo 数据、Web UI 和 NSSM，均在安装时按固定版本在线下载。

## 许可证

MIT
