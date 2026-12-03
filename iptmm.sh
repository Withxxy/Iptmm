#!/usr/bin/env bash
# Iptmm - 基于 iptables / ip6tables 独立链的内核端口转发管理脚本
# 配置唯一数据源：/etc/iptmm/config.toml
# 所有规则挂载于独立链 IPTMM_*，不冲刷宿主机或 Docker 原有防火墙规则。

VERSION="1.0.3"
umask 077

RULE_DIR="/etc/iptmm"
CONF="$RULE_DIR/config.toml"
BACKUP_DIR="$RULE_DIR/backups"
MANAGER="/usr/local/bin/iptmm"
SYSCTL_FILE="/etc/sysctl.d/99-iptmm.conf"
SYSCTL_SNAPSHOT="$RULE_DIR/.sysctl-orig"
SCRIPT_URL="${IPTMM_SCRIPT_URL:-https://raw.githubusercontent.com/Withxxy/Iptmm/main/iptmm.sh}"
IPTMM_GH_PROXY="${IPTMM_GH_PROXY:-}"
IPTMM_NO_EXT_IP="${IPTMM_NO_EXT_IP:-0}"

AUTO_UPDATE_TIME="04:30"
AUTO_UPDATE_ENV="$RULE_DIR/auto-update.env"
AUTO_UPDATE_LOG="/var/log/iptmm-update.log"
AUTO_UPDATE_SERVICE="/etc/systemd/system/iptmm-update.service"
AUTO_UPDATE_TIMER="/etc/systemd/system/iptmm-update.timer"
AUTO_UPDATE_CRON_TAG="# iptmm-auto-update"
DDNS_SERVICE="/etc/systemd/system/iptmm-ddns.service"
DDNS_TIMER="/etc/systemd/system/iptmm-ddns.timer"
DDNS_CRON_TAG="# iptmm-ddns-sync"
RUNTIME_STOPPED="$RULE_DIR/.runtime-stopped"
DNS_CACHE="$RULE_DIR/.dns-cache.json"

INIT=""
V4=""
V6=""
IPS_DONE=""
IPS_FALLBACK=0
CFG_MANAGE_SYSCTL="true"

declare -a EP_NAMES=() EP_LISTENS=() EP_REMOTES=() EP_PROTOS=() EP_FIELDS=() PAUSED_NAMES=() PAUSED_LISTENS=() PAUSED_REMOTES=() PAUSED_PROTOS=() PAUSED_FIELDS=()

R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; B=$'\033[36m'; W=$'\033[1m'; N=$'\033[0m'

ok()   { printf '%s✔ %s%s\n' "$G" "$*" "$N"; }
err()  { printf '%s✘ %s%s\n' "$R" "$*" "$N"; }
warn() { printf '%s! %s%s\n' "$Y" "$*" "$N"; }
pause() { echo; read -r -p "按回车返回菜单..." _ || exit 0; }

gh_url() {
  local url="$1"
  if [[ -n "$IPTMM_GH_PROXY" ]] && [[ "$url" == https://github.com/* || "$url" == https://raw.githubusercontent.com/* ]]; then
    printf '%s/%s' "${IPTMM_GH_PROXY%/}" "$url"
  else
    printf '%s' "$url"
  fi
}

show_usage() {
  cat <<USAGE
Iptmm $VERSION - 基于 iptables / ip6tables 独立链的内核端口转发管理工具

用法：iptmm [子命令]
  (无参数)      打开交互式管理菜单
  list          查看转发规则、入口地址与内核流量统计
  status        查看服务状态、sysctl 内核参数与 IPTMM_* 链规则
  test          运行综合连通性测试（内核参数 / 链挂载 / 目标 TCP / Ping）
  apply         校验 /etc/iptmm/config.toml 并应用到内核防火墙与 sysctl（可加 --allow-ssh-port）
  sync          重新解析域名目标并增量热同步内核转发规则
  reload        强制完整重建 IPTMM_* 内核链并刷新 sysctl（可加 --allow-ssh-port）
  clear-runtime 仅清理运行时 IPTMM_* 内核规则（保留 config.toml）
  diag          生成适合复制给 AI 的排障诊断摘要（默认自动脱敏，加 --raw 输出原文）
  auto-update   管理每日 04:30 自动更新（默认关闭；on / off / status）
  --update      检查并更新 iptmm 脚本本身
  --update-auto 非交互自动更新（供定时任务每日 04:30 调用）
  --self-test   运行内置自检（无需 root）
  --version     显示脚本版本
  --help        显示此帮助

环境变量：
  IPTMM_GH_PROXY=https://gh-proxy.com   可选 GitHub 下载加速前缀
  IPTMM_NO_EXT_IP=1                     仅从本机网卡读取地址，不向外部接口查询公网 IP
USAGE
}

case "${1:-}" in
  --help|-h|help|--version|-v|--self-test)
    INIT="systemd"
    ;;
  *)
    if [[ "$(id -u)" != "0" ]]; then
      echo "请使用 root 用户运行：sudo bash iptmm.sh"
      exit 1
    fi
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      INIT="systemd"
    elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
      INIT="openrc"
    else
      echo "未识别服务管理器：目前支持 systemd 和 OpenRC。"
      exit 1
    fi
    mkdir -p "$RULE_DIR" "$BACKUP_DIR"
    chmod 700 "$RULE_DIR" "$BACKUP_DIR" 2>/dev/null || true
    ;;
esac

# ---------- Manager self-install / auto-update ----------
download_file() {
  local url="$1" output="$2" no_cache="${3:-0}"
  if command -v curl >/dev/null 2>&1; then
    if (( no_cache )); then
      curl -fLsS --retry 2 --connect-timeout 10 --max-time 180 -H 'Cache-Control: no-cache' -H 'Pragma: no-cache' -o "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    else
      curl -fLsS --retry 2 --connect-timeout 10 --max-time 180 -o "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    fi
  fi
  if command -v wget >/dev/null 2>&1; then
    if (( no_cache )); then
      wget -q --no-cache --tries=2 --timeout=20 -O "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    else
      wget -q --tries=2 --timeout=20 -O "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    fi
  fi
  return 1
}

download_file_quick() {
  local url="$1" output="$2" no_cache="${3:-0}"
  if [[ "$url" == file://* ]]; then
    cp "${url#file://}" "$output" 2>/dev/null && [[ -s "$output" ]] && return 0
    return 1
  fi
  if command -v curl >/dev/null 2>&1; then
    if (( no_cache )); then
      curl -fLsS --retry 1 --connect-timeout 5 --max-time 12 -H 'Cache-Control: no-cache' -H 'Pragma: no-cache' -o "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    else
      curl -fLsS --retry 1 --connect-timeout 5 --max-time 12 -o "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    fi
  fi
  if command -v wget >/dev/null 2>&1; then
    if (( no_cache )); then
      wget -q --no-cache --tries=1 --timeout=8 -O "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    else
      wget -q --tries=1 --timeout=8 -O "$output" "$url" 2>/dev/null && [[ -s "$output" ]] && return 0
    fi
  fi
  return 1
}

cache_bust_url() {
  local u="$1" ts="$2"
  if [[ "$u" == http*://* ]]; then
    if [[ "$u" == *\?* ]]; then printf '%s&cb=%s' "$u" "$ts"; else printf '%s?cb=%s' "$u" "$ts"; fi
  else
    printf '%s' "$u"
  fi
}

file_sha256() {
  local target="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$target" 2>/dev/null | awk '{print tolower($1); exit}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$target" 2>/dev/null | awk '{print tolower($1); exit}'
  else
    python3 - "$target" <<'PY' 2>/dev/null
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(65536), b""):
        h.update(chunk)
print(h.hexdigest().lower())
PY
  fi
}

# 返回码：0=校验通过，1=校验失败，2=自动更新模式下因使用第三方代理且无法直连官方校验源而安全跳过
verify_script_sha256() {
  local file_path="$1" auto_mode="${2:-0}" sha_url="${3:-${SCRIPT_URL}.sha256}" no_cache="${4:-0}" quiet_err="${5:-0}"
  local sha_tmp expected actual via_proxy=0
  sha_tmp="$(mktemp /tmp/iptmm-sha256.XXXXXX 2>/dev/null)" || return 1
  if ! download_file_quick "$sha_url" "$sha_tmp" "$no_cache"; then
    if [[ -n "$IPTMM_GH_PROXY" ]]; then
      if (( auto_mode )); then
        rm -f "$sha_tmp"
        return 2
      fi
      if download_file_quick "$(gh_url "$sha_url")" "$sha_tmp" "$no_cache"; then
        via_proxy=1
      else
        (( ! quiet_err )) && err "无法获取脚本 .sha256 校验文件（$sha_url）"
        rm -f "$sha_tmp"
        return 1
      fi
    else
      if (( ! quiet_err )); then
        (( auto_mode )) && log_auto_update "失败：无法获取官方 .sha256 校验文件（$sha_url）" || err "无法获取官方 .sha256 校验文件（$sha_url）"
      fi
      rm -f "$sha_tmp"
      return 1
    fi
  fi
  expected="$(awk '{print tolower($1); exit}' "$sha_tmp" | tr -d '\r')"
  rm -f "$sha_tmp"
  if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    if (( ! quiet_err )); then
      (( auto_mode )) && log_auto_update "失败：.sha256 校验文件格式无效" || err ".sha256 校验文件格式无效"
    fi
    return 1
  fi
  actual="$(file_sha256 "$file_path")"
  if [[ "$actual" != "$expected" ]]; then
    if (( ! quiet_err )); then
      (( auto_mode )) && log_auto_update "失败：脚本 SHA256 校验不匹配（期望 ${expected:0:12}... 实际 ${actual:0:12}...）" || err "脚本 SHA256 校验不匹配（期望 ${expected:0:12}... 实际 ${actual:0:12}...），已拒绝替换"
    fi
    return 1
  fi
  if (( ! auto_mode && via_proxy )); then
    warn "注意：脚本与 .sha256 均通过第三方代理（IPTMM_GH_PROXY）获取，请确认代理可信。"
  fi
  return 0
}

rotate_backups() {
  local pattern="$1" keep="$2"
  [[ -d "$BACKUP_DIR" ]] || return 0
  python3 - "$BACKUP_DIR" "$pattern" "$keep" <<'PY' >/dev/null 2>&1 || true
import glob, os, sys
bdir, pattern, keep = sys.argv[1], sys.argv[2], int(sys.argv[3])
files = sorted(glob.glob(os.path.join(bdir, pattern)), key=os.path.getmtime, reverse=True)
for old in files[keep:]:
    try:
        os.unlink(old)
    except OSError:
        pass
PY
}

install_manager() {
  local src resolved tmp fetch_url
  src="${BASH_SOURCE[0]:-$0}"

  if [[ -f "$src" && "$src" != /dev/fd/* && "$src" != /proc/* && "$src" != /dev/stdin ]]; then
    resolved="$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")"
    if [[ "$resolved" != "$MANAGER" ]]; then
      if install -m 755 "$resolved" "$MANAGER" 2>/dev/null; then
        ok "管理命令已同步：以后输入 iptmm 即可启动"
      else
        warn "无法写入 $MANAGER；不影响本次运行"
      fi
    fi
    return 0
  fi

  tmp="$(mktemp 2>/dev/null)" || return 1
  fetch_url="$(gh_url "$SCRIPT_URL")"
  if download_file "$fetch_url" "$tmp" && verify_script_sha256 "$tmp" 0 && bash -n "$tmp" >/dev/null 2>&1; then
    if install -m 755 "$tmp" "$MANAGER" 2>/dev/null; then
      ok "已同步 iptmm 快捷命令（SHA256 校验通过）"
    else
      warn "无法写入 $MANAGER；不影响本次运行"
    fi
  else
    warn "无法同步或校验快捷命令；不影响本次运行"
  fi
  rm -f "$tmp"
}

log_auto_update() {
  local line
  line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  if [[ ! -f "$AUTO_UPDATE_LOG" ]]; then
    : > "$AUTO_UPDATE_LOG" 2>/dev/null || return 0
    chmod 600 "$AUTO_UPDATE_LOG" 2>/dev/null || true
  fi
  printf '%s\n' "$line" >> "$AUTO_UPDATE_LOG" 2>/dev/null || return 0
  local sz
  sz="$(wc -c < "$AUTO_UPDATE_LOG" 2>/dev/null || echo 0)"
  if (( sz > 204800 )); then
    local tmp
    tmp="$(mktemp /var/log/.iptmm-autolog.XXXXXX 2>/dev/null)" || return 0
    chmod 600 "$tmp" 2>/dev/null || true
    tail -n 500 "$AUTO_UPDATE_LOG" > "$tmp" 2>/dev/null && mv -f "$tmp" "$AUTO_UPDATE_LOG" 2>/dev/null || rm -f "$tmp"
  fi
}

load_auto_update_env() {
  [[ -r "$AUTO_UPDATE_ENV" ]] || return 0
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in
      IPTMM_GH_PROXY) [[ -z "${IPTMM_GH_PROXY:-}" ]] && IPTMM_GH_PROXY="$val" ;;
      IPTMM_SCRIPT_URL)
        if [[ "$SCRIPT_URL" == "https://raw.githubusercontent.com/Withxxy/Iptmm/main/iptmm.sh" && -n "$val" ]]; then
          SCRIPT_URL="$val"
        fi
        ;;
    esac
  done < "$AUTO_UPDATE_ENV"
}

save_auto_update_env() {
  local tmp
  tmp="$(mktemp "$RULE_DIR/auto-update.XXXXXX")" || return 1
  {
    printf '# Iptmm 自动更新环境变量（由 iptmm 管理）\n'
    [[ -n "${IPTMM_GH_PROXY:-}" ]] && printf 'IPTMM_GH_PROXY=%s\n' "$IPTMM_GH_PROXY"
    if [[ "$SCRIPT_URL" != "https://raw.githubusercontent.com/Withxxy/Iptmm/main/iptmm.sh" ]]; then
      printf 'IPTMM_SCRIPT_URL=%s\n' "$SCRIPT_URL"
    fi
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$AUTO_UPDATE_ENV"
}

auto_update_enabled() {
  if [[ "$INIT" == "systemd" ]]; then
    [[ -f "$AUTO_UPDATE_TIMER" ]] && systemctl is-enabled --quiet iptmm-update.timer 2>/dev/null
  else
    [[ -f /etc/cron.d/iptmm-update ]] || { command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -Fq "$AUTO_UPDATE_CRON_TAG"; }
  fi
}

enable_auto_update() {
  local quiet="${1:-0}"
  [[ -x "$MANAGER" ]] || install_manager >/dev/null 2>&1 || true
  save_auto_update_env || { (( ! quiet )) && err "写入自动更新环境配置失败"; return 1; }
  if [[ "$INIT" == "systemd" ]]; then
    local tmp_svc tmp_tmr
    tmp_svc="$(mktemp /etc/systemd/system/iptmm-update.service.XXXXXX)" || return 1
    cat > "$tmp_svc" <<SERVICE
[Unit]
Description=Iptmm Auto Update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
UMask=0077
TimeoutStartSec=180
EnvironmentFile=-$AUTO_UPDATE_ENV
ExecStart=$MANAGER --update-auto
SERVICE
    chmod 644 "$tmp_svc"
    mv -f "$tmp_svc" "$AUTO_UPDATE_SERVICE" || { rm -f "$tmp_svc"; return 1; }

    tmp_tmr="$(mktemp /etc/systemd/system/iptmm-update.timer.XXXXXX)" || return 1
    cat > "$tmp_tmr" <<TIMER
[Unit]
Description=Daily Auto Update for Iptmm ($AUTO_UPDATE_TIME)

[Timer]
OnCalendar=*-*-* ${AUTO_UPDATE_TIME}:00
AccuracySec=1min
Persistent=true

[Install]
WantedBy=timers.target
TIMER
    chmod 644 "$tmp_tmr"
    mv -f "$tmp_tmr" "$AUTO_UPDATE_TIMER" || { rm -f "$tmp_tmr"; return 1; }

    systemctl daemon-reload
    systemctl enable --now iptmm-update.timer >/dev/null 2>&1 || true
  else
    local cron_cmd="$MANAGER --update-auto >/dev/null 2>&1"
    if [[ -d /etc/cron.d ]]; then
      local tmp_cron
      tmp_cron="$(mktemp /etc/cron.d/iptmm-update.XXXXXX)" || return 1
      printf 'SHELL=/bin/sh\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n30 4 * * * root %s %s\n' "$cron_cmd" "$AUTO_UPDATE_CRON_TAG" > "$tmp_cron"
      chmod 644 "$tmp_cron"
      mv -f "$tmp_cron" /etc/cron.d/iptmm-update || { rm -f "$tmp_cron"; return 1; }
    elif command -v crontab >/dev/null 2>&1; then
      local cur
      cur="$(crontab -l 2>/dev/null | grep -Fv "$AUTO_UPDATE_CRON_TAG" || true)"
      {
        [[ -n "$cur" ]] && printf '%s\n' "$cur"
        printf '30 4 * * * %s %s\n' "$cron_cmd" "$AUTO_UPDATE_CRON_TAG"
      } | crontab -
    else
      (( ! quiet )) && err "未找到 cron 工具，无法配置每日自动更新"
      return 1
    fi
    if [[ -f /etc/init.d/crond ]]; then
      rc-update add crond default >/dev/null 2>&1 || true
      rc-service crond start >/dev/null 2>&1 || true
    fi
  fi
  if auto_update_enabled; then
    (( ! quiet )) && ok "已开启每日 $AUTO_UPDATE_TIME 自动更新 iptmm"
    return 0
  fi
  (( ! quiet )) && err "开启每日自动更新失败，请检查定时器或 cron 服务"
  return 1
}

disable_auto_update() {
  if [[ "$INIT" == "systemd" ]]; then
    systemctl disable --now iptmm-update.timer >/dev/null 2>&1 || true
    rm -f "$AUTO_UPDATE_TIMER" "$AUTO_UPDATE_SERVICE"
    systemctl daemon-reload
  fi
  rm -f /etc/cron.d/iptmm-update
  if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -Fq "$AUTO_UPDATE_CRON_TAG"; then
    local cur
    cur="$(crontab -l 2>/dev/null | grep -Fv "$AUTO_UPDATE_CRON_TAG" || true)"
    if [[ -n "$cur" ]]; then printf '%s\n' "$cur" | crontab -; else crontab -r >/dev/null 2>&1 || true; fi
  fi
  ok "已关闭每日自动更新 iptmm"
}

show_auto_update_status() {
  echo "自动更新计划：每日 $AUTO_UPDATE_TIME（默认关闭，按需开启）"
  if auto_update_enabled; then ok "状态：已开启"; else warn "状态：未开启"; fi
  if [[ "$INIT" == "systemd" ]]; then
    echo "调度方式：systemd timer（$AUTO_UPDATE_TIMER）"
    systemctl list-timers --all --no-pager iptmm-update.timer 2>/dev/null | sed -n '1,5p' || true
  else
    echo "调度方式：cron"
    [[ -f /etc/cron.d/iptmm-update ]] && cat /etc/cron.d/iptmm-update
  fi
  if [[ -f "$AUTO_UPDATE_LOG" ]]; then
    echo
    echo "--- 最近自动更新日志（$AUTO_UPDATE_LOG）---"
    tail -n 10 "$AUTO_UPDATE_LOG"
  fi
}

update_script() {
  local auto_mode=0
  [[ "${1:-}" == "--auto" ]] && auto_mode=1
  (( auto_mode )) && load_auto_update_env

  local tmp remote_ver stamp backup="" ans fetch_url
  fetch_url="$(gh_url "$SCRIPT_URL")"
  if (( ! auto_mode )); then
    echo "当前脚本版本：$VERSION"
    echo "更新源：$fetch_url"
  fi
  tmp="$(mktemp /tmp/iptmm-update.XXXXXX)" || {
    (( auto_mode )) && log_auto_update "失败：无法创建临时文件" || err "无法创建临时文件"
    return 1
  }
  (( ! auto_mode )) && echo "正在检查更新..."
  if ! download_file "$fetch_url" "$tmp"; then
    (( auto_mode )) && log_auto_update "失败：下载失败（$fetch_url）" || err "下载失败：请检查网络或配置 IPTMM_GH_PROXY；当前脚本未修改"
    rm -f "$tmp"; return 1
  fi
  if ! head -n 1 "$tmp" | grep -q '^#!.*bash' || ! grep -q '^VERSION="' "$tmp"; then
    (( auto_mode )) && log_auto_update "失败：下载内容不是有效的 iptmm 脚本" || err "下载内容不像 iptmm 脚本；当前脚本未修改"
    rm -f "$tmp"; return 1
  fi
  if ! bash -n "$tmp" >/dev/null 2>&1; then
    (( auto_mode )) && log_auto_update "失败：新脚本语法检查未通过" || err "新脚本语法检查未通过，已放弃更新"
    rm -f "$tmp"; return 1
  fi
  local vrc=0 cb_ts
  verify_script_sha256 "$tmp" "$auto_mode" "${SCRIPT_URL}.sha256" 0 1 || vrc=$?
  if (( vrc == 1 )); then
    # 规避 raw.githubusercontent.com 刚发布时的 5 分钟 CDN 边缘缓存不同步窗口，绕过缓存重试一次
    cb_ts="$(date +%s)"
    if download_file "$(cache_bust_url "$fetch_url" "$cb_ts")" "$tmp" 1 \
      && head -n 1 "$tmp" | grep -q '^#!.*bash' \
      && grep -q '^VERSION="' "$tmp" \
      && bash -n "$tmp" >/dev/null 2>&1; then
      vrc=0
      verify_script_sha256 "$tmp" "$auto_mode" "$(cache_bust_url "${SCRIPT_URL}.sha256" "$cb_ts")" 1 0 || vrc=$?
    else
      vrc=0
      verify_script_sha256 "$tmp" "$auto_mode" "${SCRIPT_URL}.sha256" 1 0 || vrc=$?
    fi
  fi
  if (( vrc == 2 )); then
    log_auto_update "安全跳过：已配置 IPTMM_GH_PROXY 且无法直连 GitHub 官方源核验 .sha256，不执行后台静默覆盖（可手动运行 iptmm --update）"
    rm -f "$tmp"; return 0
  elif (( vrc != 0 )); then
    rm -f "$tmp"; return 1
  fi
  remote_ver="$(sed -n 's/^VERSION="\([^"]*\)".*/\1/p' "$tmp" | head -n 1)"
  (( ! auto_mode )) && echo "最新版本：${remote_ver:-未知}"
  if [[ -f "$MANAGER" ]] && cmp -s "$tmp" "$MANAGER"; then
    if (( auto_mode )); then log_auto_update "检查完成：已是最新版本（$VERSION），无需更新"; else ok "已是最新版本，无需更新"; fi
    rm -f "$tmp"; return 0
  fi
  if (( ! auto_mode )); then
    [[ "$remote_ver" == "$VERSION" ]] && warn "版本号相同，但文件内容有差异（可能是小修订）"
    read -r -p "更新到 ${remote_ver:-最新版}？[Y/n] " ans
    case "$ans" in n|N) echo "已取消"; rm -f "$tmp"; return 0 ;; esac
  fi

  stamp="$(date +%Y%m%d-%H%M%S)"
  if [[ -f "$MANAGER" ]]; then
    backup="$BACKUP_DIR/iptmm-script-$stamp"
    cp -p "$MANAGER" "$backup" || {
      (( auto_mode )) && log_auto_update "失败：备份当前脚本失败" || err "备份当前脚本失败"
      rm -f "$tmp"; return 1
    }
    rotate_backups "iptmm-script-*" 10
  fi
  if ! install -m 755 "$tmp" "$MANAGER.new" || ! mv -f "$MANAGER.new" "$MANAGER"; then
    (( auto_mode )) && log_auto_update "失败：写入 $MANAGER 失败" || err "写入 $MANAGER 失败"
    rm -f "$tmp" "$MANAGER.new"; return 1
  fi
  rm -f "$tmp"
  if (( auto_mode )); then
    log_auto_update "自动更新成功：$VERSION -> ${remote_ver:-最新版}（备份：${backup:-无}）"
    return 0
  fi
  ok "脚本已更新为 ${remote_ver:-最新版}"
  [[ -n "$backup" ]] && echo "旧版本备份：$backup"
  echo "提示：内核转发规则不受影响。"
  read -r -p "立即用新版重新启动？[Y/n] " ans
  case "$ans" in n|N) echo "下次输入 iptmm 即为新版"; return 0 ;; esac
  exec "$MANAGER"
}

manage_script_update() {
  local choice state
  if auto_update_enabled; then state="${G}已开启（每日 $AUTO_UPDATE_TIME）${N}"; else state="${Y}已关闭${N}"; fi
  echo "当前版本：$VERSION"
  echo -e "每日自动更新：$state"
  echo
  echo "1) 立即检查并更新 iptmm 脚本"
  echo "2) 开启 / 重置每日 $AUTO_UPDATE_TIME 自动更新"
  echo "3) 关闭每日自动更新"
  echo "4) 查看自动更新状态与日志"
  echo "0) 返回"
  read -r -p '请选择 [0-4]：' choice
  case "$choice" in
    1) update_script ;;
    2) enable_auto_update ;;
    3) disable_auto_update ;;
    4) show_auto_update_status ;;
    0) return ;;
    *) err "无效选项" ;;
  esac
}

