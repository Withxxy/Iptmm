# Iptmm

基于 `iptables` / `ip6tables` 独立链（`IPTMM_*`）的交互式内核端口转发管理工具。结构与体验对齐 [Realmm](https://github.com/Withxxy/Realmm)，适合高吞吐、零用户态开销的同协议栈（`IPv4 -> IPv4` / `IPv6 -> IPv6`）端口转发场景。

```text
================================================
                 Iptmm 1.0.3
================================================
 引擎：iptables / ip6tables（独立链 IPTMM_*）
 状态：规则已挂载    管理器：systemd    启用：2 条 / 暂停：0 条
 配置：/etc/iptmm/config.toml
 快捷命令：iptmm
------------------------------------------------
【规则管理】
  1) 查看规则与流量统计       2) 添加转发规则
  3) 修改转发规则             4) 规则改名
...
```

## 特性

- **不破坏宿主机与 Docker 防火墙（零断流原子切换）**：所有规则隔离在自定义链 `IPTMM_PRE`、`IPTMM_OUT`、`IPTMM_POST`、`IPTMM_FWD`、`IPTMM_IN`，全程携带 `-w` 与 `flock` 锁保护；更新规则时先构建临时链、继承未变规则流量计数并挂载首位后再卸除旧链原子改名，全程零空窗；`iptmm sync` 在 Docker 重启抢占顺位时自动无损提回首位。
- **支持 IPv4 / IPv6 与同机端口跳跃**：自动按规则族挂载至 `iptables`（`v4 -> v4`）与 `ip6tables`（`v6 -> v6`）。注意：内核 `ip6tables` 中监听 `[::]` **仅处理 IPv6 流量**（不同于 `Realmm` 双栈兼听 IPv4），如需同时转发 IPv4 请另加一条 `0.0.0.0` 规则；跨协议栈（如 `v6 -> v4`）请改用 `Realmm`。
- **自动管理内核 `sysctl`**：应用规则时自动写入 `/etc/sysctl.d/99-iptmm.conf`（按需开启 `ip_forward` / `route_localnet`，启用 IPv6 转发时同步配置 `accept_ra = 2`，防止 SLAAC IPv6 默认路由过期丢失）。
- **域名目标解析与容错 DDNS 同步**：支持填写 `域名:端口`（含 5 秒解析超时与 `flock` 防重入锁），支持菜单 7 / `iptmm sync` 增量热同步（单条规则变更或 DDNS IP 刷新时，其余未改动规则的流量计数完整保留；临时解析失败自动回退上次缓存 IP），也可开启每 5 分钟自动 DDNS 同步（菜单 23）。
- **内核全路径真实流量统计与零外联取地址**：菜单 1 汇总 `IPTMM_FWD`（远程转发双向流量）与 `IPTMM_IN`（同机端口跳跃流量）的精确字节数；本机入口地址优先从路由与网卡直读全局公网 IP（仅在 NAT 机无全局公网 IP 且未设 `IPTMM_NO_EXT_IP=1` 时才查询外部接口）；菜单 10 / `iptmm diag` 默认自动脱敏公网 IP 与域名。
- **开机自启与回滚保护**：通过 `iptmm.service`（`After=docker.service`）保证重启后自动重挂，每次改配置自动备份，应用失败自动回滚。
- **自更新与按需每日自动更新（含 `.sha256` 校验）**：支持手动 `iptmm --update`；每日 `04:30` 自动更新**默认关闭**（可通过菜单 22 或 `iptmm auto-update on` 按需开启。提示：开启自动更新代表信任上游仓库后续提交，自行 Fork 使用时请务必为 GitHub 账号开启 2FA / Passkey），更新前核验 `iptmm.sh.sha256` 与语法（配置第三方 `IPTMM_GH_PROXY` 且无法直连官方源核验时跳过后台静默覆盖）。

## 安装

```bash
curl -fL --retry 3 -o /usr/local/bin/iptmm \
  https://raw.githubusercontent.com/Withxxy/Iptmm/main/iptmm.sh \
  && chmod 755 /usr/local/bin/iptmm && iptmm
```

> 想先校验 SHA256 与语法再安装（可选）：
> ```bash
> curl -fLO https://raw.githubusercontent.com/Withxxy/Iptmm/main/iptmm.sh \
>   && curl -fLO https://raw.githubusercontent.com/Withxxy/Iptmm/main/iptmm.sh.sha256 \
>   && sha256sum -c iptmm.sh.sha256 && bash -n iptmm.sh \
>   && install -m 755 iptmm.sh /usr/local/bin/iptmm && rm -f iptmm.sh iptmm.sh.sha256 && iptmm
> ```

## 菜单说明

| 编号 | 功能 |
|---|---|
| 1 | 查看规则、入口地址与内核实时流量统计 |
| 2 | 添加转发规则（支持随机端口、单端口补全、TCP/UDP/Both） |
| 3 | 修改转发规则（名称、监听、目标、协议） |
| 4 | 规则改名 |
| 5 | 暂停 / 恢复单条规则 |
| 6 | 删除转发规则 |
| 7 | 刷新域名目标 / 增量热同步 |
| 8 | 综合连通性测试（内核参数、链挂载、目标 TCP 耗时与 Ping） |
| 9 | 服务与内核规则状态 |
| 10 | 生成 AI 排障摘要 |
| 11 | 仅清空运行时内核规则（保留配置） |
| 12 / 13 | 查看 / 编辑完整 `/etc/iptmm/config.toml` |
| 14 / 15 | 导入 / 导出配置 |
| 16 / 17 | 校验并应用配置 / 从配置备份恢复 |
| 18 | 检查 / 安装系统依赖（python3、iptables、iproute2） |
| 19 / 20 / 21 | 写入开机自启并应用 / 停用清除 / 强制重载规则与 sysctl |
| 22 | 更新脚本 / 每日 `04:30` 自动更新开关与日志 |
| 23 | DDNS 每 5 分钟定时热同步开关 |
| 24 | 卸载 iptmm 服务与清理内核规则 |

## 命令行子命令

```bash
iptmm list                  # 查看规则与流量统计
iptmm status                # 查看服务、sysctl 与内核规则
iptmm test                  # 运行综合连通性测试
iptmm apply                 # 校验并应用 config.toml
iptmm sync                  # 重新解析域名目标并增量热同步
iptmm reload                # 强制完整重建 IPTMM_* 链并刷新 sysctl
iptmm clear-runtime         # 清空运行时 IPTMM_* 链
iptmm diag                  # 输出 AI 排障摘要
iptmm auto-update on|off|status
iptmm --update / --self-test / --version / --help
```
