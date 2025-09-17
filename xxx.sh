#!/usr/bin/env bash
# bt_repair.sh - Repair/Reset BT-Panel safely
# Author: you
set -Eeuo pipefail

# ===== 默认参数 =====
PORT="${PORT:-8888}"
REBUILD_DB="no"         # --rebuild-db 开启
KEEP_SSL="no"           # --keep-ssl 开启后不删除 ssl.pl
KEEP_ADMIN_PATH="no"    # --keep-admin-path 开启后不删除 admin_path.pl
OPEN_FIREWALL="yes"     # --no-firewall 可关闭放行
QUIET_INSTALL="yes"     # 安装依赖静默

PANEL_DIR="/www/server/panel"
DATA_DIR="${PANEL_DIR}/data"
DB_FILE="${DATA_DIR}/default.db"
BK_DIR="/www/backup/panel_repair_$(date +%F-%H%M%S)"

# ===== 工具函数 =====
have(){ command -v "$1" >/dev/null 2>&1; }
say(){ echo -e "\033[1;32m[+] $*\033[0m"; }
warn(){ echo -e "\033[1;33m[!] $*\033[0m"; }
err(){ echo -e "\033[1;31m[✗] $*\033[0m" >&2; }
die(){ err "$*"; exit 1; }

usage(){
cat <<EOF
Usage: $0 [options]

Options:
  --rebuild-db          重建面板数据库（会重置面板账号/密码；网站/DB文件不受影响）
  --port <n>            设置面板端口（默认 8888）
  --keep-ssl            保留面板 https（默认修复时关闭，按 http 访问更稳定）
  --keep-admin-path     保留安全入口（默认移除入口，避免拦截）
  --no-firewall         不修改防火墙
  -h, --help            显示帮助

示例：
  # 只恢复可访问（不重建 DB）
  bash bt_repair.sh

  # 重建全新面板数据库 + 端口 8888
  bash bt_repair.sh --rebuild-db --port 8888
EOF
}

# ===== 解析参数 =====
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rebuild-db) REBUILD_DB="yes"; shift ;;
    --port) PORT="${2:-}"; [[ -n "$PORT" ]] || die "缺少端口"; shift 2 ;;
    --keep-ssl) KEEP_SSL="yes"; shift ;;
    --keep-admin-path) KEEP_ADMIN_PATH="yes"; shift ;;
    --no-firewall) OPEN_FIREWALL="no"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数：$1（-h 查看帮助）" ;;
  esac
done

# ===== 前置检查 =====
[[ $EUID -eq 0 ]] || die "请用 root 执行（sudo -i）"
[[ -d "$DATA_DIR" ]] || die "未找到 ${DATA_DIR}，宝塔未安装？"

PKG_INSTALL(){
  if have dnf; then dnf -y install "$@" >/dev/null 2>&1 || dnf -y install "$@"
  elif have yum; then yum -y install "$@" >/dev/null 2>&1 || yum -y install "$@"
  elif have apt-get; then apt-get update -y && apt-get install -y "$@"
  else die "找不到包管理器（dnf/yum/apt-get）"
  fi
}
have curl || { say "安装 curl"; PKG_INSTALL curl; }
have tar  || PKG_INSTALL tar
have unzip || PKG_INSTALL unzip
have ss || have netstat || PKG_INSTALL iproute

# ===== 备份关键文件 =====
say "备份关键文件到 ${BK_DIR}"
mkdir -p "$BK_DIR"
for f in "$DB_FILE" "${DATA_DIR}/port.pl" "${DATA_DIR}/ssl.pl" \
         "${DATA_DIR}/admin_path.pl" "${DATA_DIR}/domain.conf" \
         "${DATA_DIR}/limitip.conf"; do
  [[ -e "$f" ]] && cp -a "$f" "$BK_DIR"/
done

# ===== 恢复为“可访问默认状态” =====
say "设置端口为 ${PORT}"
echo "$PORT" > "${DATA_DIR}/port.pl"

if [[ "$KEEP_SSL" == "no" ]]; then
  say "关闭面板 SSL（删除 ssl.pl，按 http 访问）"
  rm -f "${DATA_DIR}/ssl.pl"
else
  warn "保留面板 SSL（可能因证书/反代配置导致访问异常）"
fi

if [[ "$KEEP_ADMIN_PATH" == "no" ]]; then
  say "移除安全入口（admin_path.pl）"
  rm -f "${DATA_DIR}/admin_path.pl"
else
  warn "保留安全入口"
fi

say "清空绑定域名限制 / IP 白名单"
:> "${DATA_DIR}/domain.conf"
:> "${DATA_DIR}/limitip.conf"

# ===== 是否重建面板数据库 =====
if [[ "$REBUILD_DB" == "yes" ]]; then
  warn "重建面板数据库：删除 ${DB_FILE}"
  rm -f "$DB_FILE"
  say "运行官方修复/更新脚本以初始化全新数据库"
  curl -fsSL http://download.bt.cn/install/update_panel.sh | bash \
    || curl -fsSL http://download.bt.cn/install/install_panel.sh | bash
else
  warn "未选择 --rebuild-db，不动 ${DB_FILE}"
fi

# ===== 重启面板 =====
say "重启面板"
if ! /etc/init.d/bt restart 2>/dev/null; then
  bt restart 2>/dev/null || true
fi

# ===== 防火墙放行端口 =====
if [[ "$OPEN_FIREWALL" == "yes" ]]; then
  say "放行防火墙端口 ${PORT}/tcp（firewalld/ufw/iptables）"
  if have firewall-cmd; then
    firewall-cmd --permanent --add-port=${PORT}/tcp >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  elif have ufw; then
    ufw allow ${PORT}/tcp >/dev/null 2>&1 || true
  else
    iptables -I INPUT -p tcp --dport ${PORT} -j ACCEPT >/dev/null 2>&1 || true
  fi
else
  warn "已跳过防火墙开放（--no-firewall）"
fi

# ===== 自检并输出登录信息 =====
SCHEME="http"; [[ -f "${DATA_DIR}/ssl.pl" ]] && SCHEME="https"

say "自检端口监听"
if have ss; then
  ss -ltnp | grep -E ":${PORT}\b" || warn "未看到端口监听（稍等 3~5 秒再试）"
else
  netstat -ltnp | grep -E ":${PORT}\b" || warn "未看到端口监听"
fi

PUBIP="$(curl -s http://ipinfo.io/ip || curl -s ifconfig.me || hostname -I | awk '{print $1}')"
echo
say "面板访问地址： ${SCHEME}://${PUBIP}:${PORT}/"
echo

say "打印/重置面板登录信息（如跳过重建 DB 也可用）"
if ! bt default 2>/dev/null; then
  /etc/init.d/bt default 2>/dev/null || warn "bt default 执行失败，可手动运行查看"
fi

say "备份位置：${BK_DIR}"
say "完成。"