# ---------- Dependencies / TOML parser ----------
toml_module_available() {
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - <<'PY' >/dev/null 2>&1
try:
    import tomllib
except ImportError:
    import tomli
PY
}

ensure_toml_parser() {
  if toml_module_available; then return 0; fi
  warn "需要 Python 3.11+ 的 tomllib，或安装 tomli，才能安全解析 TOML。"
  read -r -p "是否尝试安装 Python TOML 解析依赖？[Y/n] " ans
  case "$ans" in n|N) return 1 ;; esac
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq python3 python3-tomli >/dev/null 2>&1 || apt-get install -y -qq python3 >/dev/null 2>&1 || true
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache python3 py3-tomli >/dev/null 2>&1 || apk add --no-cache python3 >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q python3 python3-tomli >/dev/null 2>&1 || dnf install -y -q python3 >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q python3 python3-tomli >/dev/null 2>&1 || yum install -y -q python3 >/dev/null 2>&1 || true
  fi
  if ! toml_module_available && command -v python3 >/dev/null 2>&1 && python3 -m pip --version >/dev/null 2>&1; then
    local req_tmp
    req_tmp="$(mktemp 2>/dev/null)" || req_tmp=""
    if [[ -n "$req_tmp" ]]; then
      cat > "$req_tmp" <<'REQ'
tomli==2.0.2 --hash=sha256:2ebe24485c53d303f690b0ec092806a085f07af5a5aa1464f3931eec36caaa38 --hash=sha256:d46d457a85337051c36524bc5349dd91b1877838e2979ac5ced3e710ed8a60ed
REQ
      python3 -m pip install --quiet --require-hashes --only-binary :all: -r "$req_tmp" >/dev/null 2>&1 \
        || python3 -m pip install --quiet --break-system-packages --require-hashes --only-binary :all: -r "$req_tmp" >/dev/null 2>&1 || true
      rm -f "$req_tmp"
    fi
  fi
  if toml_module_available; then ok "TOML 解析依赖已就绪"; return 0; fi
  err "仍未找到 tomllib/tomli。请安装 Python 3.11+，或执行 pip3 install tomli 后重试。"
  return 1
}

