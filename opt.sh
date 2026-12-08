#!/usr/bin/env bash
# ==============================================================================
# 项目名称: 虎鲸直播加速 (Orca Live Accelerator)
# 功能描述: 专为高清直播推流、跨境低延迟传输与高并发网络转发设计的 Linux 一键调优脚本
# 支持用法:
#   执行优化: bash opt.sh
#   一键卸载: bash opt.sh uninstall
# ==============================================================================

set -Eeuo pipefail

# 颜色输出定义
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

log_info() { echo -e "${GREEN}==>${NC} $1"; }
log_warn() { echo -e "${YELLOW}[跳过/提示]${NC} $1"; }
log_err()  { echo -e "${RED}[错误]${NC} $1"; }

# 权限检查
if [ "$(id -u)" -eq 0 ]; then
  :
else
  log_err "请使用 root 权限运行此脚本 (例如: sudo bash $0)"
  exit 1
fi

# 常见直播推流与网络转发服务列表（可按需增删）
TARGET_SERVICES=("nginx" "srs" "xray" "sing-box" "caddy" "haproxy" "gost" "trojan-go" "v2ray")

# ==============================================================================
# 卸载与恢复默认函数
# ==============================================================================
uninstall_opt() {
  log_info "开始卸载【虎鲸直播加速】并恢复系统默认配置..."

  rm -f /etc/sysctl.d/99-orca-live-opt.conf
  rm -f /etc/sysctl.d/99-net-opt.conf
  rm -f /etc/security/limits.d/99-orca-live.conf

  for svc in "${TARGET_SERVICES[@]}"; do
    if [ -d "/etc/systemd/system/${svc}.service.d" ]; then
      rm -f "/etc/systemd/system/${svc}.service.d/orca-limits.conf"
      rmdir --ignore-fail-on-non-empty "/etc/systemd/system/${svc}.service.d" 2>/dev/null || true
    fi
  done

  if systemctl list-unit-files | grep -q "^zram-auto.service"; then
    systemctl disable --now zram-auto.service 2>/dev/null || true
  fi
  rm -f /etc/systemd/system/zram-auto.service

  sysctl --system >/dev/null 2>&1 || true
  systemctl daemon-reload 2>/dev/null || true

  echo -e "${GREEN}[OK] 卸载完成，已恢复默认配置！${NC}"
  exit 0
}

if [ "${1:-}" = "uninstall" ]; then
  uninstall_opt
fi

# ==============================================================================
# 1. 内核网络栈调优 (BBR + 32MB 大缓冲区 + 低延迟参数)
# ==============================================================================
log_info "1. 正在应用内核网络优化 (BBR + 32MB 大缓冲区)..."
modprobe tcp_bbr 2>/dev/null || true

cat > /etc/sysctl.d/99-orca-live-opt.conf <<'SYSCTL'
# 队列调度与拥塞控制
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# 扩大收发缓冲区上限至 32MB，应对 1080P/4K 直播突发码率
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.ipv4.tcp_rmem = 4096 87380 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
net.ipv4.udp_rmem_min = 8192
net.ipv4.udp_wmem_min = 8192

# 低延迟与快速建连优化
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_notsent_lowat = 131072

# 高并发连接队列与端口复用
net.core.somaxconn = 4096
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.ip_local_port_range = 10240 65535
SYSCTL

# 兼容容器环境，防止个别只读参数导致脚本退出
sysctl --system >/dev/null 2>&1 || log_warn "部分内核参数受限于当前虚拟化环境，已跳过只读项"

# ==============================================================================
# 2. 全局及多服务文件句柄上限自动识别与扩容
# ==============================================================================
log_info "2. 正在提升系统及直播/转发服务的文件句柄上限..."

# 写入系统级全局 limits（兼容手动运行的 FFmpeg / OBS 推流进程）
mkdir -p /etc/security/limits.d
cat > /etc/security/limits.d/99-orca-live.conf <<'GLOBAL_LIM'
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
GLOBAL_LIM

DETECTED_SERVICES=()

