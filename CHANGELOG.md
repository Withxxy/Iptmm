# 更新日志

版本号与 `iptmm.sh` 顶部的 `VERSION` 一致。

## [1.0.3]

- **全局拦截本机 SSH 端口防远程失联**：在交互添加/修改及 `apply`、`sync`、`reload` 全入口自动识别本机 `sshd` / `ssh.socket` 监听端口与当前 `$SSH_CONNECTION` 会话端口；发现规则劫持本机 SSH TCP 端口时默认硬拦截拒绝挂载（不影响其他业务端口或纯 UDP，确需覆盖可显式加 `--allow-ssh-port`）。
- **`sysctl` 原值快照与容器安全回滚**：调整 `apply_config` 为内核规则挂载成功后再写入 `sysctl`（失败零污染）；首次修改前按条目记录原始值至 `/etc/iptmm/.sysctl-orig`，清空规则或卸载时自动恢复原值，且在检测到本机存在 Docker / WireGuard / Tailscale 等转发网卡时自动保留 `ip_forward` 防容器断网。
- **隔离运行目录、拦截元数据地址与脱敏加固**：状态与锁文件统一迁入 `0700` 权限的 `/run/iptmm/`（彻底移除 `/tmp` 回退），`systemd` 服务补充 `UMask=0077`；配置校验与域名解析后双重拦截 `169.254.169.254` 等云实例 Metadata 地址；脱敏规则覆盖 `api_key`、`access_token`、`client_secret`、`private_key`、`authorization` 等键名；旧系统 `pip` 兜底安装 `tomli==2.0.2` 强制校验官方 SHA256。

## [1.0.2]

- **每日 `04:30` 自动更新改为默认关闭**：不再在安装或启动时默认开启后台 root 自更新，降低上游账号失守时的供应链风险；仍可通过菜单 `22` 或 `iptmm auto-update on|off|status` 按需手动启停。
- **优先从本机路由与网卡直读全局公网 IP**：查看规则与排障时优先通过 `ip route get` 与 `ip addr show scope global` 本地提取全局单播 IPv4 / IPv6（零外部网络请求），仅在纯内网/NAT 机器上回退外部查询，并支持 `IPTMM_NO_EXT_IP=1` 完全禁用第三方 IP 探测服务。
- **AI 排障摘要默认自动脱敏**：菜单 `10` 与 `iptmm diag` 默认掩码公网 IPv4、公网 IPv6、转发域名及敏感凭据（保留回环地址、`sysctl` 键名与配置文件路径），支持交互选择或 `iptmm diag --raw` 输出未脱敏原文。
- **清理示例地址与锁定 Action 供应链**：文档与 `--self-test` 用例全面替换为 RFC 5737 / RFC 3849 文档专用保留地址；`.github/workflows/update-sha256.yml` 锁定 `actions/checkout` 完整提交哈希。

## [1.0.1]

- **零断流临时链原子切换与未改动规则保计数**：重构为临时链 `IPTMM_*_S` 构建 + `-c <包数> <字节>` 按规则五元组继承历史计数 + 父链首位挂载后卸旧链并 `-E` 原子改名；单条规则增删改或 DDNS IP 变动时，其余未改动规则的流量统计完整保留且切换全程零断流。
- **并发总限时 DNS 解析与 `flock` 防重入锁**：多条域名规则改为并发解析（单域名 5 秒超时 + 全局 15 秒总截止时间），配合 `/run/iptmm.lock` 互斥锁与 `TimeoutStartSec=45`，防止多条异常域名叠加阻塞定时任务。
- **新增 `.sha256` 完整性校验与细节自愈**：核验 `iptmm.sh.sha256`（含绕过 CDN 缓存重试与第三方代理防静默覆盖）；`IPTMM_OUT` 纳入自愈巡检；补充 `[::]` 仅处理 IPv6 提示；清理全部 `shellcheck` 告警并随附 GitHub Action 自动同步更新 `iptmm.sh.sha256`。

## [1.0.0]

- 首发版本：基于 `iptables` / `ip6tables` 独立自定义链（`IPTMM_PRE`、`IPTMM_OUT`、`IPTMM_POST`、`IPTMM_FWD`、`IPTMM_IN`）实现内核端口转发，全程 `-w` 锁保护、`--dst-type LOCAL` 防误劫持容器出站流量、`POSTROUTING` 限定 `--ctstate DNAT`，并在 Docker 重启抢占 `FORWARD` 首位时支持无损顺位自愈。
- 使用 `/etc/iptmm/config.toml` 作为唯一数据源，支持内存预检与原子写盘、自动备份与无损回滚、配置级与交互级多 IP / 同端口 TCP/UDP 协议拆分冲突检测、规则暂停/恢复与 Base64 注释命名。
- 自动检测并拦截跨协议栈配置（如 `v6 -> v4`），兼容同机端口跳跃与回环转发（含 `route_localnet` 按需启停与防伪造包丢弃保护）。
- 支持域名目标解析与每 5 分钟容错 DDNS 同步、基于 `IPTMM_FWD + IPTMM_IN` 的双向真实字节流量统计、`sysctl` 持久化（含 `accept_ra = 2` 防断网保护）、每日 `04:30` 自动更新、AI 排障摘要与 `--self-test` 自检。