ensure_tools() {
  local missing=()
  command -v python3 >/dev/null 2>&1 || missing+=(python3)
  command -v iptables >/dev/null 2>&1 || missing+=(iptables)
  command -v ip >/dev/null 2>&1 || missing+=(iproute2)
  command -v ss >/dev/null 2>&1 || missing+=(iproute2)
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then missing+=(curl/wget); fi
  if ((${#missing[@]})); then
    warn "缺少依赖：${missing[*]}"
    read -r -p "是否尝试自动安装？[Y/n] " ans
    case "$ans" in n|N) return 1 ;; esac
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq && apt-get install -y python3 iptables iproute2 ca-certificates curl wget
    elif command -v apk >/dev/null 2>&1; then
      apk add --no-cache python3 iptables ip6tables iproute2 ca-certificates curl wget
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y python3 iptables iproute ca-certificates curl wget
    elif command -v yum >/dev/null 2>&1; then
      yum install -y python3 iptables iproute ca-certificates curl wget
    else
      err "无法识别包管理器，请手动安装缺少的依赖"
      return 1
    fi || return 1
  fi
  ensure_toml_parser
}

# ---------- TOML helper ----------
toml_tool() {
  python3 - "$@" <<'PY'
import base64
import ipaddress
import json
import os
import re
import sys
import tempfile

try:
    import tomllib
except ImportError:
    try:
        import tomli as tomllib
    except ImportError:
        print("缺少 tomllib/tomli", file=sys.stderr)
        sys.exit(20)

op = sys.argv[1]
path = sys.argv[2]


def parse_hp(s):
    if s.startswith("["):
        m = re.fullmatch(r"\[([0-9A-Fa-f:.]+)\]:(\d{1,5})", s)
        if not m:
            raise ValueError(f"地址格式无效：{s}")
        ipaddress.IPv6Address(m.group(1))
        port = int(m.group(2))
        if not 1 <= port <= 65535:
            raise ValueError(f"端口超出范围：{port}")
        return m.group(1), port, "v6"
    if s.count(":") != 1:
        raise ValueError(f"地址格式无效：{s}")
    host, p = s.rsplit(":", 1)
    if not host or not p.isdigit():
        raise ValueError(f"地址格式无效：{s}")
    port = int(p)
    if not 1 <= port <= 65535:
        raise ValueError(f"端口超出范围：{port}")
    try:
        ip_obj = ipaddress.ip_address(host)
        return host, port, ("v4" if ip_obj.version == 4 else "v6")
    except ValueError:
        if len(host) > 253 or not re.fullmatch(r"[A-Za-z0-9.-]+", host) or host.startswith(".") or host.endswith(".") or ".." in host:
            raise ValueError(f"域名格式无效：{host}")
        return host, port, "host"


def read_config(p):
    with open(p, "rb") as f:
        data = tomllib.load(f)
    if not isinstance(data, dict):
        raise ValueError("TOML 根节点必须是表")
    rules = data.get("rules", [])
    if rules is None:
        rules = []
    if not isinstance(rules, list):
        raise ValueError("rules 必须是数组表 [[rules]]")
    net = data.get("network") if isinstance(data.get("network"), dict) else {}
    def_proto = str(net.get("default_proto", "both")).lower()
    if def_proto not in ("tcp", "udp", "both"):
        raise ValueError("network.default_proto 仅支持 tcp / udp / both")
    snat_mode = str(net.get("snat_mode", "auto")).lower()
    if snat_mode not in ("auto", "masquerade", "snat"):
        raise ValueError("network.snat_mode 仅支持 auto / masquerade / snat")

    BLOCKED_META_IPS = {
        ipaddress.ip_address("169.254.169.254"),
        ipaddress.ip_address("169.254.170.2"),
        ipaddress.ip_address("100.100.100.200"),
        ipaddress.ip_address("fd00:ec2::254"),
    }
    BLOCKED_META_HOSTS = {"metadata.google.internal", "metadata.azure.com", "instance-data"}

    seen = []
    for n, r in enumerate(rules, 1):
        if not isinstance(r, dict):
            raise ValueError(f"第 {n} 条 rule 不是有效表")
        if "listen" not in r or "remote" not in r:
            raise ValueError(f"第 {n} 条 rule 缺少 listen 或 remote")
        lhost, lport, lfam = parse_hp(str(r["listen"]))
        rhost, _, rfam = parse_hp(str(r["remote"]))
        if lfam == "host":
            raise ValueError(f"第 {n} 条规则监听地址必须是 IP（0.0.0.0:端口 或 [::]:端口），不能是域名")
        if rfam in ("v4", "v6"):
            if ipaddress.ip_address(rhost) in BLOCKED_META_IPS:
                raise ValueError(f"第 {n} 条规则目标地址禁止指向云平台实例元数据服务（{rhost}）")
            if lfam != rfam:
                raise ValueError(f"第 {n} 条规则跨协议栈（{lfam} -> {rfam}）：iptables 内核转发仅支持同协议栈，跨栈请使用 Realmm")
        elif rhost.lower().rstrip(".") in BLOCKED_META_HOSTS:
            raise ValueError(f"第 {n} 条规则目标域名禁止指向云平台实例元数据服务（{rhost}）")
        proto = str(r.get("proto", def_proto)).lower()
        if proto not in ("tcp", "udp", "both"):
            raise ValueError(f"第 {n} 条规则 proto 无效（仅支持 tcp / udp / both）：{proto}")
        wildcard = "0.0.0.0" if lfam == "v4" else "::"
        for prev_n, p_fam, p_host, p_port, p_proto in seen:
            if p_fam == lfam and p_port == lport:
                host_overlap = (p_host == lhost) or (p_host == wildcard) or (lhost == wildcard)
                proto_overlap = (p_proto == "both") or (proto == "both") or (p_proto == proto)
                if host_overlap and proto_overlap:
                    raise ValueError(f"第 {n} 条规则与第 {prev_n} 条规则监听地址及协议冲突（{r['listen']} / {proto}）")
        seen.append((n, lfam, lhost, lport, proto))
    return data, rules


def read_lines(p):
    with open(p, "r", encoding="utf-8", newline="") as f:
        return f.read().splitlines(keepends=True)


def write_lines(p, lines):
    directory = os.path.dirname(os.path.abspath(p)) or "."
    fd, tmp = tempfile.mkstemp(prefix=".iptmm-", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.writelines(lines)
        os.chmod(tmp, 0o600)
        os.replace(tmp, p)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def strip_toml_comment(line):
    in_single = False
    in_double = False
    escaped = False
    for idx, ch in enumerate(line):
        if in_double:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_double = False
        elif in_single:
            if ch == "'":
                in_single = False
        else:
            if ch == '"':
                in_double = True
            elif ch == "'":
                in_single = True
            elif ch == "#":
                return line[:idx]
    return line


def rule_headers(lines):
    return [i for i, line in enumerate(lines) if strip_toml_comment(line).strip() == "[[rules]]"]


def is_root_header(line):
    s = strip_toml_comment(line).strip()
    if not (s.startswith("[") and s.endswith("]")):
        return False
    if s == "[[rules]]":
        return True
    if re.match(r"^\[+rules\.[^]]+\]+$", s):
        return False
    inner = s.strip("[]").strip()
    if "." in inner:
        return False
    return bool(inner)


def rule_block(lines, index):
    starts = rule_headers(lines)
    if index < 1 or index > len(starts):
        raise ValueError("规则编号无效")
    start = starts[index - 1]
    end = len(lines)
    for j in range(start + 1, len(lines)):
        token = lines[j].strip()
        if token in ("# iptmm-disabled-begin", "# iptmm-disabled-end"):
            end = j
            break
        if re.match(r"^\s*#\s*iptmm-name-b64:", lines[j]):
            end = j
            break
        s = strip_toml_comment(lines[j]).strip()
        if s == "[[rules]]" or is_root_header(lines[j]):
            end = j
            break
    return start, end


def find_marker_line(lines, start):
    j = start - 1
    found = None
    while j >= 0:
        raw = lines[j]
        token = raw.strip()
        if token in ("# iptmm-disabled-begin", "# iptmm-disabled-end"):
            break
        if re.match(r"^\s*#\s*iptmm-name-b64:", raw):
            found = j
            break
        if not token or token.startswith("#"):
            j -= 1
            continue
        break
    return found


def marker_name_map(lines):
    result = {}
    pending = None
    number = 0
    in_disabled = False
    for line in lines:
        token = line.strip()
        if token == "# iptmm-disabled-begin":
            in_disabled = True
            pending = None
            continue
        if token == "# iptmm-disabled-end":
            in_disabled = False
            pending = None
            continue
        if in_disabled:
            continue
        m = re.match(r"^\s*#\s*iptmm-name-b64:\s*([A-Za-z0-9_+/=-]+)\s*$", line.rstrip("\r\n"))
        if m:
            pending = m.group(1)
            continue
        stripped = strip_toml_comment(line).strip()
        if stripped == "[[rules]]":
            number += 1
            if pending is not None:
                try:
                    result[number] = base64.b64decode(pending).decode("utf-8")
                except Exception:
                    pass
            pending = None
        elif is_root_header(line) and stripped != "[[rules]]":
            pending = None
    return result


def disabled_ranges(lines):
    ranges = []
    start = None
    for i, line in enumerate(lines):
        token = line.strip()
        if token == "# iptmm-disabled-begin":
            if start is not None:
                raise ValueError("发现嵌套的暂停规则标记")
            start = i
        elif token == "# iptmm-disabled-end":
            if start is None:
                raise ValueError("发现没有开始标记的暂停规则")
            ranges.append((start, i + 1))
            start = None
    if start is not None:
        raise ValueError("暂停规则缺少结束标记")
    return ranges


def uncomment_disabled(lines):
    result = []
    for line in lines:
        if line.startswith("# "):
            result.append(line[2:])
        elif line.startswith("#"):
            result.append(line[1:])
        else:
            result.append(line)
    text = "".join(result)
    data = tomllib.loads(text)
    rules = data.get("rules", [])
    if not isinstance(rules, list) or len(rules) != 1:
        raise ValueError("暂停规则块必须且只能包含一条 [[rules]]")
    r = rules[0]
    if "listen" not in r or "remote" not in r:
        raise ValueError("暂停规则缺少 listen 或 remote")
    _, _, lfam = parse_hp(str(r["listen"]))
    _, _, rfam = parse_hp(str(r["remote"]))
    if lfam == "host":
        raise ValueError("暂停规则监听地址不能是域名")
    if rfam in ("v4", "v6") and lfam != rfam:
        raise ValueError(f"暂停规则跨协议栈（{lfam} -> {rfam}）")
    return r


def disabled_entries(lines):
    entries = []
    for start, end in disabled_ranges(lines):
        block = lines[start + 1:end - 1]
        r = uncomment_disabled(block)
        name = None
        for line in block:
            m = re.match(r"^\s*#\s*#?\s*iptmm-name-b64:\s*([A-Za-z0-9_+/=-]+)\s*$", line.rstrip("\r\n"))
            if m:
                try:
                    name = base64.b64decode(m.group(1)).decode("utf-8")
                    break
                except Exception:
                    pass
        if not name:
            name = r.get("name") or f"暂停规则{len(entries)+1}"
        entries.append((start, end, name, r))
    return entries


def encode_name(name):
    return base64.b64encode(name.encode("utf-8")).decode("ascii")


def toml_string(value):
    return json.dumps(str(value), ensure_ascii=False)


def set_rule_field(lines, index, key, value):
    start, end = rule_block(lines, index)
    field_end = end
    for j in range(start + 1, end):
        if re.match(r"^\s*\[+rules\.[^]]+\]+", lines[j].strip()):
            field_end = j
            break
    pattern = re.compile(r"^(\s*)" + re.escape(key) + r"\s*=")
    found = False
    for j in range(start + 1, field_end):
        m = pattern.match(lines[j])
        if m:
            newline = "\r\n" if lines[j].endswith("\r\n") else "\n"
            lines[j] = f"{m.group(1)}{key} = {toml_string(value)}{newline}"
            found = True
            break
    if not found:
        lines.insert(start + 1, f"{key} = {toml_string(value)}\n")
    return lines


def validate_lines_in_memory(lines):
    text = "".join(lines)
    fd, tmp = tempfile.mkstemp(prefix=".iptmm-chk-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        read_config(tmp)
        disabled_entries(lines)
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass


if op == "validate":
    try:
        _, rules = read_config(path)
        paused = disabled_entries(read_lines(path))
    except tomllib.TOMLDecodeError as e:
        print(f"TOML 语法错误：{e}", file=sys.stderr)
        sys.exit(1)
    except (ValueError, OSError) as e:
        print(f"配置不符合要求：{e}", file=sys.stderr)
        sys.exit(1)
    extra = f"（另有 {len(paused)} 条已暂停规则）" if paused else ""
    print(f"TOML 语法正常；检测到 {len(rules)} 条有效转发规则{extra}")
elif op == "count":
    _, rules = read_config(path)
    print(len(rules))
elif op == "meta":
    data, _ = read_config(path)
    net = data.get("network") if isinstance(data.get("network"), dict) else {}
    def_proto = str(net.get("default_proto", "both")).lower()
    snat_mode = str(net.get("snat_mode", "auto")).lower()
    manage_sysctl = "false" if net.get("manage_sysctl") is False else "true"
    for val in (def_proto, snat_mode, manage_sysctl):
        print(val)
elif op == "list":
    data, rules = read_config(path)
    net = data.get("network") if isinstance(data.get("network"), dict) else {}
    def_proto = str(net.get("default_proto", "both")).lower()
    lines = read_lines(path)
    names = marker_name_map(lines)
    out = sys.stdout.buffer
    for i, r in enumerate(rules, 1):
        name = names.get(i) or r.get("name") or f"规则{i}"
        proto = str(r.get("proto", def_proto)).lower()
        fields = [str(name), str(r.get("listen", "")), str(r.get("remote", "")), proto]
        for field in fields:
            out.write(field.encode("utf-8", "replace") + b"\0")
elif op == "paused-list":
    def_proto = "both"
    try:
        data, _ = read_config(path)
        net = data.get("network") if isinstance(data.get("network"), dict) else {}
        def_proto = str(net.get("default_proto", "both")).lower()
    except Exception:
        pass
    lines = read_lines(path)
    out = sys.stdout.buffer
    for _, _, name, r in disabled_entries(lines):
        fields = [str(name), str(r.get("listen", "")), str(r.get("remote", "")), str(r.get("proto", def_proto)).lower()]
        for field in fields:
            out.write(field.encode("utf-8", "replace") + b"\0")
elif op == "paused-count":
    print(len(disabled_entries(read_lines(path))))
elif op == "add":
    _, _ = read_config(path)
    name, listen, remote, proto = sys.argv[3:7]
    lines = read_lines(path)
    if lines and not lines[-1].endswith(("\n", "\r")):
        lines[-1] += "\n"
    if lines and lines[-1].strip():
        lines.append("\n")
    lines.extend([
        f"# iptmm-name-b64: {encode_name(name)}\n",
        "[[rules]]\n",
        f"listen = {toml_string(listen)}\n",
        f"remote = {toml_string(remote)}\n",
        f"proto = {toml_string(proto)}\n",
        "\n",
    ])
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "set":
    _, _ = read_config(path)
    index, key, value = int(sys.argv[3]), sys.argv[4], sys.argv[5]
    if key not in ("listen", "remote", "proto"):
        raise ValueError("仅允许修改 listen / remote / proto")
    lines = read_lines(path)
    lines = set_rule_field(lines, index, key, value)
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "rename":
    _, _ = read_config(path)
    index, name = int(sys.argv[3]), sys.argv[4]
    lines = read_lines(path)
    start, _ = rule_block(lines, index)
    marker = f"# iptmm-name-b64: {encode_name(name)}\n"
    m_idx = find_marker_line(lines, start)
    if m_idx is not None:
        lines[m_idx] = marker
    else:
        lines.insert(start, marker)
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "delete":
    _, _ = read_config(path)
    index = int(sys.argv[3])
    lines = read_lines(path)
    start, end = rule_block(lines, index)
    m_idx = find_marker_line(lines, start)
    block_start = m_idx if m_idx is not None else start
    del lines[block_start:end]
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "pause":
    _, _ = read_config(path)
    index = int(sys.argv[3])
    lines = read_lines(path)
    start, end = rule_block(lines, index)
    m_idx = find_marker_line(lines, start)
    block_start = m_idx if m_idx is not None else start
    block = lines[block_start:end]
    wrapped = ["# iptmm-disabled-begin\n"] + ["# " + line if line.strip() else "#\n" for line in block] + ["# iptmm-disabled-end\n"]
    lines[block_start:end] = wrapped
    validate_lines_in_memory(lines)
    write_lines(path, lines)
elif op == "resume":
    lines = read_lines(path)
    entries = disabled_entries(lines)
    index = int(sys.argv[3])
    if index < 1 or index > len(entries):
        raise ValueError("暂停规则编号无效")
    start, end, _, _ = entries[index - 1]
    block = lines[start + 1:end - 1]
    active = []
    for line in block:
        if line.startswith("# "):
            active.append(line[2:])
        elif line.startswith("#"):
            active.append(line[1:])
        else:
            active.append(line)
    lines[start:end] = active
    validate_lines_in_memory(lines)
    write_lines(path, lines)
else:
    raise ValueError(f"未知 TOML 操作：{op}")
PY
}

toml_validate() { toml_tool validate "$1"; }
toml_count() { toml_tool count "$1"; }

load_config_meta() {
  CFG_MANAGE_SYSCTL="true"
  [[ -s "$CONF" ]] || return 0
  local -a meta=()
  mapfile -t meta < <(toml_tool meta "$CONF" 2>/dev/null)
  if ((${#meta[@]} >= 3)); then
    CFG_MANAGE_SYSCTL="${meta[2]}"
  fi
}

load_rules() {
  EP_NAMES=(); EP_LISTENS=(); EP_REMOTES=(); EP_PROTOS=(); EP_FIELDS=()
  [[ -s "$CONF" ]] || return 0
  mapfile -d '' -t EP_FIELDS < <(toml_tool list "$CONF" 2>/dev/null)
  local i=0
  while (( i + 3 < ${#EP_FIELDS[@]} )); do
    EP_NAMES+=("${EP_FIELDS[i]}")
    EP_LISTENS+=("${EP_FIELDS[i+1]}")
    EP_REMOTES+=("${EP_FIELDS[i+2]}")
    EP_PROTOS+=("${EP_FIELDS[i+3]}")
    i=$((i+4))
  done
}

load_paused_rules() {
  PAUSED_NAMES=(); PAUSED_LISTENS=(); PAUSED_REMOTES=(); PAUSED_PROTOS=(); PAUSED_FIELDS=()
  [[ -s "$CONF" ]] || return 0
  mapfile -d '' -t PAUSED_FIELDS < <(toml_tool paused-list "$CONF" 2>/dev/null)
  local i=0
  while (( i + 3 < ${#PAUSED_FIELDS[@]} )); do
    PAUSED_NAMES+=("${PAUSED_FIELDS[i]}")
    PAUSED_LISTENS+=("${PAUSED_FIELDS[i+1]}")
    PAUSED_REMOTES+=("${PAUSED_FIELDS[i+2]}")
    PAUSED_PROTOS+=("${PAUSED_FIELDS[i+3]}")
    i=$((i+4))
  done
}

backup_config() {
  local ts dest
  [[ -s "$CONF" ]] || return 0
  mkdir -p "$BACKUP_DIR"
  ts="$(date +%Y%m%d-%H%M%S)"
  dest="$BACKUP_DIR/config-$ts.toml"
  [[ -e "$dest" ]] && dest="$BACKUP_DIR/config-$ts-$$.toml"
  cp -p "$CONF" "$dest" || return 1
  chmod 600 "$dest" 2>/dev/null || true
  rotate_backups "config-*.toml" 30
  printf '%s' "$dest"
}

restore_config_file() {
  local source="$1"
  [[ -s "$source" ]] || return 1
  cp -p "$source" "$CONF"
  chmod 600 "$CONF" 2>/dev/null || true
}

ensure_config_file() {
  if [[ ! -s "$CONF" ]]; then
    cat > "$CONF" <<'TOML'
[network]
default_proto = "both"
snat_mode = "auto"
manage_sysctl = true

TOML
    chmod 600 "$CONF"
  fi
}

# ---------- Network / sysctl / iptables engine ----------
valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] || return 1
  local p=$((10#$1))
  (( p >= 1 && p <= 65535 ))
}

valid_hostport() {
  python3 - "$1" <<'PY' >/dev/null 2>&1
import ipaddress, re, sys
s = sys.argv[1]
if s.startswith('['):
    m = re.fullmatch(r'\[([0-9A-Fa-f:.]+)\]:(\d{1,5})', s)
    if not m: raise SystemExit(1)
    ipaddress.IPv6Address(m.group(1)); port = int(m.group(2))
else:
    if s.count(':') != 1: raise SystemExit(1)
    host, p = s.rsplit(':', 1)
    if not host or not p.isdigit(): raise SystemExit(1)
    port = int(p)
    try: ipaddress.ip_address(host)
    except ValueError:
        if len(host) > 253 or not re.fullmatch(r'[A-Za-z0-9.-]+', host): raise SystemExit(1)
        if host.startswith('.') or host.endswith('.') or '..' in host: raise SystemExit(1)
if not 1 <= port <= 65535: raise SystemExit(1)
PY
}

endpoint_port() { printf '%s' "${1##*:}"; }

listen_host() {
  local s="$1"
  if [[ "$s" == \[*\]:* ]]; then
    s="${s#\[}"
    printf '%s' "${s%%\]*}"
  else
    printf '%s' "${s%:*}"
  fi
}

endpoint_host() {
  listen_host "$1"
}

addr_family() {
  python3 - "$1" <<'PY' 2>/dev/null
import ipaddress, re, sys
s = sys.argv[1]
if s.startswith('['):
    m = re.fullmatch(r'\[([0-9A-Fa-f:.]+)\]:\d+', s)
    if m:
        ipaddress.IPv6Address(m.group(1))
        print("v6")
        raise SystemExit(0)
    raise SystemExit(1)
host = s.rsplit(':', 1)[0]
try:
    ip = ipaddress.ip_address(host)
    print("v4" if ip.version == 4 else "v6")
except ValueError:
    print("host")
PY
}

sanitize_name() {
  printf '%s' "$1" | tr -d '\000-\037\177'
}

ipv6_kernel_available() {
  [[ -f /proc/net/if_inet6 ]] || return 1
  if [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]] && [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" == "1" ]]; then
    return 1
  fi
  return 0
}

port_conflict_in_config() {
  local wanted_listen="$1" ignore="${2:-0}" wanted_proto="${3:-both}"
  local wanted_port wanted_fam wanted_host wildcard i p f ep_host ep_proto
  wanted_port="$(endpoint_port "$wanted_listen")"
  wanted_fam="$(addr_family "$wanted_listen")"
  wanted_host="$(listen_host "$wanted_listen")"
  wildcard="0.0.0.0"
  [[ "$wanted_fam" == "v6" ]] && wildcard="::"
  load_rules
  for ((i=0; i<${#EP_LISTENS[@]}; i++)); do
    (( i + 1 == ignore )) && continue
    p="$(endpoint_port "${EP_LISTENS[i]}")"
    [[ "$p" == "$wanted_port" ]] || continue
    f="$(addr_family "${EP_LISTENS[i]}")"
    [[ "$f" == "$wanted_fam" ]] || continue
    ep_host="$(listen_host "${EP_LISTENS[i]}")"
    if [[ "$ep_host" != "$wanted_host" && "$ep_host" != "$wildcard" && "$wanted_host" != "$wildcard" ]]; then
      continue
    fi
    ep_proto="${EP_PROTOS[i]:-both}"
    if [[ "$wanted_proto" == "both" || "$ep_proto" == "both" || "$wanted_proto" == "$ep_proto" ]]; then
      return 0
    fi
  done
  return 1
}

port_in_system() {
  local port="$1" fam="${2:-}" proto="${3:-both}"
  command -v ss >/dev/null 2>&1 || return 1
  ss -H -lntu 2>/dev/null | awk -v p="$port" -v fam="$fam" -v proto="$proto" '
    {
      if (proto != "both" && $1 != proto) next
      addr = $5
      ps = addr
      sub(/^.*:/, "", ps)
      if (ps != p) next
      if (fam == "v4") {
        if (addr !~ /^\[/ || addr == "[::]:" p) found = 1
      } else if (fam == "v6") {
        if (addr ~ /^\[/ || addr == "*:" p) found = 1
      } else {
        found = 1
      }
    }
    END { exit !found }
  '
}

port_is_ssh_protected() {
  local port="$1" proto="${2:-both}"
  [[ "$proto" == "udp" ]] && return 1
  python3 - "$port" <<'PY'
import glob, os, re, shutil, subprocess, sys

want = int(sys.argv[1])
override = os.environ.get("IPTMM_TEST_SSH_PORTS", "").strip()
if override:
    ports = {int(x) for x in override.split(",") if x.strip().isdigit()}
    raise SystemExit(0 if want in ports else 1)

ports = set()
ssh_conn = os.environ.get("SSH_CONNECTION", "").split()
if len(ssh_conn) >= 4 and ssh_conn[3].isdigit():
    ports.add(int(ssh_conn[3]))

listening_tcp = set()
if shutil.which("ss"):
    res = subprocess.run(["ss", "-H", "-lntp"], capture_output=True, text=True)
    if res.returncode == 0:
        for line in res.stdout.splitlines():
            parts = line.split()
            if len(parts) < 4:
                continue
            m = re.search(r":(\d+)$", parts[3])
            if not m:
                continue
            p = int(m.group(1))
            listening_tcp.add(p)
            if '"sshd"' in line or '"dropbear"' in line:
                ports.add(p)

cfg_ports = set()
cfg_files = []
if os.path.isfile("/etc/ssh/sshd_config"):
    cfg_files.append("/etc/ssh/sshd_config")
cfg_files.extend(sorted(glob.glob("/etc/ssh/sshd_config.d/*.conf")))
for cf in cfg_files:
    try:
        with open(cf, "r", encoding="utf-8", errors="ignore") as f:
            for raw in f:
                s = raw.split("#", 1)[0].strip()
                m = re.match(r"(?i)^Port\s+(\d+)\s*$", s)
                if m:
                    cfg_ports.add(int(m.group(1)))
    except OSError:
        pass
if cfg_files and not cfg_ports:
    cfg_ports.add(22)
for p in cfg_ports:
    if p in listening_tcp:
        ports.add(p)

raise SystemExit(0 if want in ports else 1)
PY
}

confirm_system_port_ok() {
  local port="$1" fam="$2" proto="${3:-both}" ans
  if port_is_ssh_protected "$port" "$proto"; then
    err "安全拦截：端口 $port（TCP）是当前本机 SSH 监听端口，PREROUTING 转发会导致远程失联，请更换其他端口！"
    return 1
  fi
  if port_in_system "$port" "$fam" "$proto"; then
    warn "检测到本机已有服务正在监听端口 $port（$fam/$proto）！"
    warn "继续添加会在 PREROUTING 优先劫持该端口外部入站流量。"
    read -r -p "仍要继续使用端口 $port？[y/N] " ans
    [[ "$ans" == y || "$ans" == Y ]] || return 1
  fi
  return 0
}

random_port() {
  local fam="${1:-v4}" p n=0
  while (( n < 500 )); do
    p=$((20000 + RANDOM % 40000))
    if ! port_in_system "$p" "" "both"; then
      local fake="0.0.0.0:$p"
      [[ "$fam" == "v6" ]] && fake="[::]:$p"
      if ! port_conflict_in_config "$fake" 0 "both"; then
        printf '%s' "$p"
        return 0
      fi
    fi
    n=$((n+1))
  done
  return 1
}

snapshot_sysctl_keys() {
  local key proc_path val
  mkdir -p "$RULE_DIR" 2>/dev/null || return 0
  chmod 700 "$RULE_DIR" 2>/dev/null || true
  if [[ ! -f "$SYSCTL_SNAPSHOT" ]]; then
    : > "$SYSCTL_SNAPSHOT" 2>/dev/null || return 0
    chmod 600 "$SYSCTL_SNAPSHOT" 2>/dev/null || true
  fi
  for key in "$@"; do
    [[ -n "$key" ]] || continue
    grep -q "^${key}=" "$SYSCTL_SNAPSHOT" 2>/dev/null && continue
    proc_path="/proc/sys/${key//.//}"
    [[ -r "$proc_path" ]] || continue
    val="$(head -n 1 "$proc_path" 2>/dev/null | tr -d '[:space:]')"
    [[ -n "$val" ]] && printf '%s=%s\n' "$key" "$val" >> "$SYSCTL_SNAPSHOT"
  done
}

has_other_forwarder() {
  command -v ip >/dev/null 2>&1 || return 1
  ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d@ -f1 | grep -Eq '^(docker[0-9]*|br-[0-9a-f]+|podman[0-9]*|cni[0-9]*|flannel\.[0-9]+|cali[0-9a-f]+|wg[0-9a-zA-Z_-]*|tailscale[0-9]*|tun[0-9]+|tap[0-9]+|virbr[0-9]*|lxcbr[0-9]*)$'
}

other_sysctl_conf_defines_key() {
  local key="$1" f
  for f in /etc/sysctl.conf /etc/sysctl.d/*.conf; do
    [[ -f "$f" && "$f" != "$SYSCTL_FILE" ]] || continue
    if grep -Eq "^[[:space:]]*${key//./\\.}[[:space:]]*=" "$f" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

restore_unused_sysctls() {
  local mode="${1:-partial}" line key val kept_fwd=0 other_fwd=0
  [[ -f "$SYSCTL_SNAPSHOT" ]] || return 0
  has_other_forwarder && other_fwd=1
  while IFS='=' read -r key val || [[ -n "$key" ]]; do
    [[ -n "$key" && -n "$val" && "$key" != \#* ]] || continue
    if [[ -f "$SYSCTL_FILE" ]] && grep -Eq "^[[:space:]]*${key//./\\.}[[:space:]]*=" "$SYSCTL_FILE" 2>/dev/null; then
      continue
    fi
    if other_sysctl_conf_defines_key "$key"; then
      continue
    fi
    if (( other_fwd )) && [[ "$key" == *.ip_forward || "$key" == *.forwarding || "$key" == *.accept_ra ]]; then
      kept_fwd=1
      continue
    fi
    sysctl -w "${key}=${val}" >/dev/null 2>&1 || true
  done < "$SYSCTL_SNAPSHOT"
  if [[ "$mode" == "uninstall" ]]; then
    if (( kept_fwd )); then
      warn "检测到本机存在容器或组网虚拟网卡，已保留 ip_forward 转发参数以免影响其他服务"
    fi
    rm -f "$SYSCTL_SNAPSHOT"
  fi
}

apply_sysctl_tuning() {
  load_config_meta
  if [[ "$CFG_MANAGE_SYSCTL" != "true" ]]; then
    return 0
  fi
  local has_v4=0 has_v6=0 has_local4=0 i iface="" rhost
  local -a touch_keys=()
  load_rules
  for ((i=0; i<${#EP_LISTENS[@]}; i++)); do
    if [[ "${EP_LISTENS[i]}" == \[*\]* ]]; then
      has_v6=1
    else
      has_v4=1
      rhost="$(endpoint_host "${EP_REMOTES[i]}")"
      if [[ "$rhost" == 127.* || "$rhost" == "localhost" ]]; then
        has_local4=1
      fi
    fi
  done
  (( has_v4 )) && touch_keys+=("net.ipv4.ip_forward")
  (( has_local4 )) && touch_keys+=("net.ipv4.conf.all.route_localnet")
  if (( has_v6 )) && ipv6_kernel_available; then
    touch_keys+=(
      "net.ipv6.conf.all.forwarding"
      "net.ipv6.conf.default.forwarding"
      "net.ipv6.conf.all.accept_ra"
      "net.ipv6.conf.default.accept_ra"
    )
    iface="$(ip -6 route show default 2>/dev/null | awk '{for(j=1;j<=NF;j++) if($j=="dev"){print $(j+1); exit}}')"
    [[ -n "$iface" ]] && touch_keys+=("net.ipv6.conf.${iface}.accept_ra")
  fi
  if ((${#touch_keys[@]})); then
    snapshot_sysctl_keys "${touch_keys[@]}"
  fi
  mkdir -p /etc/sysctl.d 2>/dev/null || true
  local tmp
  tmp="$(mktemp /etc/sysctl.d/.99-iptmm.XXXXXX 2>/dev/null)" || return 1
  {
    printf '# Generated by Iptmm\n'
    (( has_v4 )) && printf 'net.ipv4.ip_forward = 1\n'
    (( has_local4 )) && printf 'net.ipv4.conf.all.route_localnet = 1\n'
    if (( has_v6 )) && ipv6_kernel_available; then
      printf 'net.ipv6.conf.all.forwarding = 1\n'
      printf 'net.ipv6.conf.default.forwarding = 1\n'
      printf 'net.ipv6.conf.all.accept_ra = 2\n'
      printf 'net.ipv6.conf.default.accept_ra = 2\n'
      [[ -n "$iface" ]] && printf 'net.ipv6.conf.%s.accept_ra = 2\n' "$iface"
    fi
  } > "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$SYSCTL_FILE"
  sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || true
  restore_unused_sysctls partial
}

ipt_engine() {
  python3 - "$CONF" "$1" <<'PY'
import fcntl, glob, ipaddress, json, os, re, shutil, socket, subprocess, sys, tempfile, threading, time

try:
    import tomllib
except ImportError:
    import tomli as tomllib

conf_path, mode = sys.argv[1], sys.argv[2]
conf_dir = os.path.dirname(os.path.abspath(conf_path)) or "/etc/iptmm"
RUN_DIR = "/run/iptmm" if os.path.isdir("/run") else os.path.join(conf_dir, ".run")
try:
    os.makedirs(RUN_DIR, mode=0o700, exist_ok=True)
    os.chmod(RUN_DIR, 0o700)
except OSError:
    pass
STATE_FILE = os.environ.get("IPTMM_STATE_FILE") or os.path.join(RUN_DIR, "state.json")
LOCK_FILE = os.environ.get("IPTMM_LOCK_FILE") or os.path.join(RUN_DIR, "iptmm.lock")
DNS_CACHE_FILE = os.environ.get("IPTMM_DNS_CACHE") or os.path.join(conf_dir, ".dns-cache.json")
V4_BIN = os.environ.get("IPTMM_V4_BIN") or "iptables"
V6_BIN = os.environ.get("IPTMM_V6_BIN") or "ip6tables"
WAIT_CAP = {}

HOOKS = [
    ("nat", "PREROUTING", "IPTMM_PRE"),
    ("nat", "OUTPUT", "IPTMM_OUT"),
    ("nat", "POSTROUTING", "IPTMM_POST"),
    ("filter", "FORWARD", "IPTMM_FWD"),
    ("filter", "INPUT", "IPTMM_IN"),
]

lock_fh = None
if mode in ("apply", "sync", "reload", "clear"):
    try:
        lock_fh = open(LOCK_FILE, "a+", encoding="utf-8")
        os.chmod(LOCK_FILE, 0o600)
    except OSError:
        lock_fh = None
    if lock_fh is not None:
        deadline = time.monotonic() + (8.0 if mode == "sync" else 15.0)
        acquired = False
        while True:
            try:
                fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    break
                time.sleep(0.2)
        if not acquired:
            if mode == "sync":
                print("OK skipped_locked")
                raise SystemExit(0)
            raise RuntimeError("已有另一个 iptmm 进程正在更新内核规则，请稍后重试")


def run_raw(cmd, ignore_err=False):
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0 and not ignore_err:
        raise RuntimeError(f"命令失败 ({' '.join(cmd)}): {res.stderr.strip() or res.stdout.strip()}")
    return res


def ipt_cmd(bin_name, args, ignore_err=False):
    if bin_name not in WAIT_CAP:
        WAIT_CAP[bin_name] = subprocess.run([bin_name, "-w", "1", "-S"], capture_output=True).returncode == 0
    prefix = [bin_name, "-w", "5"] if WAIT_CAP[bin_name] else [bin_name]
    return run_raw(prefix + args, ignore_err=ignore_err)


def parse_hp(s):
    if s.startswith("["):
        m = re.fullmatch(r"\[([0-9A-Fa-f:.]+)\]:(\d{1,5})", s)
        return m.group(1), int(m.group(2)), "v6"
    host, p = s.rsplit(":", 1)
    port = int(p)
    try:
        ip_obj = ipaddress.ip_address(host)
        return host, port, ("v4" if ip_obj.version == 4 else "v6")
    except ValueError:
        return host, port, "host"


def resolve_remote(host, port, fam, timeout=5.0):
    sock_fam = socket.AF_INET if fam == "v4" else socket.AF_INET6
    box = {}

    def worker():
        try:
            box["infos"] = socket.getaddrinfo(host, port, sock_fam, socket.SOCK_STREAM)
        except BaseException as exc:
            box["err"] = exc

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    t.join(timeout)
    if t.is_alive():
        raise RuntimeError(f"解析目标域名 {host} ({fam}) 超时（>{int(timeout)}s）")
    if "err" in box:
        raise RuntimeError(f"无法解析目标域名 {host} ({fam})：{box['err']}")
    for info in box.get("infos") or []:
        ip = info[4][0].split("%")[0]
        return ip
    raise RuntimeError(f"目标域名 {host} 无可用 {fam} 解析结果")


def resolve_all_domains(domain_queries, per_timeout=5.0, total_budget=15.0):
    """Concurrently resolve unique (host, fam) pairs with both per-domain (5s) and global (15s) deadlines."""
    results = {}
    if not domain_queries:
        return results
    sem = threading.Semaphore(8)
    lock = threading.Lock()
    global_deadline = time.monotonic() + total_budget
    threads = []

    def task(key, host, port, fam):
        rem = global_deadline - time.monotonic()
        if rem <= 0 or not sem.acquire(timeout=max(0.05, rem)):
            with lock:
                results[key] = (None, f"解析目标域名 {host} ({fam}) 超出总限时（>{int(total_budget)}s）")
            return
        try:
            wait_s = min(per_timeout, max(0.2, global_deadline - time.monotonic()))
            ip = resolve_remote(host, port, fam, timeout=wait_s)
            with lock:
                results[key] = (ip, None)
        except RuntimeError as exc:
            with lock:
                results[key] = (None, str(exc))
        finally:
            sem.release()

    for key, (host, port, fam) in domain_queries.items():
        t = threading.Thread(target=task, args=(key, host, port, fam), daemon=True)
        t.start()
        threads.append((key, host, fam, t))

    for key, host, fam, t in threads:
        rem = max(0.0, global_deadline - time.monotonic())
        t.join(rem)
        with lock:
            if key not in results:
                results[key] = (None, f"解析目标域名 {host} ({fam}) 超出总限时（>{int(total_budget)}s）")
    return results


def load_dns_cache():
    try:
        with open(DNS_CACHE_FILE, "r", encoding="utf-8") as f:
            obj = json.load(f)
            return obj if isinstance(obj, dict) else {}
    except Exception:
        return {}


def save_dns_cache(cache):
    try:
        fd, tmp = tempfile.mkstemp(prefix=".dns-cache-", dir=conf_dir)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(cache, f, ensure_ascii=False, sort_keys=True)
        os.chmod(tmp, 0o600)
        os.replace(tmp, DNS_CACHE_FILE)
    except OSError:
        pass


def detect_out_ip(fam, dst_ip):
    flag = "-4" if fam == "v4" else "-6"
    res = run_raw(["ip", flag, "-o", "route", "get", dst_ip], ignore_err=True)
    m = re.search(r"\bsrc\s+([0-9A-Fa-f:.]+)", res.stdout)
    return m.group(1) if m else None


def remove_parent_jumps(bin_name, tbl, parent, chain):
    while ipt_cmd(bin_name, ["-t", tbl, "-D", parent, "-m", "comment", "--comment", "iptmm:hook", "-j", chain], ignore_err=True).returncode == 0:
        pass
    while ipt_cmd(bin_name, ["-t", tbl, "-D", parent, "-j", chain], ignore_err=True).returncode == 0:
        pass


def insert_parent_jump(bin_name, tbl, parent, chain):
    if ipt_cmd(bin_name, ["-t", tbl, "-I", parent, "1", "-m", "comment", "--comment", "iptmm:hook", "-j", chain], ignore_err=True).returncode != 0:
        ipt_cmd(bin_name, ["-t", tbl, "-I", parent, "1", "-j", chain])


def clear_family(bin_name):
    if not shutil.which(bin_name):
        return
    for tbl, parent, chain in HOOKS:
        for ch in (chain, f"{chain}_S"):
            remove_parent_jumps(bin_name, tbl, parent, ch)
            ipt_cmd(bin_name, ["-t", tbl, "-F", ch], ignore_err=True)
            ipt_cmd(bin_name, ["-t", tbl, "-X", ch], ignore_err=True)


def chains_intact_and_hoist(bin_name):
    if not shutil.which(bin_name):
        return False
    for tbl, parent, chain in HOOKS:
        if chain == "IPTMM_OUT" and ipt_cmd(bin_name, ["-t", "nat", "-S", "OUTPUT"], ignore_err=True).returncode != 0:
            continue
        rc = ipt_cmd(bin_name, ["-t", tbl, "-S", chain], ignore_err=True)
        if rc.returncode != 0:
            return False
        chain_rules = [ln for ln in rc.stdout.splitlines() if ln.startswith("-A ")]
        if not chain_rules:
            return False
        rp = ipt_cmd(bin_name, ["-t", tbl, "-S", parent], ignore_err=True)
        if rp.returncode != 0:
            return False
        parent_rules = [ln for ln in rp.stdout.splitlines() if ln.startswith(f"-A {parent} ")]
        if not any(ln.endswith(f" -j {chain}") for ln in parent_rules):
            return False
        if not parent_rules[0].endswith(f" -j {chain}"):
            remove_parent_jumps(bin_name, tbl, parent, chain)
            insert_parent_jump(bin_name, tbl, parent, chain)
    return True


def collect_old_counters(bin_name, old_items):
    counters = {}
    if not old_items or not shutil.which(bin_name):
        return counters
    idx_map = {}
    for entry in old_items:
        if len(entry) >= 5:
            idx_map[int(entry[0])] = (str(entry[1]), int(entry[2]), str(entry[3]), int(entry[4]))
    if not idx_map:
        return counters
    for tbl, _, ch in HOOKS:
        res = ipt_cmd(bin_name, ["-t", tbl, "-vnxL", ch], ignore_err=True)
        if res.returncode != 0:
            continue
        for line in res.stdout.splitlines():
            m = re.search(r"\biptmm:(\d+):(tcp|udp)(:ret)?\b", line)
            if not m:
                continue
            oidx = int(m.group(1))
            proto = m.group(2)
            sfx = m.group(3) or ""
            if oidx not in idx_map:
                continue
            parts = line.split()
            if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
                key = (ch + sfx, *idx_map[oidx], proto)
                prev_p, prev_b = counters.get(key, (0, 0))
                counters[key] = (prev_p + int(parts[0]), prev_b + int(parts[1]))
    return counters


def with_cnt(variants, cnt):
    if not cnt or (cnt[0] == 0 and cnt[1] == 0):
        return variants
    out = []
    for v in variants:
        out.append(v + ["-c", str(cnt[0]), str(cnt[1])])
        out.append(v)
    return out


def strip_comment_args(args):
    cleaned = []
    i = 0
    while i < len(args):
        if i + 3 < len(args) and args[i] == "-m" and args[i + 1] == "comment" and args[i + 2] == "--comment":
            i += 4
            continue
        cleaned.append(args[i])
        i += 1
    return cleaned


def try_rule_variants(bin_name, variants, ignore_all_err=False):
    last_err = None
    for v in variants:
        res = ipt_cmd(bin_name, v, ignore_err=True)
        if res.returncode == 0:
            return True
        last_err = res
        stripped = strip_comment_args(v)
        if stripped != v:
            res2 = ipt_cmd(bin_name, stripped, ignore_err=True)
            if res2.returncode == 0:
                return True
            last_err = res2
    if not ignore_all_err and last_err is not None:
        raise RuntimeError(f"命令失败 ({bin_name} {' '.join(variants[-1])}): {last_err.stderr.strip() or last_err.stdout.strip()}")
    return False


if mode == "clear":
    clear_family(V4_BIN)
    clear_family(V6_BIN)
    try:
        os.unlink(STATE_FILE)
    except OSError:
        pass
    print("OK cleared")
    raise SystemExit(0)

with open(conf_path, "rb") as f:
    data = tomllib.load(f)

rules = data.get("rules", []) or []
net = data.get("network") if isinstance(data.get("network"), dict) else {}
def_proto = str(net.get("default_proto", "both")).lower()
snat_mode = str(net.get("snat_mode", "auto")).lower()

dns_cache = load_dns_cache()
cache_dirty = False
v4_rules = []
v6_rules = []
skipped = 0

parsed_rules = []
domain_queries = {}
for idx, r in enumerate(rules, 1):
    lhost, lport, lfam = parse_hp(str(r["listen"]))
    rhost, rport, rfam = parse_hp(str(r["remote"]))
    parsed_rules.append((idx, r, lhost, lport, lfam, rhost, rport, rfam))
    if rfam not in ("v4", "v6"):
        domain_queries.setdefault(f"{rhost}:{lfam}", (rhost, rport, lfam))

BLOCKED_META_IPS = {
    ipaddress.ip_address("169.254.169.254"),
    ipaddress.ip_address("169.254.170.2"),
    ipaddress.ip_address("100.100.100.200"),
    ipaddress.ip_address("fd00:ec2::254"),
}


def detect_ssh_ports():
    override = os.environ.get("IPTMM_TEST_SSH_PORTS", "").strip()
    if override:
        return {int(x) for x in override.split(",") if x.strip().isdigit()}
    ports = set()
    ssh_conn = os.environ.get("SSH_CONNECTION", "").split()
    if len(ssh_conn) >= 4 and ssh_conn[3].isdigit():
        ports.add(int(ssh_conn[3]))
    listening_tcp = set()
    if shutil.which("ss"):
        res = subprocess.run(["ss", "-H", "-lntp"], capture_output=True, text=True)
        if res.returncode == 0:
            for line in res.stdout.splitlines():
                parts = line.split()
                if len(parts) < 4:
                    continue
                m = re.search(r":(\d+)$", parts[3])
                if not m:
                    continue
                p = int(m.group(1))
                listening_tcp.add(p)
                if '"sshd"' in line or '"dropbear"' in line:
                    ports.add(p)
    cfg_ports = set()
    cfg_files = []
    if os.path.isfile("/etc/ssh/sshd_config"):
        cfg_files.append("/etc/ssh/sshd_config")
    cfg_files.extend(sorted(glob.glob("/etc/ssh/sshd_config.d/*.conf")))
    for cf in cfg_files:
        try:
            with open(cf, "r", encoding="utf-8", errors="ignore") as f:
                for raw in f:
                    s = raw.split("#", 1)[0].strip()
                    m = re.match(r"(?i)^Port\s+(\d+)\s*$", s)
                    if m:
                        cfg_ports.add(int(m.group(1)))
        except OSError:
            pass
    if cfg_files and not cfg_ports:
        cfg_ports.add(22)
    for p in cfg_ports:
        if p in listening_tcp:
            ports.add(p)
    return ports


allow_ssh = os.environ.get("IPTMM_ALLOW_SSH_PORT") == "1"
protected_ssh_ports = set() if allow_ssh else detect_ssh_ports()

resolved_map = resolve_all_domains(domain_queries, per_timeout=5.0, total_budget=15.0)

for idx, r, lhost, lport, lfam, rhost, rport, rfam in parsed_rules:
    proto = str(r.get("proto", def_proto)).lower()
    protos = ["tcp", "udp"] if proto == "both" else [proto]
    if "tcp" in protos and int(lport) in protected_ssh_ports:
        raise RuntimeError(
            f"安全拦截：第 {idx} 条规则监听 TCP 端口 {lport} 与本机 SSH 服务端口冲突，应用后会导致远程失联！"
            "如确需强制覆盖，请执行 iptmm apply --allow-ssh-port"
        )
    if rfam in ("v4", "v6"):
        rip = rhost
    else:
        cache_key = f"{rhost}:{lfam}"
        rip_val, err_msg = resolved_map.get(cache_key, (None, "未知解析错误"))
        if rip_val:
            rip = rip_val
            if dns_cache.get(cache_key) != rip:
                dns_cache[cache_key] = rip
                cache_dirty = True
        else:
            if mode == "sync":
                cached_ip = dns_cache.get(cache_key)
                if cached_ip:
                    print(f"WARN: 规则 #{idx} ({rhost}) 域名解析暂时失败，沿用上次缓存 IP {cached_ip}", file=sys.stderr)
                    rip = cached_ip
                else:
                    print(f"WARN: 规则 #{idx} ({rhost}) 无法解析且无缓存，已暂时跳过：{err_msg}", file=sys.stderr)
                    skipped += 1
                    continue
            else:
                raise RuntimeError(err_msg)
    if ipaddress.ip_address(rip) in BLOCKED_META_IPS:
        raise RuntimeError(f"安全拦截：第 {idx} 条规则目标地址解析为云平台实例元数据地址（{rip}），已拒绝挂载")
    item = (idx, lhost, lport, rip, rport, protos)
    if lfam == "v4":
        v4_rules.append(item)
    else:
        v6_rules.append(item)

if cache_dirty:
    save_dns_cache(dns_cache)

if mode == "check":
    print(f"OK resolved v4={len(v4_rules)} v6={len(v6_rules)}")
    raise SystemExit(0)

old_obj = {}
old_state = ""
if os.path.isfile(STATE_FILE):
    try:
        old_state = open(STATE_FILE, "r", encoding="utf-8").read().strip()
        old_obj = json.loads(old_state) if old_state else {}
    except Exception:
        old_obj = {}

desired_state = json.dumps({"snat": snat_mode, "v4": v4_rules, "v6": v6_rules}, sort_keys=True)
if mode == "sync" and old_state:
    v4_ok = (not v4_rules) or chains_intact_and_hoist(V4_BIN)
    v6_ok = (not v6_rules) or chains_intact_and_hoist(V6_BIN)
    if old_state == desired_state and v4_ok and v6_ok:
        extra = f" skipped={skipped}" if skipped else ""
        print(f"OK unchanged v4={len(v4_rules)} v6={len(v6_rules)}{extra}")
        raise SystemExit(0)

preserve_counters = mode in ("apply", "sync")

for fam, bin_name, items in (("v4", V4_BIN, v4_rules), ("v6", V6_BIN, v6_rules)):
    if not items:
        clear_family(bin_name)
        continue
    if not shutil.which(bin_name):
        raise RuntimeError(f"存在 {fam} 规则但系统缺少 {bin_name}")

    saved_cnt = collect_old_counters(bin_name, old_obj.get(fam) or []) if preserve_counters else {}

    # Prepare clean staging chains (*_S) while live chains keep serving traffic uninterrupted
    for tbl, parent, chain in HOOKS:
        stg = f"{chain}_S"
        remove_parent_jumps(bin_name, tbl, parent, stg)
        ipt_cmd(bin_name, ["-t", tbl, "-F", stg], ignore_err=True)
        ipt_cmd(bin_name, ["-t", tbl, "-X", stg], ignore_err=True)

    for tbl, _, chain in (("nat", "PREROUTING", "IPTMM_PRE"), ("nat", "POSTROUTING", "IPTMM_POST"), ("filter", "FORWARD", "IPTMM_FWD"), ("filter", "INPUT", "IPTMM_IN")):
        ipt_cmd(bin_name, ["-t", tbl, "-N", f"{chain}_S"])
    has_out = ipt_cmd(bin_name, ["-t", "nat", "-N", "IPTMM_OUT_S"], ignore_err=True).returncode == 0

    wildcard = "0.0.0.0" if fam == "v4" else "::"
    loopback_cidr = "127.0.0.0/8" if fam == "v4" else "::1/128"
    cidr = "/32" if fam == "v4" else "/128"
    any_loopback_v4 = False

    for idx, lhost, lport, rip, rport, protos in items:
        ip_obj = ipaddress.ip_address(rip)
        is_lo_v6 = (fam == "v6" and ip_obj.is_loopback)
        is_lo_v4 = (fam == "v4" and ip_obj.is_loopback)
        if is_lo_v4:
            any_loopback_v4 = True
        dst_nat = f"{rip}:{rport}" if fam == "v4" else f"[{rip}]:{rport}"
        nat_action = ["-j", "REDIRECT", "--to-ports", str(rport)] if is_lo_v6 else ["-j", "DNAT", "--to-destination", dst_nat]
        ct_dst = ["--ctorigdst", lhost] if lhost != wildcard else []

        for p in protos:
            tag = f"iptmm:{idx}:{p}"
            spec = (lhost, int(lport), rip, int(rport), p)

            if lhost == wildcard:
                pre_vars = [
                    ["-t", "nat", "-A", "IPTMM_PRE_S", "-m", "addrtype", "--dst-type", "LOCAL", "-p", p, "--dport", str(lport), "-m", "comment", "--comment", tag] + nat_action,
                    ["-t", "nat", "-A", "IPTMM_PRE_S", "-p", p, "--dport", str(lport), "-m", "comment", "--comment", tag] + nat_action,
                ]
            else:
                pre_vars = [
                    ["-t", "nat", "-A", "IPTMM_PRE_S", "-d", lhost, "-p", p, "--dport", str(lport), "-m", "comment", "--comment", tag] + nat_action,
                ]
            try_rule_variants(bin_name, with_cnt(pre_vars, saved_cnt.get(("IPTMM_PRE", *spec))))

            if has_out:
                out_cmd = ["-t", "nat", "-A", "IPTMM_OUT_S", "!", "-d", loopback_cidr, "-m", "addrtype", "--dst-type", "LOCAL"]
                if lhost != wildcard:
                    out_cmd += ["-d", lhost]
                out_cmd += ["-p", p, "--dport", str(lport), "-m", "comment", "--comment", tag] + nat_action
                try_rule_variants(bin_name, with_cnt([out_cmd], saved_cnt.get(("IPTMM_OUT", *spec))), ignore_all_err=True)

            in_ct = ["-t", "filter", "-A", "IPTMM_IN_S", "-p", p, "-m", "conntrack", "--ctstate", "DNAT"] + ct_dst + ["--ctorigdstport", str(lport), "-m", "comment", "--comment", tag, "-j", "ACCEPT"]
            try_rule_variants(bin_name, with_cnt([in_ct], saved_cnt.get(("IPTMM_IN", *spec))), ignore_all_err=True)

            fwd_ct = ["-t", "filter", "-A", "IPTMM_FWD_S", "-p", p, "-m", "conntrack", "--ctstate", "DNAT"] + ct_dst + ["--ctorigdstport", str(lport), "-m", "comment", "--comment", tag, "-j", "ACCEPT"]
            if not try_rule_variants(bin_name, with_cnt([fwd_ct], saved_cnt.get(("IPTMM_FWD", *spec))), ignore_all_err=True):
                fwd_d = ["-t", "filter", "-A", "IPTMM_FWD_S", "-d", f"{rip}{cidr}", "-p", p, "--dport", str(rport), "-m", "comment", "--comment", tag, "-j", "ACCEPT"]
                fwd_r = ["-t", "filter", "-A", "IPTMM_FWD_S", "-s", f"{rip}{cidr}", "-p", p, "--sport", str(rport), "-m", "conntrack", "--ctstate", "ESTABLISHED,RELATED", "-m", "comment", "--comment", f"{tag}:ret", "-j", "ACCEPT"]
                try_rule_variants(bin_name, with_cnt([fwd_d], saved_cnt.get(("IPTMM_FWD", *spec))))
                try_rule_variants(bin_name, with_cnt([fwd_r], saved_cnt.get(("IPTMM_FWD:ret", *spec))))

            if is_lo_v6 or is_lo_v4:
                continue

            post_action = ["-j", "MASQUERADE"]
            if snat_mode == "snat":
                out_ip = detect_out_ip(fam, rip)
                if out_ip:
                    post_action = ["-j", "SNAT", "--to-source", out_ip]
            post_vars = [
                ["-t", "nat", "-A", "IPTMM_POST_S", "-d", f"{rip}{cidr}", "-p", p, "--dport", str(rport), "-m", "conntrack", "--ctstate", "DNAT", "-m", "comment", "--comment", tag] + post_action,
                ["-t", "nat", "-A", "IPTMM_POST_S", "-d", f"{rip}{cidr}", "-p", p, "--dport", str(rport), "-m", "comment", "--comment", tag] + post_action,
            ]
            try_rule_variants(bin_name, with_cnt(post_vars, saved_cnt.get(("IPTMM_POST", *spec))))

    if any_loopback_v4:
        ipt_cmd(bin_name, ["-t", "filter", "-A", "IPTMM_IN_S", "!", "-i", "lo", "-d", "127.0.0.0/8", "-m", "conntrack", "!", "--ctstate", "DNAT", "-j", "DROP"], ignore_err=True)

    for tbl, stg in (("nat", "IPTMM_POST_S"), ("filter", "IPTMM_IN_S"), ("nat", "IPTMM_OUT_S")):
        if stg == "IPTMM_OUT_S" and not has_out:
            continue
        rc_s = ipt_cmd(bin_name, ["-t", tbl, "-S", stg], ignore_err=True)
        if rc_s.returncode == 0 and not any(ln.startswith("-A ") for ln in rc_s.stdout.splitlines()):
            ipt_cmd(bin_name, ["-t", tbl, "-A", stg, "-j", "RETURN"], ignore_err=True)

    if ipt_cmd(bin_name, ["-t", "filter", "-A", "IPTMM_FWD_S", "-m", "conntrack", "--ctstate", "RELATED", "-j", "ACCEPT"], ignore_err=True).returncode != 0:
        ipt_cmd(bin_name, ["-t", "filter", "-A", "IPTMM_FWD_S", "-m", "state", "--state", "RELATED", "-j", "ACCEPT"], ignore_err=True)

    # Zero-downtime atomic cutover: hook staging chain at #1 -> unhook & delete old chain -> rename staging to canonical name
    for tbl, parent, chain in HOOKS:
        if chain == "IPTMM_OUT" and not has_out:
            continue
        stg = f"{chain}_S"
        insert_parent_jump(bin_name, tbl, parent, stg)
        remove_parent_jumps(bin_name, tbl, parent, chain)
        ipt_cmd(bin_name, ["-t", tbl, "-F", chain], ignore_err=True)
        ipt_cmd(bin_name, ["-t", tbl, "-X", chain], ignore_err=True)
        ipt_cmd(bin_name, ["-t", tbl, "-E", stg, chain])

try:
    with open(STATE_FILE, "w", encoding="utf-8") as sf:
        sf.write(desired_state)
    os.chmod(STATE_FILE, 0o600)
except OSError:
    pass

extra = f" skipped={skipped}" if skipped else ""
print(f"OK applied v4={len(v4_rules)} v6={len(v6_rules)}{extra}")
PY
}

# ---------- Service management ----------
service_exists() {
  if [[ "$INIT" == "systemd" ]]; then
    [[ -f /etc/systemd/system/iptmm.service ]] || [[ "$(systemctl show iptmm -p LoadState --value 2>/dev/null)" == "loaded" ]]
  else
    [[ -f /etc/init.d/iptmm ]]
  fi
}

service_active() {
  if [[ "$INIT" == "systemd" ]]; then
    systemctl is-active --quiet iptmm 2>/dev/null
  else
    rc-service iptmm status >/dev/null 2>&1
  fi
}

write_service() {
  [[ -x "$MANAGER" ]] || install_manager >/dev/null 2>&1 || true
  if [[ "$INIT" == "systemd" ]]; then
    local tmp
    tmp="$(mktemp /etc/systemd/system/iptmm.service.XXXXXX)" || return 1
    cat > "$tmp" <<SERVICE
[Unit]
Description=Iptmm Kernel Port Forwarding (iptables/ip6tables)
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
UMask=0077
RemainAfterExit=yes
ExecStart=$MANAGER sync
ExecReload=$MANAGER sync
ExecStop=$MANAGER clear-runtime

[Install]
WantedBy=multi-user.target
SERVICE
    chmod 644 "$tmp"
    if [[ -f /etc/systemd/system/iptmm.service ]] && cmp -s "$tmp" /etc/systemd/system/iptmm.service; then
      rm -f "$tmp"
      return 0
    fi
    mv -f "$tmp" /etc/systemd/system/iptmm.service || { rm -f "$tmp"; return 1; }
    systemctl daemon-reload
  else
    local tmp_rc
    tmp_rc="$(mktemp /etc/init.d/iptmm.XXXXXX)" || return 1
    cat > "$tmp_rc" <<SERVICE
#!/sbin/openrc-run
name="iptmm"
description="Iptmm Kernel Port Forwarding"

depend() {
  need net
}

start() {
  ebegin "Applying iptmm forwarding rules"
  $MANAGER sync >/dev/null
  eend \$?
}

stop() {
  ebegin "Clearing iptmm forwarding rules"
  $MANAGER clear-runtime >/dev/null
  eend \$?
}
SERVICE
    chmod 755 "$tmp_rc"
    if [[ -f /etc/init.d/iptmm ]] && cmp -s "$tmp_rc" /etc/init.d/iptmm; then
      rm -f "$tmp_rc"
      return 0
    fi
    mv -f "$tmp_rc" /etc/init.d/iptmm || { rm -f "$tmp_rc"; return 1; }
  fi
}

svc() {
  local action="$1"
  if [[ "$INIT" == "systemd" ]]; then
    case "$action" in
      enable) systemctl enable iptmm >/dev/null 2>&1 ;;
      disable) systemctl disable iptmm >/dev/null 2>&1 ;;
      *) systemctl "$action" iptmm ;;
    esac
  else
    case "$action" in
      enable) rc-update add iptmm default >/dev/null 2>&1 ;;
      disable) rc-update del iptmm default >/dev/null 2>&1 ;;
      *) rc-service iptmm "$action" ;;
    esac
  fi
}

apply_config() {
  local backup="${1:-}" allow_ssh="${2:-0}"
  [[ -s "$CONF" ]] || { err "配置文件不存在：$CONF"; return 1; }
  if ! toml_validate "$CONF"; then
    err "TOML 校验失败"
    if [[ -n "$backup" && -s "$backup" ]]; then
      restore_config_file "$backup"
      warn "已恢复修改前配置：$backup"
    fi
    return 1
  fi

  rm -f "$RUNTIME_STOPPED"
  if [[ "$(toml_count "$CONF")" == "0" ]]; then
    ipt_engine clear >/dev/null 2>&1 || true
    rm -f "$SYSCTL_FILE"
    restore_unused_sysctls partial
    if service_exists; then
      svc stop >/dev/null 2>&1 || true
      svc disable >/dev/null 2>&1 || true
    fi
    warn "配置中没有启用的 [[rules]]；已清空运行时内核转发规则"
    return 0
  fi

  local res
  if res="$(IPTMM_ALLOW_SSH_PORT="$allow_ssh" ipt_engine apply 2>&1)"; then
    apply_sysctl_tuning
    write_service || true
    svc enable >/dev/null 2>&1 || true
    if ! service_active; then
      svc start >/dev/null 2>&1 || true
    fi
    ok "规则已应用到内核防火墙（$res）"
    return 0
  fi

  err "内核规则应用失败：$res"
  if [[ -n "$backup" && -s "$backup" ]]; then
    restore_config_file "$backup"
    warn "已回滚到修改前配置，正在检查并恢复旧规则"
    ipt_engine sync >/dev/null 2>&1 && ok "旧转发规则保持正常" || err "旧规则恢复失败，请检查配置"
  fi
  return 1
}

# ---------- Display & stats ----------
fetch_public_ip() {
  local family="$1" url out
  for url in https://ip.sb https://api64.ipify.org https://ifconfig.me https://icanhazip.com; do
    out=""
    if command -v curl >/dev/null 2>&1; then
      out="$(curl -"$family" -fsS --max-time 5 "$url" 2>/dev/null || true)"
    elif command -v wget >/dev/null 2>&1; then
      out="$(wget -"$family" -qO- -T 5 "$url" 2>/dev/null || true)"
    fi
    out="$(printf '%s' "$out" | tr -d '[:space:]')"
    if [[ "$family" == 4 && "$out" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then printf '%s' "$out"; return 0; fi
    if [[ "$family" == 6 && "$out" == *:* && "$out" =~ ^[0-9A-Fa-f:]+$ ]]; then printf '%s' "$out"; return 0; fi
  done
  return 1
}

local_public_ip() {
  command -v ip >/dev/null 2>&1 || return 1
  python3 - "$1" <<'PY' 2>/dev/null
import ipaddress, re, subprocess, sys
fam = sys.argv[1]
probe = "1.1.1.1" if fam == "4" else "2001:4860:4860::8888"
cands = []
r1 = subprocess.run(["ip", f"-{fam}", "-o", "route", "get", probe], capture_output=True, text=True)
m = re.search(r"\bsrc\s+([0-9A-Fa-f:.]+)", r1.stdout)
if m:
    cands.append(m.group(1))
r2 = subprocess.run(["ip", f"-{fam}", "-o", "addr", "show", "scope", "global"], capture_output=True, text=True)
for tok in re.findall(r"\binet6?\s+([0-9A-Fa-f:.]+)/\d+", r2.stdout):
    cands.append(tok)
for c in cands:
    try:
        if ipaddress.ip_address(c).is_global:
            print(c)
            raise SystemExit(0)
    except ValueError:
        pass
raise SystemExit(1)
PY
}

local_global_ip() {
  command -v ip >/dev/null 2>&1 || return 1
  ip -"$1" -o addr show scope global 2>/dev/null | awk '{print $4}' | head -n 1 | cut -d/ -f1
}

detect_local_ips() {
  [[ -n "$IPS_DONE" ]] && return 0
  echo "正在检测本机 IPv4 / IPv6 ..."
  IPS_FALLBACK=0
  V4="$(local_public_ip 4 || true)"
  V6="$(local_public_ip 6 || true)"
  if [[ -z "$V4" && "$IPTMM_NO_EXT_IP" != "1" ]]; then
    V4="$(fetch_public_ip 4 || true)"
  fi
  if [[ -z "$V6" && "$IPTMM_NO_EXT_IP" != "1" ]] && ipv6_kernel_available && ip -6 route show default 2>/dev/null | grep -q .; then
    V6="$(fetch_public_ip 6 || true)"
  fi
  if [[ -z "$V4" ]]; then V4="$(local_global_ip 4 || true)"; [[ -n "$V4" ]] && IPS_FALLBACK=1; fi
  if [[ -z "$V6" ]]; then V6="$(local_global_ip 6 || true)"; [[ -n "$V6" ]] && IPS_FALLBACK=1; fi
  IPS_DONE=1
  return 0
}

rule_kernel_stats() {
  local idx="$1" fam="$2" lport="${3:-}"
  python3 - "$idx" "$fam" "$lport" <<'PY'
import os, re, shutil, subprocess, sys

idx, fam, lport = sys.argv[1], sys.argv[2], sys.argv[3]
bin_name = (os.environ.get("IPTMM_V4_BIN") or "iptables") if fam == "v4" else (os.environ.get("IPTMM_V6_BIN") or "ip6tables")
if not shutil.which(bin_name):
    raise SystemExit(1)


def fmt_bytes(b):
    b = float(b)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if b < 1024.0 or unit == "TB":
            return f"{int(b)}B" if unit == "B" else f"{b:.1f}{unit}"
        b /= 1024.0


def list_chain(tbl, ch):
    res = subprocess.run([bin_name, "-w", "2", "-t", tbl, "-vnxL", ch], capture_output=True, text=True)
    if res.returncode != 0:
        res = subprocess.run([bin_name, "-t", tbl, "-vnxL", ch], capture_output=True, text=True)
    return res.stdout.splitlines() if res.returncode == 0 else []


stats = {}
# INPUT and FORWARD are mutually exclusive post-routing paths in Netfilter:
# remote targets hit IPTMM_FWD; same-host port hopping / loopback targets hit IPTMM_IN.
for ch in ("IPTMM_FWD", "IPTMM_IN"):
    for line in list_chain("filter", ch):
        for proto in ("tcp", "udp"):
            if re.search(rf"\biptmm:{re.escape(idx)}:{proto}(?::ret)?\b", line):
                parts = line.split()
                if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
                    pkts, bts = stats.get(proto, (0, 0))
                    stats[proto] = (pkts + int(parts[0]), bts + int(parts[1]))

# Fallback for stripped kernels lacking xt_comment
if not stats and lport:
    for line in list_chain("nat", "IPTMM_PRE"):
        if f"dpt:{lport}" in line and "iptmm:" not in line:
            parts = line.split()
            for proto in ("tcp", "udp"):
                if f" {proto} " in f" {line} " and len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
                    pkts, bts = stats.get(proto, (0, 0))
                    stats[proto] = (pkts + int(parts[0]), bts + int(parts[1]))

items = [f"{p.upper()}:{pkts}包/{fmt_bytes(bts)}" for p, (pkts, bts) in stats.items()]
if items:
    print("  ".join(items))
PY
}

show_rules_basic() {
  local i
  load_rules
  if ((${#EP_NAMES[@]} == 0)); then
    warn "配置中没有有效的 [[rules]] 转发规则"
    return 1
  fi
  echo
  for ((i=0; i<${#EP_NAMES[@]}; i++)); do
    printf '  [%d] %s\n' "$((i+1))" "${EP_NAMES[i]}"
    printf '      监听：%s（%s）\n' "${EP_LISTENS[i]}" "${EP_PROTOS[i]}"
    printf '      目标：%s\n' "${EP_REMOTES[i]}"
  done
  return 0
}

list_rules() {
  local i port host fam stats entry
  load_rules
  load_paused_rules
  if ((${#EP_NAMES[@]} == 0)); then
    warn "配置中没有有效的 [[rules]] 转发规则"
  else
    detect_local_ips
    echo
    echo "本机地址：IPv4 ${V4:-无}    IPv6 ${V6:-无}"
    if [[ "$IPS_FALLBACK" == 1 ]]; then warn "公网地址检测失败，已改用网卡地址"; fi
    echo
    for ((i=0; i<${#EP_NAMES[@]}; i++)); do
      port="$(endpoint_port "${EP_LISTENS[i]}")"
      host="$(listen_host "${EP_LISTENS[i]}")"
      fam="$(addr_family "${EP_LISTENS[i]}")"
      stats="$(rule_kernel_stats "$((i+1))" "$fam" "$port" 2>/dev/null || true)"
      if [[ -n "$stats" ]]; then
        printf '  [%d] %s   :%s -> %s   [%s]   (%s生效中%s)\n' "$((i+1))" "${EP_NAMES[i]}" "$port" "${EP_REMOTES[i]}" "${EP_PROTOS[i]}" "$G" "$N"
        printf '      内核统计：%s\n' "$stats"
      else
        printf '  [%d] %s   :%s -> %s   [%s]   (%s未应用%s)\n' "$((i+1))" "${EP_NAMES[i]}" "$port" "${EP_REMOTES[i]}" "${EP_PROTOS[i]}" "$R" "$N"
      fi
      if [[ "$fam" == "v6" ]]; then
        entry="${V6:-$host}"
        [[ "$host" != "::" ]] && entry="$host"
        printf '      v6 入口：[%s]:%s\n' "${entry:-服务器v6}" "$port"
      else
        entry="${V4:-$host}"
        [[ "$host" != "0.0.0.0" ]] && entry="$host"
        printf '      v4 入口：%s:%s\n' "${entry:-服务器IP}" "$port"
      fi
    done
    echo
    echo "提示：内核 NAT 仅支持同协议栈，且 [::] 仅处理 IPv6（不同于 Realmm 双栈；需同时转发 IPv4 请另加 0.0.0.0 规则）。"
  fi
  if ((${#PAUSED_NAMES[@]} > 0)); then
    echo
    echo "已暂停的规则（菜单 5 可恢复）："
    for ((i=0; i<${#PAUSED_NAMES[@]}; i++)); do
      printf '  [%d] %s   %s -> %s [%s]\n' "$((i+1))" "${PAUSED_NAMES[i]}" "${PAUSED_LISTENS[i]}" "${PAUSED_REMOTES[i]}" "${PAUSED_PROTOS[i]}"
    done
  fi
  return 0
}

# ---------- Rule CRUD ----------
pick_rule() {
  local prompt="$1" total
  load_rules
  total="${#EP_NAMES[@]}"
  (( total > 0 )) || { warn "没有可管理的转发规则"; return 1; }
  show_rules_basic
  echo
  read -r -p "$prompt（回车取消）：" IDX
  [[ "$IDX" =~ ^[0-9]+$ ]] || return 1
  (( IDX >= 1 && IDX <= total )) || { err "编号无效"; return 1; }
}

name_used() {
  local wanted="$1" ignore_active="${2:-0}" i
  load_rules
  load_paused_rules
  for ((i=0; i<${#EP_NAMES[@]}; i++)); do
    (( i + 1 == ignore_active )) && continue
    [[ "${EP_NAMES[i]}" == "$wanted" ]] && return 0
  done
  for ((i=0; i<${#PAUSED_NAMES[@]}; i++)); do [[ "${PAUSED_NAMES[i]}" == "$wanted" ]] && return 0; done
  return 1
}

next_rule_name() {
  local n i found
  load_rules
  load_paused_rules
  n=$((${#EP_NAMES[@]} + ${#PAUSED_NAMES[@]} + 1))
  while :; do
    found=0
    for ((i=0; i<${#EP_NAMES[@]}; i++)); do [[ "${EP_NAMES[i]}" == "规则$n" ]] && found=1; done
    for ((i=0; i<${#PAUSED_NAMES[@]}; i++)); do [[ "${PAUSED_NAMES[i]}" == "规则$n" ]] && found=1; done
    (( found == 0 )) && { printf '规则%s' "$n"; return; }
    n=$((n+1))
  done
}

prompt_domain_family() {
  local f_choice
  echo "域名目标使用的转发协议栈：1) IPv4（0.0.0.0，默认）  2) IPv6（[::]）" >&2
  read -r -p '请选择 [1-2]（回车=1）：' f_choice
  case "${f_choice:-1}" in
    1) printf 'v4' ;;
    2) printf 'v6' ;;
    *) return 1 ;;
  esac
}

add_rule() {
  ensure_toml_parser || return
  ensure_config_file
  toml_validate "$CONF" || return

  local name default remote rfam lfam target_fam listen port proto p_choice backup rhost
  default="$(next_rule_name)"
  while :; do
    read -r -p "规则名称（回车=$default）：" name
    name="${name:-$default}"
    name="$(sanitize_name "$name")"
    [[ -n "$name" && ${#name} -le 80 ]] || { err "名称不能为空且不能超过 80 个字符"; continue; }
    name_used "$name" && { err "名称已存在，请换一个"; continue; }
    break
  done

  read -r -p '目标地址（如 203.0.113.10:10081、[2001:db8::1]:443 或 ddns.example.com:443）：' remote
  valid_hostport "$remote" || { err "目标地址格式不正确"; return; }
  rfam="$(addr_family "$remote")"
  rhost="$(endpoint_host "$remote")"
  if [[ "$rhost" == "::1" ]]; then
    warn "提示：IPv6 回环目标 [::1] 将通过 REDIRECT 转发，请确保本机目标服务监听在 [::]:端口 而非仅 [::1]。"
  fi

  read -r -p '监听地址或端口（回车=随机端口；如 10081、0.0.0.0:10081、[::]:10081）：' listen
  if [[ -z "$listen" ]]; then
    target_fam="$rfam"
    if [[ "$target_fam" == "host" ]]; then
      target_fam="$(prompt_domain_family)" || { err "无效协议栈选项"; return; }
    fi
    port="$(random_port "$target_fam")" || { err "无法分配随机端口"; return; }
    if [[ "$target_fam" == "v6" ]]; then listen="[::]:$port"; else listen="0.0.0.0:$port"; fi
    echo "已分配随机端口：$port（监听 $listen）"
  elif [[ "$listen" =~ ^[0-9]+$ ]]; then
    valid_port "$listen" || { err "端口范围应为 1-65535"; return; }
    target_fam="$rfam"
    if [[ "$target_fam" == "host" ]]; then
      target_fam="$(prompt_domain_family)" || { err "无效协议栈选项"; return; }
    fi
    if [[ "$target_fam" == "v6" ]]; then listen="[::]:$((10#$listen))"; else listen="0.0.0.0:$((10#$listen))"; fi
  fi
  valid_hostport "$listen" || { err "监听地址格式不正确"; return; }
  lfam="$(addr_family "$listen")"
  if [[ "$lfam" == "host" ]]; then
    err "监听地址必须使用 IP（如 0.0.0.0:端口 或 [::]:端口）"
    return
  fi
  if [[ "$rfam" != "host" && "$lfam" != "$rfam" ]]; then
    err "iptables/ip6tables 仅支持同协议栈转发（$lfam -> $rfam 不可用）；跨栈转发请使用 Realmm"
    return
  fi
  if [[ "$lfam" == "v6" ]]; then
    echo "提示：ip6tables 中监听 [::] 仅处理 IPv6 流量（不同于 Realmm 双栈）；若还需转发 IPv4，请另加一条 0.0.0.0 规则。"
  fi
  echo "转发协议：1) TCP + UDP（默认）  2) 仅 TCP  3) 仅 UDP"
  read -r -p '请选择 [1-3]（回车=1）：' p_choice
  case "${p_choice:-1}" in
    1) proto="both" ;;
    2) proto="tcp" ;;
    3) proto="udp" ;;
    *) err "无效选项"; return ;;
  esac

  port="$(endpoint_port "$listen")"
  if port_conflict_in_config "$listen" 0 "$proto"; then
    err "端口 $port（$lfam/$proto）已与现有转发规则冲突"
    return
  fi
  confirm_system_port_ok "$port" "$lfam" "$proto" || { echo "已取消"; return; }

  backup="$(backup_config)" || { err "备份失败"; return; }
  toml_tool add "$CONF" "$name" "$listen" "$remote" "$proto" || {
    err "写入配置失败"
    [[ -n "$backup" ]] && restore_config_file "$backup"
    return
  }
  if apply_config "$backup"; then
    ok "已添加规则：$name"
  fi
}

edit_rule() {
  pick_rule "要修改的规则编号" || return
  local idx="$IDX" field value old_listen="${EP_LISTENS[IDX-1]}" old_remote="${EP_REMOTES[IDX-1]}" old_lfam backup lfam rfam target_fam new_port
  old_lfam="$(addr_family "$old_listen")"
  echo
  echo "1) 修改规则名称"
  echo "2) 修改监听地址"
  echo "3) 修改目标地址"
  echo "4) 修改协议（tcp / udp / both）"
  echo "0) 返回"
  read -r -p '请选择 [0-4]：' field
  case "$field" in
    1)
      read -r -p '新名称：' value
      value="$(sanitize_name "$value")"
      [[ -n "$value" && ${#value} -le 80 ]] || { err "名称不能为空且不能超过 80 个字符"; return; }
      [[ "$value" == "${EP_NAMES[idx-1]}" ]] && { echo "名称未变化"; return; }
      name_used "$value" "$idx" && { err "名称已存在"; return; }
      backup="$(backup_config)" || return
      toml_tool rename "$CONF" "$idx" "$value" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "改名失败"; return; }
      ok "已改名"
      return
      ;;
    2)
      rfam="$(addr_family "$old_remote")"
      read -r -p '新的监听地址或端口（如 10081、0.0.0.0:10081、[::]:10081）：' value
      if [[ "$value" =~ ^[0-9]+$ ]]; then
        valid_port "$value" || { err "端口范围应为 1-65535"; return; }
        target_fam="$rfam"
        [[ "$target_fam" == "host" ]] && target_fam="$old_lfam"
        if [[ "$target_fam" == "v6" ]]; then value="[::]:$((10#$value))"; else value="0.0.0.0:$((10#$value))"; fi
      fi
      valid_hostport "$value" || { err "监听地址格式不正确"; return; }
      lfam="$(addr_family "$value")"
      [[ "$lfam" != "host" ]] || { err "监听地址不能为域名"; return; }
      if [[ "$rfam" != "host" && "$lfam" != "$rfam" ]]; then
        err "不允许跨协议栈（$lfam -> $rfam）；跨栈请使用 Realmm"
        return
      fi
      new_port="$(endpoint_port "$value")"
      if port_conflict_in_config "$value" "$idx" "${EP_PROTOS[IDX-1]}"; then
        err "新监听地址 $value 与现有转发规则冲突"
        return
      fi
      if [[ "$value" != "$old_listen" ]]; then
        confirm_system_port_ok "$new_port" "$lfam" "${EP_PROTOS[IDX-1]}" || { echo "已取消"; return; }
      fi
      backup="$(backup_config)" || return
      toml_tool set "$CONF" "$idx" listen "$value" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "修改失败"; return; }
      ;;
    3)
      lfam="$old_lfam"
      read -r -p '新的目标地址：' value
      valid_hostport "$value" || { err "目标地址格式不正确"; return; }
      rfam="$(addr_family "$value")"
      if [[ "$rfam" != "host" && "$lfam" != "$rfam" ]]; then
        err "目标协议族（$rfam）与监听（$lfam）不一致；跨栈请使用 Realmm"
        return
      fi
      if [[ "$(endpoint_host "$value")" == "::1" ]]; then
        warn "提示：IPv6 回环目标 [::1] 将通过 REDIRECT 转发，请确保本机目标服务监听在 [::]:端口。"
      fi
      backup="$(backup_config)" || return
      toml_tool set "$CONF" "$idx" remote "$value" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "修改失败"; return; }
      ;;
    4)
      read -r -p '新协议（both / tcp / udp）：' value
      value="$(printf '%s' "$value" | tr 'A-Z' 'a-z')"
      [[ "$value" == "both" || "$value" == "tcp" || "$value" == "udp" ]] || { err "仅支持 both / tcp / udp"; return; }
      if port_conflict_in_config "$old_listen" "$idx" "$value"; then
        err "修改协议后与同端口其他规则冲突"
        return
      fi
      if [[ "$value" != "${EP_PROTOS[IDX-1]}" ]]; then
        confirm_system_port_ok "$(endpoint_port "$old_listen")" "$old_lfam" "$value" || { echo "已取消"; return; }
      fi
      backup="$(backup_config)" || return
      toml_tool set "$CONF" "$idx" proto "$value" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "修改失败"; return; }
      ;;
    0) return ;;
    *) err "无效选项"; return ;;
  esac
  if apply_config "$backup"; then
    ok "规则修改完成"
  fi
}

rename_rule() {
  pick_rule "要改名的规则编号" || return
  local idx="$IDX" name backup
  read -r -p '新名称：' name
  name="$(sanitize_name "$name")"
  [[ -n "$name" && ${#name} -le 80 ]] || { err "名称不能为空且不能超过 80 个字符"; return; }
  [[ "$name" == "${EP_NAMES[idx-1]}" ]] && { echo "名称未变化"; return; }
  name_used "$name" "$idx" && { err "名称已存在"; return; }
  backup="$(backup_config)" || return
  toml_tool rename "$CONF" "$idx" "$name" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "改名失败"; return; }
  ok "已改名"
}

delete_rule() {
  pick_rule "要删除的规则编号" || return
  local idx="$IDX" backup answer
  read -r -p "确认删除「${EP_NAMES[idx-1]}」？[y/N] " answer
  [[ "$answer" == y || "$answer" == Y ]] || { echo "已取消"; return; }
  backup="$(backup_config)" || return
  toml_tool delete "$CONF" "$idx" || { [[ -n "$backup" ]] && restore_config_file "$backup"; err "删除失败"; return; }
  if apply_config "$backup"; then ok "规则已删除"; fi
}

show_paused_rules() {
  local i
  load_paused_rules
  if ((${#PAUSED_NAMES[@]} == 0)); then warn "没有已暂停的规则"; return 1; fi
  echo
  echo "已暂停规则："
  for ((i=0; i<${#PAUSED_NAMES[@]}; i++)); do
    printf '  [%d] %s   %s -> %s [%s]\n' "$((i+1))" "${PAUSED_NAMES[i]}" "${PAUSED_LISTENS[i]}" "${PAUSED_REMOTES[i]}" "${PAUSED_PROTOS[i]}"
  done
}

pause_rule() {
  pick_rule "要暂停的规则编号" || return
  local idx="$IDX" rule_name="${EP_NAMES[IDX-1]}" backup
  backup="$(backup_config)" || { err "备份失败"; return; }
  if toml_tool pause "$CONF" "$idx"; then
    if apply_config "$backup"; then ok "规则已暂停：$rule_name"; fi
  else
    restore_config_file "$backup"
    err "暂停失败，已恢复原配置"
  fi
}

resume_rule() {
  show_paused_rules || return
  local idx rule_name paused_listen paused_port paused_fam paused_proto backup
  read -r -p '要恢复的规则编号（回车取消）：' idx
  [[ "$idx" =~ ^[0-9]+$ ]] || return
  (( idx >= 1 && idx <= ${#PAUSED_NAMES[@]} )) || { err "编号无效"; return; }
  rule_name="${PAUSED_NAMES[idx-1]}"
  paused_listen="${PAUSED_LISTENS[idx-1]}"
  paused_port="$(endpoint_port "$paused_listen")"
  paused_fam="$(addr_family "$paused_listen")"
  paused_proto="${PAUSED_PROTOS[idx-1]:-both}"
  if port_conflict_in_config "$paused_listen" 0 "$paused_proto"; then
    err "无法恢复：端口 $paused_port（$paused_fam/$paused_proto）已与当前启用规则冲突"
    return
  fi
  confirm_system_port_ok "$paused_port" "$paused_fam" "$paused_proto" || { echo "已取消"; return; }
  backup="$(backup_config)" || { err "备份失败"; return; }
  if toml_tool resume "$CONF" "$idx"; then
    if apply_config "$backup"; then ok "规则已恢复：$rule_name"; fi
  else
    restore_config_file "$backup"
    err "恢复失败，已恢复原配置"
  fi
}

manage_rule_state() {
  echo "1) 暂停一条规则"
  echo "2) 恢复一条已暂停规则"
  echo "3) 查看已暂停规则"
  echo "0) 返回"
  read -r -p '请选择 [0-3]：' state_choice
  case "$state_choice" in
    1) pause_rule ;;
    2) resume_rule ;;
    3) show_paused_rules ;;
    0) return ;;
    *) err "无效选项" ;;
  esac
}

sync_rules() {
  local ddns_mode=0
  [[ "${1:-}" == "--ddns" ]] && ddns_mode=1
  if (( ddns_mode )); then
    [[ -f "$RUNTIME_STOPPED" ]] && return 0
    if [[ "$INIT" == "systemd" ]] && service_exists && ! systemctl is-enabled --quiet iptmm 2>/dev/null; then
      return 0
    fi
  else
    rm -f "$RUNTIME_STOPPED"
  fi
  [[ -s "$CONF" ]] || { (( ! ddns_mode )) && err "配置文件不存在：$CONF"; return 1; }
  toml_validate "$CONF" >/dev/null || { (( ! ddns_mode )) && toml_validate "$CONF"; return 1; }
  if [[ "$(toml_count "$CONF")" == "0" ]]; then
    ipt_engine clear >/dev/null 2>&1 || true
    rm -f "$SYSCTL_FILE"
    restore_unused_sysctls partial
    (( ! ddns_mode )) && warn "当前无启用规则，已清空运行时链"
    return 0
  fi
  local res
  if res="$(ipt_engine sync 2>&1)"; then
    apply_sysctl_tuning
    (( ! ddns_mode )) && ok "规则热同步成功（$res）"
    return 0
  else
    (( ! ddns_mode )) && err "规则热同步失败：$res"
    return 1
  fi
}

reload_rules() {
  local allow_ssh="${1:-0}"
  [[ -s "$CONF" ]] || { err "配置文件不存在：$CONF"; return 1; }
  toml_validate "$CONF" || return 1
  rm -f "$RUNTIME_STOPPED"
  if [[ "$(toml_count "$CONF")" == "0" ]]; then
    ipt_engine clear >/dev/null 2>&1 || true
    rm -f "$SYSCTL_FILE"
    restore_unused_sysctls partial
    warn "当前无启用规则，已清空运行时链"
    return 0
  fi
  local res
  if res="$(IPTMM_ALLOW_SSH_PORT="$allow_ssh" ipt_engine reload 2>&1)"; then
    apply_sysctl_tuning
    ok "规则与 sysctl 已强制重载（$res）"
  else
    err "规则重载失败：$res"
    return 1
  fi
}

# ---------- Diagnostics & Tests ----------
tcp_probe() {
  python3 - "$1" "$2" <<'PY'
import errno, re, socket, sys, threading, time

s, fam_hint = sys.argv[1], sys.argv[2]
if s.startswith('['):
    m = re.fullmatch(r'\[([^]]+)\]:(\d+)', s)
    if not m:
        print("ERR bad_address"); raise SystemExit(2)
    host, port = m.group(1), int(m.group(2))
else:
    if s.count(':') != 1:
        print("ERR bad_address"); raise SystemExit(2)
    host, p = s.rsplit(':', 1)
    if not p.isdigit():
        print("ERR bad_port"); raise SystemExit(2)
    port = int(p)

af = socket.AF_INET if fam_hint == "v4" else (socket.AF_INET6 if fam_hint == "v6" else socket.AF_UNSPEC)
t0 = time.monotonic()
box = {}
def resolve_worker():
    try:
        box["infos"] = socket.getaddrinfo(host, port, af, socket.SOCK_STREAM)
    except BaseException as exc:
        box["err"] = exc

rt = threading.Thread(target=resolve_worker, daemon=True)
rt.start()
rt.join(4.0)
if rt.is_alive():
    print("DNS_FAIL lookup_timeout"); raise SystemExit(1)
try:
    if "err" in box:
        raise box["err"]
    infos = box.get("infos") or []
    last_err = None
    for family, socktype, proto, _, sockaddr in infos:
        try:
            with socket.socket(family, socktype, proto) as sock:
                sock.settimeout(4)
                sock.connect(sockaddr)
                ms = (time.monotonic() - t0) * 1000.0
                print(f"OK {ms:.1f}")
                raise SystemExit(0)
        except Exception as e:
            last_err = e
    if last_err:
        raise last_err
except socket.gaierror as e:
    print(f"DNS_FAIL {e}"); raise SystemExit(1)
except TimeoutError:
    print("TIMEOUT"); raise SystemExit(1)
except ConnectionRefusedError:
    print("REFUSED"); raise SystemExit(1)
except OSError as e:
    if e.errno == errno.ETIMEDOUT: print("TIMEOUT")
    elif e.errno == errno.ECONNREFUSED: print("REFUSED")
    else: print(f"ERR {e}")
    raise SystemExit(1)
PY
}

ping_probe() {
  local host="$1" fam="$2" output rc=0 loss recv stats av
  local -a cmd=(ping -n -c 4 -W 2)
  if ! command -v ping >/dev/null 2>&1; then
    warn "系统未安装 ping，跳过 ICMP 检测"
    return 2
  fi
  [[ "$fam" == "v6" || "$host" == *:* ]] && cmd+=(-6)
  output="$(LC_ALL=C "${cmd[@]}" -- "$host" 2>&1)" || rc=$?
  loss="$(printf '%s\n' "$output" | grep -Eo '[0-9]+([.][0-9]+)?% packet loss' | head -n 1 | grep -Eo '^[0-9]+([.][0-9]+)?')"
  recv="$(printf '%s\n' "$output" | sed -n 's/.*[ ,]\([0-9][0-9]*\) \(packets \)\{0,1\}received.*/\1/p' | head -n 1)"
  stats="$(printf '%s\n' "$output" | grep -E 'min/avg/max' | head -n 1 | sed 's/.*= *//; s/ *ms.*//')"
  IFS=/ read -r _ av _ _ <<< "$stats"
  if { [[ -n "$recv" ]] && (( recv > 0 )); } || { [[ -z "$recv" ]] && (( rc == 0 )); }; then
    ok "目标可达（丢包率 ${loss:-0}%，平均延迟 ${av:-?} ms）"
  else
    warn "目标未响应 ICMP（可能禁 Ping，丢包率 ${loss:-100}%）"
  fi
}

check_kernel_health() {
  local fwd4 fwd6 iface ara has_v4=0 has_v6=0 i
  load_rules
  for ((i=0; i<${#EP_LISTENS[@]}; i++)); do
    if [[ "${EP_LISTENS[i]}" == \[*\]* ]]; then has_v6=1; else has_v4=1; fi
  done
  fwd4="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)"
  if [[ "$fwd4" == "1" ]]; then
    ok "net.ipv4.ip_forward = 1"
  elif (( has_v4 )); then
    err "net.ipv4.ip_forward = $fwd4（存在 IPv4 规则但未开启 IPv4 转发）"
  else
    echo "net.ipv4.ip_forward = $fwd4"
  fi
  if ipv6_kernel_available; then
    fwd6="$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || echo 0)"
    if (( has_v6 )) && [[ "$fwd6" != "1" ]]; then
      err "net.ipv6.conf.all.forwarding = $fwd6（存在 IPv6 规则但未开启 IPv6 转发）"
    else
      echo "net.ipv6.conf.all.forwarding = $fwd6"
    fi
    iface="$(ip -6 route show default 2>/dev/null | awk '{for(j=1;j<=NF;j++) if($j=="dev"){print $(j+1); exit}}')"
    if [[ -n "$iface" && -r "/proc/sys/net/ipv6/conf/$iface/accept_ra" ]]; then
      ara="$(cat "/proc/sys/net/ipv6/conf/$iface/accept_ra" 2>/dev/null || echo 1)"
      if [[ "$fwd6" == "1" && "$ara" == "1" ]]; then
        warn "网卡 $iface 已开启 IPv6 转发但 accept_ra=1，SLAAC 默认路由可能过期丢失（建议设为 2）"
      fi
    fi
  fi
  if (( has_v4 )); then
    if iptables -S FORWARD 2>/dev/null | awk '/^-A FORWARD /{print; exit}' | grep -q 'IPTMM_FWD'; then
      ok "IPv4 FORWARD 链首位已挂载 IPTMM_FWD（兼容 Docker）"
    elif iptables -S FORWARD 2>/dev/null | grep -q 'IPTMM_FWD'; then
      warn "IPv4 FORWARD 链已存在 IPTMM_FWD 但不在第 1 位（可能被 Docker 重启抢占，建议执行菜单 7/21 同步自愈）"
    else
      warn "IPv4 FORWARD 链未挂载 IPTMM_FWD"
    fi
  fi
  if (( has_v6 )) && command -v ip6tables >/dev/null 2>&1; then
    if ip6tables -S FORWARD 2>/dev/null | awk '/^-A FORWARD /{print; exit}' | grep -q 'IPTMM_FWD'; then
      ok "IPv6 FORWARD 链首位已挂载 IPTMM_FWD"
    elif ip6tables -S FORWARD 2>/dev/null | grep -q 'IPTMM_FWD'; then
      warn "IPv6 FORWARD 链已存在 IPTMM_FWD 但不在第 1 位（建议执行菜单 7/21 同步自愈）"
    else
      warn "IPv6 FORWARD 链未挂载 IPTMM_FWD"
    fi
  fi
}

test_rules() {
  local i fam stats probe_out status detail host
  load_rules
  if ((${#EP_NAMES[@]} == 0)); then
    warn "配置中没有有效的 [[rules]] 转发规则"
    return
  fi
  echo "========== 连通性测试 =========="
  check_kernel_health
  for ((i=0; i<${#EP_NAMES[@]}; i++)); do
    fam="$(addr_family "${EP_LISTENS[i]}")"
    echo
    echo "[${EP_NAMES[i]}]  ${EP_LISTENS[i]} -> ${EP_REMOTES[i]} (${EP_PROTOS[i]})"
    stats="$(rule_kernel_stats "$((i+1))" "$fam" "$(endpoint_port "${EP_LISTENS[i]}")" 2>/dev/null || true)"
    if [[ -n "$stats" ]]; then
      ok "内核 NAT 规则已挂载：$stats"
    else
      err "内核 NAT 规则未挂载（请执行菜单 16 应用配置）"
    fi

    if [[ "${EP_PROTOS[i]}" != "udp" ]]; then
      probe_out="$(tcp_probe "${EP_REMOTES[i]}" "$fam" 2>/dev/null || true)"
      read -r status detail <<< "$probe_out"
      case "$status" in
        OK) ok "目标 TCP 端口连接成功（握手耗时 ${detail} ms）" ;;
        REFUSED) err "目标 TCP 端口连接被拒绝（Connection refused）" ;;
        TIMEOUT) err "目标 TCP 端口连接超时（timed out）" ;;
        DNS_FAIL) err "目标域名解析失败：$detail" ;;
        *) err "目标 TCP 端口连接失败：${detail:-未知错误}" ;;
      esac
    else
      warn "当前规则为纯 UDP，跳过 TCP 目标握手检测"
    fi

    host="$(endpoint_host "${EP_REMOTES[i]}")"
    [[ -n "$host" ]] && ping_probe "$host" "$fam"
  done
}

show_status() {
  echo "版本：$VERSION"
  echo "服务管理器：$INIT"
  if auto_update_enabled; then echo "自动更新：已开启（每日 $AUTO_UPDATE_TIME）"; else echo "自动更新：未开启"; fi
  echo "配置文件：$CONF"
  if service_exists; then
    if service_active; then ok "iptmm 开机持久化服务已激活"; else warn "iptmm 服务当前未激活"; fi
  else
    warn "iptmm 服务单元尚未生成（应用一次规则后自动创建）"
  fi
  echo
  echo "--- TOML 配置检查 ---"
  if [[ -s "$CONF" ]]; then toml_validate "$CONF" || true; else echo "配置文件尚不存在"; fi
  echo
  echo "--- 内核健康检查 ---"
  check_kernel_health
  echo
  echo "--- IPv4 IPTMM 规则 ---"
  iptables -t nat -vnL IPTMM_PRE 2>/dev/null || echo "(无 IPv4 规则)"
  iptables -t filter -vnL IPTMM_FWD 2>/dev/null || true
  iptables -t filter -vnL IPTMM_IN 2>/dev/null || true
  if command -v ip6tables >/dev/null 2>&1; then
    echo
    echo "--- IPv6 IPTMM 规则 ---"
    ip6tables -t nat -vnL IPTMM_PRE 2>/dev/null || echo "(无 IPv6 规则)"
    ip6tables -t filter -vnL IPTMM_FWD 2>/dev/null || true
    ip6tables -t filter -vnL IPTMM_IN 2>/dev/null || true
  fi
}

redact_diag_text() {
  python3 - 3<&0 <<'PY'
import ipaddress, os, re, sys

with os.fdopen(3, "r", encoding="utf-8", errors="replace") as fh:
    text = fh.read()


def mask_v4(m):
    s = m.group(0)
    try:
        ip = ipaddress.IPv4Address(s)
        if ip.is_unspecified or ip.is_loopback:
            return s
        parts = s.split(".")
        return f"{parts[0]}.{parts[1]}.x.x"
    except ValueError:
        return s


def mask_v6(m):
    s = m.group(0)
    try:
        ip = ipaddress.IPv6Address(s)
        if ip.is_unspecified or ip.is_loopback or ip.is_link_local:
            return s
        h = ip.exploded.split(":")
        return f"{h[0]}:{h[1]}:x:x::xxxx"
    except ValueError:
        return s


def mask_dom(m):
    s = m.group(0)
    low = s.lower()
    if low.startswith(("net.ipv4.", "net.ipv6.")) or low.endswith((".service", ".target", ".timer", ".toml", ".conf", ".log", ".env", ".state", ".json", ".sh")):
        return s
    return f"***.{m.group(1)}"


text = re.sub(
    r'(?i)\b([A-Za-z0-9_.-]*(?:password|passwd|pwd|token|secret|key|auth|credential|psk)[A-Za-z0-9_.-]*)\s*([=:])\s*("[^"]*"|\'[^\']*\'|(?:Bearer\s+|Basic\s+)?[^\s,;#\r\n]+)',
    r'\1\2"***"',
    text,
)
text = re.sub(r'\b(?:[A-Za-z0-9-]+\.)+([A-Za-z]{2,})(?=:\d+\b|["\';\s]|$)', mask_dom, text, flags=re.M)
text = re.sub(r'\b(?:\d{1,3}\.){3}\d{1,3}\b', mask_v4, text)
text = re.sub(r'(?<![0-9A-Fa-f:])[0-9A-Fa-f:]*:[0-9A-Fa-f:]*:[0-9A-Fa-f:]*(?![0-9A-Fa-f:])', mask_v6, text)
sys.stdout.write(text)
PY
}

collect_ai_diagnostics_raw() {
  echo "Iptmm: $VERSION | Init: $INIT | StoppedFlag: $([[ -f "$RUNTIME_STOPPED" ]] && echo yes || echo no)"
  detect_local_ips >/dev/null 2>&1 || true
  echo "IPv4: ${V4:-none} | IPv6: ${V6:-none} (fallback=$IPS_FALLBACK)"
  echo
  echo "--- /etc/iptmm/config.toml ---"
  if [[ -s "$CONF" ]]; then cat "$CONF"; else echo "(missing)"; fi
  echo
  check_kernel_health
  echo
  echo "--- iptables nat / filter ---"
  iptables -t nat -vnL PREROUTING --line-numbers 2>/dev/null | head -n 10 || true
  iptables -t nat -vnL IPTMM_PRE 2>/dev/null || true
  iptables -t nat -vnL IPTMM_POST 2>/dev/null || true
  iptables -t filter -vnL FORWARD --line-numbers 2>/dev/null | head -n 10 || true
  iptables -t filter -vnL IPTMM_FWD 2>/dev/null || true
  iptables -t filter -vnL IPTMM_IN 2>/dev/null || true
  echo
  echo "--- ip6tables nat / filter ---"
  ip6tables -t nat -vnL IPTMM_PRE 2>/dev/null || true
  ip6tables -t filter -vnL IPTMM_FWD 2>/dev/null || true
  ip6tables -t filter -vnL IPTMM_IN 2>/dev/null || true
}

show_ai_diagnostics() {
  local mode="${1:-prompt}" do_redact=1 ans
  if [[ "$mode" == "--raw" ]]; then
    do_redact=0
  elif [[ "$mode" == "--redact" ]]; then
    do_redact=1
  elif [[ -t 0 ]]; then
    read -r -p '是否对输出中的公网 IP 与域名自动脱敏？[Y/n] ' ans
    case "$ans" in n|N) do_redact=0 ;; esac
  fi
  echo "========== Iptmm 排障诊断摘要（可直接复制给 AI）=========="
  echo '```text'
  if (( do_redact )); then
    collect_ai_diagnostics_raw | redact_diag_text
  else
    collect_ai_diagnostics_raw
  fi
  echo '```'
}

# ---------- Full AI config / backup / DDNS ----------
view_config() {
  if [[ -s "$CONF" ]]; then
    echo "配置文件：$CONF"
    echo "------------------------------------------------"
    cat "$CONF"
  else
    warn "尚无 config.toml。"
  fi
}

edit_config() {
  ensure_toml_parser || return
  ensure_config_file
  local backup
  backup="$(backup_config)" || { err "备份失败"; return; }
  if command -v nano >/dev/null 2>&1; then nano "$CONF"
  elif command -v vi >/dev/null 2>&1; then vi "$CONF"
  else err "未安装 nano 或 vi"; return; fi
  if [[ -n "$backup" ]] && cmp -s "$backup" "$CONF"; then
    echo "配置未改动，无需重载"
    return
  fi
  apply_config "$backup"
}

import_config() {
  ensure_toml_parser || return
  local source tmp backup
  read -r -p '请输入 TOML 文件路径：' source
  [[ -s "$source" ]] || { err "文件不存在或为空"; return; }
  tmp="$(mktemp "$RULE_DIR/import.XXXXXX")" || return
  cp "$source" "$tmp" || { rm -f "$tmp"; return; }
  if ! toml_validate "$tmp"; then
    err "导入文件校验失败，原配置未改动"
    rm -f "$tmp"; return
  fi
  read -r -p '确认导入替换当前配置？[y/N] ' answer
  [[ "$answer" == y || "$answer" == Y ]] || { rm -f "$tmp"; echo "已取消"; return; }
  backup="$(backup_config)" || { rm -f "$tmp"; return; }
  chmod 600 "$tmp"
  mv -f "$tmp" "$CONF"
  apply_config "$backup"
}

export_config() {
  [[ -s "$CONF" ]] || { err "当前配置不存在"; return; }
  local out
  read -r -p "导出路径（回车默认 /root/iptmm-config-$(date +%Y%m%d-%H%M%S).toml）：" out
  out="${out:-/root/iptmm-config-$(date +%Y%m%d-%H%M%S).toml}"
  if cp -p "$CONF" "$out" && chmod 600 "$out"; then ok "已导出：$out"; else err "导出失败"; fi
}

validate_apply_menu() {
  [[ -s "$CONF" ]] || { err "配置文件不存在"; return; }
  toml_validate "$CONF" || return
  read -r -p '是否立即应用到内核防火墙？[y/N] ' answer
  [[ "$answer" == y || "$answer" == Y ]] || { echo "仅完成校验"; return; }
  local backup
  backup="$(backup_config)" || return
  apply_config "$backup"
}

restore_config() {
  local -a files=()
  local i source backup
  mapfile -t files < <(python3 - "$BACKUP_DIR" <<'PY'
import glob, os, sys
for path in sorted(glob.glob(os.path.join(sys.argv[1], "config-*.toml")), key=os.path.getmtime, reverse=True):
    print(path)
PY
)
  ((${#files[@]})) || { warn "没有找到配置备份"; return; }
  for ((i=0; i<${#files[@]}; i++)); do printf '  [%d] %s\n' "$((i+1))" "${files[i]}"; done
  read -r -p '选择编号（回车取消）：' idx
  [[ "$idx" =~ ^[0-9]+$ ]] && (( idx >= 1 && idx <= ${#files[@]} )) || return
  source="${files[idx-1]}"
  toml_validate "$source" || { err "备份文件校验失败"; return; }
  backup="$(backup_config)" || return
  cp -p "$source" "$CONF"
  apply_config "$backup"
}

ddns_sync_enabled() {
  if [[ "$INIT" == "systemd" ]]; then
    [[ -f "$DDNS_TIMER" ]] && systemctl is-enabled --quiet iptmm-ddns.timer 2>/dev/null
  else
    [[ -f /etc/cron.d/iptmm-ddns ]] || { command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -Fq "$DDNS_CRON_TAG"; }
  fi
}

manage_ddns_timer() {
  local choice
  if ddns_sync_enabled; then echo -e "DDNS 定时刷新：${G}已开启（每 5 分钟）${N}"; else echo -e "DDNS 定时刷新：${Y}已关闭${N}"; fi
  echo
  echo "1) 开启每 5 分钟自动解析域名目标并热更新"
  echo "2) 关闭 DDNS 定时刷新"
  echo "0) 返回"
  read -r -p '请选择 [0-2]：' choice
  case "$choice" in
    1)
      [[ -x "$MANAGER" ]] || install_manager >/dev/null 2>&1 || true
      if [[ "$INIT" == "systemd" ]]; then
        local tmp_s tmp_t
        tmp_s="$(mktemp /etc/systemd/system/iptmm-ddns.service.XXXXXX)" || return 1
        cat > "$tmp_s" <<SERVICE
[Unit]
Description=Iptmm DDNS Sync
After=network-online.target

[Service]
Type=oneshot
UMask=0077
TimeoutStartSec=45
ExecStart=$MANAGER sync --ddns
SERVICE
        chmod 644 "$tmp_s"
        mv -f "$tmp_s" "$DDNS_SERVICE" || { rm -f "$tmp_s"; return 1; }

        tmp_t="$(mktemp /etc/systemd/system/iptmm-ddns.timer.XXXXXX)" || return 1
        cat > "$tmp_t" <<TIMER
[Unit]
Description=Iptmm DDNS Sync Every 5 Minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
TIMER
        chmod 644 "$tmp_t"
        mv -f "$tmp_t" "$DDNS_TIMER" || { rm -f "$tmp_t"; return 1; }
        systemctl daemon-reload
        systemctl enable --now iptmm-ddns.timer >/dev/null 2>&1
      else
        if [[ -d /etc/cron.d ]]; then
          local tmp_c
          tmp_c="$(mktemp /etc/cron.d/iptmm-ddns.XXXXXX)" || return 1
          printf 'SHELL=/bin/sh\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n*/5 * * * * root %s sync --ddns >/dev/null 2>&1 %s\n' "$MANAGER" "$DDNS_CRON_TAG" > "$tmp_c"
          chmod 644 "$tmp_c"
          mv -f "$tmp_c" /etc/cron.d/iptmm-ddns || { rm -f "$tmp_c"; return 1; }
        else
          local cur
          cur="$(crontab -l 2>/dev/null | grep -Fv "$DDNS_CRON_TAG" || true)"
          { [[ -n "$cur" ]] && printf '%s\n' "$cur"; printf '*/5 * * * * %s sync --ddns >/dev/null 2>&1 %s\n' "$MANAGER" "$DDNS_CRON_TAG"; } | crontab -
        fi
        if [[ -f /etc/init.d/crond ]]; then
          rc-update add crond default >/dev/null 2>&1 || true
          rc-service crond start >/dev/null 2>&1 || true
        fi
      fi
      ok "已开启每 5 分钟 DDNS 热同步"
      ;;
    2)
      if [[ "$INIT" == "systemd" ]]; then
        systemctl disable --now iptmm-ddns.timer >/dev/null 2>&1 || true
        rm -f "$DDNS_SERVICE" "$DDNS_TIMER"
        systemctl daemon-reload
      fi
      rm -f /etc/cron.d/iptmm-ddns
      if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -Fq "$DDNS_CRON_TAG"; then
        local cur
        cur="$(crontab -l 2>/dev/null | grep -Fv "$DDNS_CRON_TAG" || true)"
        if [[ -n "$cur" ]]; then printf '%s\n' "$cur" | crontab -; else crontab -r >/dev/null 2>&1 || true; fi
      fi
      ok "已关闭 DDNS 定时刷新"
      ;;
    0) return ;;
    *) err "无效选项" ;;
  esac
}

uninstall_iptmm() {
  local answer
  read -r -p '确认清除所有 IPTMM 内核转发规则并停用持久化服务？输入 yes：' answer
  [[ "$answer" == yes ]] || { echo "已取消"; return; }
  ipt_engine clear >/dev/null 2>&1 || true
  if service_exists; then
    svc stop >/dev/null 2>&1 || true
    svc disable >/dev/null 2>&1 || true
  fi
  disable_auto_update >/dev/null 2>&1 || true
  if [[ "$INIT" == "systemd" ]]; then
    systemctl disable --now iptmm-ddns.timer >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/iptmm.service "$DDNS_SERVICE" "$DDNS_TIMER"
    systemctl daemon-reload
  else
    rm -f /etc/init.d/iptmm
  fi
  if [[ ! -f "$SYSCTL_SNAPSHOT" && -f "$SYSCTL_FILE" ]] && grep -q '^net\.ipv4\.conf\.all\.route_localnet = 1' "$SYSCTL_FILE" 2>/dev/null; then
    sysctl -w net.ipv4.conf.all.route_localnet=0 >/dev/null 2>&1 || true
  fi
  rm -f "$SYSCTL_FILE"
  restore_unused_sysctls uninstall
  rm -rf /run/iptmm "$RULE_DIR/.run"
  rm -f "$RUNTIME_STOPPED" "$DNS_CACHE" /etc/cron.d/iptmm-ddns /run/iptmm.state /tmp/.iptmm.state /run/iptmm.lock /tmp/.iptmm.lock
  if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -Fq "$DDNS_CRON_TAG"; then
    local cur
    cur="$(crontab -l 2>/dev/null | grep -Fv "$DDNS_CRON_TAG" || true)"
    if [[ -n "$cur" ]]; then printf '%s\n' "$cur" | crontab -; else crontab -r >/dev/null 2>&1 || true; fi
  fi
  read -r -p '同时删除 /etc/iptmm/config.toml？备份目录仍保留。[y/N] ' answer
  case "$answer" in y|Y) rm -f "$CONF" ;; esac
  ok "已清理 Iptmm 服务与内核规则"
}

# ---------- Header / self test ----------
header() {
  local status count=0 paused=0 has_v4=0 has_v6=0 v4_top=0 v6_top=0 v4_any=0 v6_any=0 i
  printf '\033[H\033[2J'
  echo "${B}================================================${N}"
  echo "${W}                 Iptmm $VERSION${N}"
  echo "${B}================================================${N}"
  if [[ -s "$CONF" ]] && toml_module_available; then
    count="$(toml_count "$CONF" 2>/dev/null || echo '?')"
    paused="$(toml_tool paused-count "$CONF" 2>/dev/null || echo '?')"
  else
    count="?"
    paused="?"
  fi

  if [[ -f "$RUNTIME_STOPPED" ]]; then
    status="${Y}已手动停用${N}"
  elif [[ "$count" =~ ^[1-9][0-9]*$ ]]; then
    load_rules
    for ((i=0; i<${#EP_LISTENS[@]}; i++)); do
      if [[ "${EP_LISTENS[i]}" == \[*\]* ]]; then has_v6=1; else has_v4=1; fi
    done
    if (( has_v4 )); then
      iptables -S FORWARD 2>/dev/null | grep -q 'IPTMM_FWD' && v4_any=1
      iptables -S FORWARD 2>/dev/null | awk '/^-A FORWARD /{print; exit}' | grep -q 'IPTMM_FWD' && v4_top=1
    else
      v4_any=1; v4_top=1
    fi
    if (( has_v6 )) && command -v ip6tables >/dev/null 2>&1; then
      ip6tables -S FORWARD 2>/dev/null | grep -q 'IPTMM_FWD' && v6_any=1
      ip6tables -S FORWARD 2>/dev/null | awk '/^-A FORWARD /{print; exit}' | grep -q 'IPTMM_FWD' && v6_top=1
    elif (( ! has_v6 )); then
      v6_any=1; v6_top=1
    fi
    if (( v4_top && v6_top )); then
      status="${G}规则已挂载${N}"
    elif (( v4_any && v6_any )); then
      status="${Y}链顺位后移（建议菜单 7 同步）${N}"
    elif (( (has_v4 && v4_any) || (has_v6 && v6_any) )); then
      status="${Y}部分挂载${N}"
    else
      status="${Y}未挂载规则${N}"
    fi
  elif iptables -S FORWARD 2>/dev/null | grep -q 'IPTMM_FWD' || { command -v ip6tables >/dev/null 2>&1 && ip6tables -S FORWARD 2>/dev/null | grep -q 'IPTMM_FWD'; }; then
    status="${G}规则已挂载${N}"
  else
    status="${Y}未挂载规则${N}"
  fi

  echo " 引擎：iptables / ip6tables（独立链 IPTMM_*）"
  echo " 状态：$status    管理器：$INIT    启用：$count 条 / 暂停：$paused 条"
  echo " 配置：$CONF"
  echo " 快捷命令：iptmm"
  echo "${B}------------------------------------------------${N}"
}

self_test() {
  local tmp="$1" testconf="$1/config.toml"
  mkdir -p "$tmp"
  [[ "$(addr_family "0.0.0.0:10081")" == "v4" ]] || return 1
  [[ "$(addr_family "[::]:10081")" == "v6" ]] || return 1
  [[ "$(addr_family "ddns.example.com:443")" == "host" ]] || return 1
  [[ "$(sanitize_name $'abc\033[31mdef\r\n')" == "abc[31mdef" ]] || return 1
  IPTMM_GH_PROXY="https://gh-proxy.com/"
  [[ "$(gh_url "https://github.com/a/b")" == "https://gh-proxy.com/https://github.com/a/b" ]] || return 1
  IPTMM_GH_PROXY=""

  cat > "$testconf" <<'TOML'
[network] # 网络总配置
default_proto = "both"
snat_mode = "auto"
manage_sysctl = true

[[rules]] # 第一条
listen = "0.0.0.0:10081"
remote = "203.0.113.10:10081"
proto = "both"

[[rules]]
listen = "[::]:20000"
remote = "[2001:db8::1]:443"
proto = "tcp"
TOML
  toml_validate "$testconf" || return 1
  [[ "$(toml_count "$testconf")" == 2 ]] || return 1
  toml_tool rename "$testconf" 1 "香港v4中转" || return 1
  toml_tool rename "$testconf" 2 "东京v6中转" || return 1
  toml_tool set "$testconf" 2 remote "[2001:db8::2]:8443" || return 1
  toml_tool set "$testconf" 2 proto "udp" || return 1
  toml_tool add "$testconf" "测试线路" "0.0.0.0:30000" "127.0.0.1:30001" "tcp" || return 1
  [[ "$(toml_count "$testconf")" == 3 ]] || return 1

  # 验证删除第 1 条规则时不会吞掉第 2 条规则的 b64 名称标记
  local boundary_conf="$tmp/boundary.toml"
  cp "$testconf" "$boundary_conf"
  toml_tool delete "$boundary_conf" 1 || return 1
  [[ "$(toml_count "$boundary_conf")" == 2 ]] || return 1
  CONF="$boundary_conf"
  load_rules
  [[ "${EP_NAMES[0]}" == "东京v6中转" ]] || return 1
  [[ "${EP_NAMES[1]}" == "测试线路" ]] || return 1

  # 验证连续暂停相邻规则（先暂停规则 2，再暂停规则 1）不会发生嵌套或误删
  toml_tool pause "$boundary_conf" 2 || return 1
  toml_tool pause "$boundary_conf" 1 || return 1
  [[ "$(toml_count "$boundary_conf")" == 0 ]] || return 1
  [[ "$(toml_tool paused-count "$boundary_conf")" == 2 ]] || return 1
  load_paused_rules
  [[ "${PAUSED_NAMES[0]}" == "东京v6中转" ]] || return 1
  [[ "${PAUSED_NAMES[1]}" == "测试线路" ]] || return 1
  toml_tool resume "$boundary_conf" 1 || return 1
  [[ "$(toml_count "$boundary_conf")" == 1 ]] || return 1
  [[ "$(toml_tool paused-count "$boundary_conf")" == 1 ]] || return 1
  # 删除紧邻在已暂停规则上方的启用规则，暂停规则必须完好保留
  toml_tool delete "$boundary_conf" 1 || return 1
  [[ "$(toml_count "$boundary_conf")" == 0 ]] || return 1
  [[ "$(toml_tool paused-count "$boundary_conf")" == 1 ]] || return 1

  # 验证 b64 名称标记与 [[rules]] 之间夹有普通注释时删除不残留污染下一条规则
  local gap_conf="$tmp/gap.toml"
  cat > "$gap_conf" <<'TOML'
# iptmm-name-b64: 6KeE5YiBMQ==
# 用户手写备注
[[rules]]
listen = "0.0.0.0:10001"
remote = "198.51.100.1:443"

[[rules]]
listen = "0.0.0.0:10002"
remote = "198.51.100.2:443"
TOML
  toml_tool delete "$gap_conf" 1 || return 1
  CONF="$gap_conf"
  load_rules
  [[ "${EP_NAMES[0]}" == "规则1" ]] || return 1

  toml_tool delete "$testconf" 3 || return 1
  [[ "$(toml_count "$testconf")" == 2 ]] || return 1

  # 跨协议栈（v6 -> v4）必须被明确拦截
  local cross_conf="$tmp/cross.toml"
  cat > "$cross_conf" <<'TOML'
[[rules]]
listen = "[::]:10028"
remote = "198.51.100.20:443"
TOML
  if toml_validate "$cross_conf" >/dev/null 2>&1; then return 1; fi

  # 配置文件内部重复/重叠端口冲突拦截，以及多公网 IP 同端口放行测试
  local dup_conf="$tmp/dup.toml" multi_ip_conf="$tmp/multi_ip.toml"
  cat > "$dup_conf" <<'TOML'
[[rules]]
listen = "0.0.0.0:10081"
remote = "198.51.100.1:443"
proto = "both"

[[rules]]
listen = "192.0.2.10:10081"
remote = "198.51.100.2:443"
proto = "tcp"
TOML
  if toml_validate "$dup_conf" >/dev/null 2>&1; then return 1; fi

  cat > "$multi_ip_conf" <<'TOML'
[[rules]]
listen = "192.0.2.10:10081"
remote = "198.51.100.1:443"
proto = "both"

[[rules]]
listen = "192.0.2.11:10081"
remote = "198.51.100.2:443"
proto = "both"
TOML
  toml_validate "$multi_ip_conf" || return 1

  # IPv6 端口范围与非法域名校验测试
  local bad_v6="$tmp/bad_v6.toml" bad_host="$tmp/bad_host.toml"
  printf '[[rules]]\nlisten = "[::]:0"\nremote = "[2001:db8::1]:443"\n' > "$bad_v6"
  if toml_validate "$bad_v6" >/dev/null 2>&1; then return 1; fi
  printf '[[rules]]\nlisten = "0.0.0.0:10081"\nremote = "bad..host:443"\n' > "$bad_host"
  if toml_validate "$bad_host" >/dev/null 2>&1; then return 1; fi

  # 行尾注释顶层表头保护测试
  local comment_conf="$tmp/comment.toml"
  cat > "$comment_conf" <<'TOML'
[[rules]]
listen = "0.0.0.0:10001"
remote = "198.51.100.1:443"

[network] # 网络注释
default_proto = "tcp"
TOML
  toml_tool delete "$comment_conf" 1 || return 1
  [[ "$(toml_count "$comment_conf")" == 0 ]] || return 1
  grep -q '\[network\] # 网络注释' "$comment_conf" || return 1
  grep -q 'default_proto = "tcp"' "$comment_conf" || return 1

  # 同端口不同协议族及 tcp/udp 独立协议冲突校验测试
  CONF="$testconf"
  port_conflict_in_config "0.0.0.0:10081" 0 "tcp" || return 1
  if port_conflict_in_config "[::]:10081" 0 "both"; then return 1; fi
  # testconf 中规则 2 当前为 [::]:20000 proto=udp，同端口添加 tcp 不冲突，添加 udp/both 冲突
  if port_conflict_in_config "[::]:20000" 0 "tcp"; then return 1; fi
  port_conflict_in_config "[::]:20000" 0 "udp" || return 1
  port_conflict_in_config "[::]:20000" 0 "both" || return 1

  toml_tool pause "$testconf" 1 || return 1
  [[ "$(toml_count "$testconf")" == 1 ]] || return 1
  [[ "$(toml_tool paused-count "$testconf")" == 1 ]] || return 1
  toml_tool resume "$testconf" 1 || return 1
  [[ "$(toml_count "$testconf")" == 2 ]] || return 1

  [[ "$AUTO_UPDATE_TIME" == "04:30" ]] || return 1
  local sha_sample="$tmp/sample.txt" calc_sha
  printf 'iptmm-sha-test\n' > "$sha_sample"
  calc_sha="$(file_sha256 "$sha_sample")"
  [[ "$calc_sha" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s  sample.txt\n' "$calc_sha" > "${sha_sample}.sha256"
  verify_script_sha256 "$sha_sample" 1 "file://${sha_sample}.sha256" || return 1
  printf '0000000000000000000000000000000000000000000000000000000000000000  sample.txt\n' > "${sha_sample}.sha256"
  if verify_script_sha256 "$sha_sample" 1 "file://${sha_sample}.sha256" >/dev/null 2>&1; then return 1; fi
  # 云平台实例元数据地址必须被拦截
  local meta_conf="$tmp/meta_ip.toml" meta_host_conf="$tmp/meta_host.toml"
  printf '[[rules]]\nlisten = "0.0.0.0:10081"\nremote = "169.254.169.254:80"\n' > "$meta_conf"
  if toml_validate "$meta_conf" >/dev/null 2>&1; then return 1; fi
  printf '[[rules]]\nlisten = "0.0.0.0:10081"\nremote = "metadata.google.internal:80"\n' > "$meta_host_conf"
  if toml_validate "$meta_host_conf" >/dev/null 2>&1; then return 1; fi

  # SSH 端口防失联保护测试（TCP/both 默认拦截，纯 UDP 放行，--allow-ssh-port 显式放行）
  local ssh_conf="$tmp/ssh_guard.toml" ssh_udp_conf="$tmp/ssh_udp.toml"
  printf '[[rules]]\nlisten = "0.0.0.0:2222"\nremote = "198.51.100.10:22"\nproto = "tcp"\n' > "$ssh_conf"
  printf '[[rules]]\nlisten = "0.0.0.0:2222"\nremote = "198.51.100.10:53"\nproto = "udp"\n' > "$ssh_udp_conf"
  CONF="$ssh_conf"
  if IPTMM_TEST_SSH_PORTS="2222" IPTMM_STATE_FILE="$tmp/st.json" IPTMM_LOCK_FILE="$tmp/lk" ipt_engine check >/dev/null 2>&1; then return 1; fi
  IPTMM_TEST_SSH_PORTS="2222" IPTMM_ALLOW_SSH_PORT="1" IPTMM_STATE_FILE="$tmp/st.json" IPTMM_LOCK_FILE="$tmp/lk" ipt_engine check >/dev/null || return 1
  CONF="$ssh_udp_conf"
  IPTMM_TEST_SSH_PORTS="2222" IPTMM_STATE_FILE="$tmp/st.json" IPTMM_LOCK_FILE="$tmp/lk" ipt_engine check >/dev/null || return 1
  IPTMM_TEST_SSH_PORTS="2222" port_is_ssh_protected 2222 tcp || return 1
  if IPTMM_TEST_SSH_PORTS="2222" port_is_ssh_protected 2222 udp; then return 1; fi

  local red_out
  red_out="$(printf 'IPv4: 203.0.113.10 | IPv6: 2001:db8::10\nremote = "sub.example.com:443"\napi_key = "ak_live_123"\naccess_token = "tok_456"\nclient_secret = '\''cs_789'\''\nprivate_key = "pk_abc"\nauthorization: Bearer jwt_xyz\nnet.ipv4.ip_forward = 1\nlisten = "0.0.0.0:10081"\n' | redact_diag_text)"
  [[ "$red_out" == *"203.0.x.x"* && "$red_out" == *"2001:0db8:x:x::xxxx"* && "$red_out" == *"***.com:443"* && "$red_out" == *'api_key="***"'* && "$red_out" == *'access_token="***"'* && "$red_out" == *'client_secret="***"'* && "$red_out" == *'private_key="***"'* && "$red_out" == *'authorization:"***"'* && "$red_out" == *"net.ipv4.ip_forward"* && "$red_out" == *"0.0.0.0:10081"* ]] || return 1
  show_usage | grep -q -- '--update-auto' || return 1
  show_usage | grep -q -- 'auto-update' || return 1
  show_usage | grep -q -- 'reload' || return 1
  echo "自检通过：TOML 边界与注释回溯、相邻暂停保护、跨栈与冲突校验、端口与域名校验、增删改查、暂停/恢复、代理前缀与自动更新均正常。"
}

# ---------- Main ----------
case "${1:-}" in
  --help|-h|help) show_usage; exit 0 ;;
  --version|-v) echo "Iptmm $VERSION"; exit 0 ;;
  --self-test)
    if ! toml_module_available; then echo "自检需要 Python tomllib 或 tomli"; exit 2; fi
    test_dir="$(mktemp -d /tmp/iptmm-selftest.XXXXXX)" || exit 1
    self_test "$test_dir"; rc=$?; rm -rf "$test_dir"; exit "$rc"
    ;;
  --update|update) update_script; exit $? ;;
  --update-auto) update_script --auto; exit $? ;;
  auto-update)
    case "${2:-status}" in
      on|enable) enable_auto_update; exit $? ;;
      off|disable) disable_auto_update; exit $? ;;
      status) show_auto_update_status; exit 0 ;;
      *) err "未知 auto-update 参数：${2:-}"; exit 2 ;;
    esac
    ;;
  list) ensure_toml_parser || exit 1; list_rules; exit $? ;;
  status) show_status; exit $? ;;
  test) ensure_toml_parser || exit 1; test_rules; exit $? ;;
  apply)
    ensure_toml_parser || exit 1
    [[ -s "$CONF" ]] || { err "配置文件不存在：$CONF"; exit 1; }
    bkp="$(backup_config)" || { err "备份失败"; exit 1; }
    allow_ssh_flag=0
    [[ "${2:-}" == "--allow-ssh-port" ]] && allow_ssh_flag=1
    apply_config "$bkp" "$allow_ssh_flag"; exit $?
    ;;
  sync) ensure_toml_parser || exit 1; sync_rules "${2:-}"; exit $? ;;
  reload)
    ensure_toml_parser || exit 1
    allow_ssh_flag=0
    [[ "${2:-}" == "--allow-ssh-port" ]] && allow_ssh_flag=1
    reload_rules "$allow_ssh_flag"; exit $?
    ;;
  clear-runtime) ipt_engine clear; exit $? ;;
  diag)
    if [[ "${2:-}" == "--raw" ]]; then show_ai_diagnostics --raw; else show_ai_diagnostics --redact; fi
    exit 0
    ;;
  "") ;;
  *) err "未知子命令：$1"; show_usage; exit 2 ;;
esac

install_manager
ensure_tools || warn "依赖未就绪；请确保已安装 python3、iptables 与 iproute2。"

while true; do
  header
  echo "${B}【规则管理】${N}"
  echo "  1) 查看规则与流量统计       2) 添加转发规则"
  echo "  3) 修改转发规则             4) 规则改名"
  echo "  5) 暂停 / 恢复规则          6) 删除转发规则"
  echo "  7) 刷新域名目标 / 热同步"
  echo "${B}【诊断与状态】${N}"
  echo "  8) 综合连通性测试           9) 服务与内核规则状态"
  echo " 10) 生成 AI 排障摘要        11) 仅清空运行时内核规则"
  echo "${B}【配置与备份】${N}"
  echo " 12) 查看完整 config.toml    13) 编辑完整 config.toml"
  echo " 14) 导入 AI 生成配置        15) 导出当前配置"
  echo " 16) 校验并应用配置          17) 从配置备份恢复"
  echo "${B}【服务与安装】${N}"
  echo " 18) 检查 / 安装系统依赖     19) 写入开机自启并应用"
  echo " 20) 停用并清除内核规则      21) 强制重载规则与 sysctl"
  echo " 22) 更新脚本 / 自动更新     23) DDNS 定时刷新开关"
  echo " 24) 卸载 iptmm 与清理        0) 退出"
  echo "${B}------------------------------------------------${N}"
  if ! read -r -p '请选择 [0-24]：' choice; then echo; exit 0; fi
  echo
  case "$choice" in
    1) list_rules ;;
    2) add_rule ;;
    3) edit_rule ;;
    4) rename_rule ;;
    5) manage_rule_state ;;
    6) delete_rule ;;
    7) sync_rules ;;
    8) test_rules ;;
    9) show_status ;;
    10) show_ai_diagnostics ;;
    11)
      if ipt_engine clear; then
        ok "已清空运行时 IPTMM_* 内核规则"
        ddns_sync_enabled && warn "提示：DDNS 定时同步处于开启状态，稍后可能自动重挂规则（彻底停用请使用菜单 20）"
      fi
      ;;
    12) view_config ;;
    13) edit_config ;;
    14) import_config ;;
    15) export_config ;;
    16) validate_apply_menu ;;
    17) restore_config ;;
    18) ensure_tools && ok "系统依赖已就绪" ;;
    19) ensure_config_file; apply_config "" ;;
    20)
      : > "$RUNTIME_STOPPED"
      chmod 600 "$RUNTIME_STOPPED" 2>/dev/null || true
      ipt_engine clear >/dev/null 2>&1 || true
      service_exists && svc stop >/dev/null 2>&1 || true
      service_exists && svc disable >/dev/null 2>&1 || true
      ok "已停用并清除内核规则"
      ;;
    21) reload_rules ;;
    22) manage_script_update ;;
    23) manage_ddns_timer ;;
    24) uninstall_iptmm ;;
    0) echo '再见'; exit 0 ;;
    *) warn '无效选项' ;;
  esac
  pause
done