# 自动扫描存在的 systemd 服务并注入高并发句柄配置
if command -v systemctl >/dev/null 2>&1; then
  for svc in "${TARGET_SERVICES[@]}"; do
    if systemctl list-unit-files "${svc}.service" >/dev/null 2>&1 && \
       systemctl list-unit-files "${svc}.service" | grep -q "${svc}.service"; then
      mkdir -p "/etc/systemd/system/${svc}.service.d"
      cat > "/etc/systemd/system/${svc}.service.d/orca-limits.conf" <<'LIM'
[Service]
LimitNOFILE=1048576
LimitNPROC=1048576
LIM
      DETECTED_SERVICES+=("$svc")
    fi
  done
  systemctl daemon-reload >/dev/null 2>&1 || true
fi

if [ ${#DETECTED_SERVICES[@]} -gt 0 ]; then
  echo "   已自动识别并配置服务: ${DETECTED_SERVICES[*]}"
else
  log_warn "未检测到预设的 systemd 直播/转发服务，已应用系统级全局句柄优化"
fi

# ==============================================================================
# 3. 智能 ZRAM 内存压缩 (仅物理内存 <= 2GB 且无 Swap 时自动启用)
# ==============================================================================
log_info "3. 正在检测内存并配置 ZRAM 压缩..."
MEM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
HAS_SWAP=$(swapon --show --noheadings 2>/dev/null || true)

if [ "$MEM_MB" -le 2048 ] && [ -z "$HAS_SWAP" ]; then
  ZSIZE=$(( MEM_MB / 2 * 1024 * 1024 ))
  cat > /etc/systemd/system/zram-auto.service <<ZRAM
[Unit]
Description=Enable ZRAM for Orca Live Accelerator
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'modprobe zram && (echo lz4 > /sys/block/zram0/comp_algorithm || true) && echo ${ZSIZE} > /sys/block/zram0/disksize && mkswap /dev/zram0 && swapon -p 100 /dev/zram0'
ExecStop=/bin/sh -c 'swapoff /dev/zram0 2>/dev/null || true; rmmod zram 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
ZRAM
  systemctl daemon-reload >/dev/null 2>&1 || true
  if systemctl enable --now zram-auto.service >/dev/null 2>&1; then
    echo "   已启用 $((MEM_MB / 2))MB ZRAM 内存压缩 (算法: lz4)"
  else
    log_warn "ZRAM 启用失败（部分 OpenVZ/LXC 容器不支持内核模块），已安全跳过"
    rm -f /etc/systemd/system/zram-auto.service
  fi
else
  log_warn "当前内存 (${MEM_MB}MB) 充足或已存在 Swap，跳过 ZRAM 配置"
fi

# ==============================================================================
# 4. 清理冗余系统日志并平滑重载已识别的运行中服务
# ==============================================================================
log_info "4. 正在清理冗余日志并应用服务配置..."
journalctl --vacuum-size=50M >/dev/null 2>&1 || true

for svc in "${DETECTED_SERVICES[@]}"; do
  if systemctl is-active --quiet "$svc"; then
    # 优先使用 reload 实现零断流平滑加载，不支持 reload 的服务自动降级为 restart
    if systemctl reload "$svc" >/dev/null 2>&1; then
      echo "   已平滑重载 (reload) 运行中的服务: $svc"
    elif systemctl restart "$svc" >/dev/null 2>&1; then
      echo "   已重启 (restart) 运行中的服务: $svc"
    else
      log_warn "服务 $svc 重载失败，请手动检查其配置文件"
    fi
  else
    log_warn "服务 $svc 当前未运行，配置已生效（下次启动时自动应用）"
  fi
done

# ==============================================================================
# 5. 优化结果验证
# ==============================================================================
log_info "5. 最终状态验证"
CURRENT_CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "未知")
CURRENT_QDISC=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "未知")
echo "   当前拥塞控制算法 : ${CURRENT_CC}"
echo "   当前队列调度算法 : ${CURRENT_QDISC}"
echo -e "${GREEN}[OK] 虎鲸直播加速 (Orca Live Accelerator) 优化全部完成！${NC}"
