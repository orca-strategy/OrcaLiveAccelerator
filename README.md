# 🐋 虎鲸直播加速 (Orca Live Accelerator)

[English](./README_EN.md) | 简体中文

专为**高清直播推流、跨境低延迟传输与高并发网络转发**设计的 Linux 服务器一键内核与系统调优脚本。通过启用 BBR 拥塞控制、扩大 TCP/UDP 缓冲区、优化句柄上限及智能 ZRAM 内存压缩，显著降低晚高峰丢包与卡顿率，提升推拉流稳定性。

---

## ✨ 核心优化特性

* **🚀 BBR 拥塞控制与 FQ 队列**：启用 Google BBR 算法与 `fq` 调度器，大幅提升高延迟、跨网环境下的带宽利用率与抗丢包能力。
* **📦 32MB 超大收发缓冲区**：将 `rmem_max` / `wmem_max` 提升至 `33554432`（32MB），有效应对 1080P/4K 高码率直播流突发流量，避免缓冲区溢出丢包。
* **⚡ 低延迟 TCP 协议栈调优**：关闭空闲慢启动（`tcp_slow_start_after_idle=0`）、开启 MTU 路径探测（`tcp_mtu_probing=1`）及 TCP Fast Open，降低首屏加载与重连耗时。
* **🔓 高并发连接与句柄扩容**：提升 `somaxconn` 与系统文件句柄上限至 `1048576`，轻松承载高并发连接请求。
* **🧠 智能 ZRAM 内存压缩**：自动检测服务器内存，当物理内存 `<= 2GB` 且未配置 Swap 时，自动创建基于 `lz4` 算法的 ZRAM 内存交换区，防止小内存 VPS 因 OOM（内存溢出）导致推流中断。

---

## 🛠️ 环境要求

* **操作系统**：主流 Linux 发行版（Ubuntu 20.04+ / Debian 10+ / CentOS 8+ / Rocky Linux / AlmaLinux）
* **内核版本**：Linux Kernel `4.9+`（支持 BBR 拥塞控制）
* **权限要求**：需使用 `root` 权限执行
* **虚拟化支持**：支持 KVM / VMware / 物理机（注：部分 OpenVZ / LXC 容器可能无法修改内核参数或加载 ZRAM 模块，脚本会自动兼容跳过）

---

## 🚀 快速开始

### 方式一：本地一键部署（推荐）

登录服务器后，直接复制并运行以下命令：

```bash
cat > /root/opt.sh <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
[ "\$(id -u)" -eq 0 ] || { echo "请用 root 运行"; exit 1; }

echo "==> 1. 内核网络优化 (BBR + 大缓冲区)"
modprobe tcp_bbr 2>/dev/null || true
cat > /etc/sysctl.d/99-net-opt.conf <<'SYSCTL'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.ipv4.tcp_rmem = 4096 87380 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_notsent_lowat = 131072
net.core.somaxconn = 4096
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.ip_local_port_range = 10240 65535
SYSCTL
sysctl --system >/dev/null

echo "==> 2. 提高服务文件句柄上限"
mkdir -p /etc/systemd/system/xray.service.d
cat > /etc/systemd/system/xray.service.d/limits.conf <<'LIM'
[Service]
LimitNOFILE=1048576
LIM

echo "==> 3. ZRAM 压缩内存 (仅内存 <= 2GB 且无 swap 时启用)"
MEM_MB=\$(awk '/MemTotal/ {print int(\$2/1024)}' /proc/meminfo)
if [ "\(MEM_MB" -le 2048 ] && [ -z "\)(swapon --show --noheadings)" ]; then
  ZSIZE=\$(( MEM_MB / 2 * 1024 * 1024 ))
  cat > /etc/systemd/system/zram-auto.service <<ZRAM
[Unit]
Description=Enable ZRAM
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'modprobe zram && (echo lz4 > /sys/block/zram0/comp_algorithm || true) && echo \${ZSIZE} > /sys/block/zram0/disksize && mkswap /dev/zram0 && swapon -p 100 /dev/zram0'
ExecStop=/bin/sh -c 'swapoff /dev/zram0; rmmod zram || true'

[Install]
WantedBy=multi-user.target
ZRAM
  systemctl daemon-reload
  systemctl enable --now zram-auto.service || echo "ZRAM 启用失败（部分 OpenVZ/LXC 虚拟化不支持），已跳过"
else
  echo "已有 swap 或内存充足，跳过"
fi

echo "==> 4. 清理日志并重载服务"
journalctl --vacuum-size=50M >/dev/null 2>&1 || true
systemctl daemon-reload
systemctl restart xray 2>/dev/null || true

echo "==> 验证结果"
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
echo "[OK] 虎鲸直播加速优化完成"
EOF
bash /root/opt.sh
```

### 方式二：通过 GitHub 远程拉取运行（上传仓库后可用）

```bash
bash <(curl -fsSL https://githubusercontent.com<你的用户名>/<你的仓库名>/main/opt.sh)
```

---

## 🔄 卸载与恢复默认

如需撤销所有内核与系统修改，执行以下命令即可恢复默认设置：

```bash
rm -f /etc/sysctl.d/99-net-opt.conf
rm -rf /etc/systemd/system/xray.service.d
systemctl disable --now zram-auto.service 2>/dev/null || true
rm -f /etc/systemd/system/zram-auto.service
sysctl --system
systemctl daemon-reload
```

---

## ⚠️ 注意事项

1. 脚本中默认包含对 `xray` 服务的句柄优化与重启操作；如果你使用的是其他推流/转发软件（如 Nginx-RTMP、SRS、Sing-box 等），可按需修改脚本第 2 步与第 4 步中的服务名称。
2. 建议在业务低峰期执行脚本，避免短暂的服务重启影响正在进行的直播推流。

## 📄 开源协议

本项目基于 [MIT License](./LICENSE) 开源，欢迎提交 Issue 或 Pull Request 共同完善。


# 🐋 Orca Live Accelerator (虎鲸直播加速)

English | [简体中文](./README.md)

A one-click Linux kernel and system optimization script engineered for **HD live streaming, cross-border low-latency transmission, and high-concurrency network forwarding**. By enabling BBR congestion control, expanding TCP/UDP socket buffers, raising file descriptor limits, and configuring smart ZRAM compression, it significantly reduces packet loss and buffering during peak hours.

---

## ✨ Key Features

* **🚀 BBR Congestion Control & FQ Queue**: Enables Google BBR along with the `fq` packet scheduler to maximize throughput and minimize packet loss on high-latency or congested routes.
* **📦 32MB Large Socket Buffers**: Expands `rmem_max` and `wmem_max` to `33554432` (32MB) to absorb burst traffic from 1080P/4K high-bitrate streams without buffer overflow.
* **⚡ Low-Latency TCP Stack Tuning**: Disables slow-start after idle (`tcp_slow_start_after_idle=0`), enables MTU probing (`tcp_mtu_probing=1`), and activates TCP Fast Open (`tcp_fastopen=3`) for faster first-frame rendering and reconnection.
* **🔓 High-Concurrency Scaling**: Increases `somaxconn`, `netdev_max_backlog`, and service `LimitNOFILE` up to `1048576` to handle massive concurrent connections effortlessly.
* **🧠 Smart ZRAM Memory Compression**: Automatically detects system RAM; if physical memory is `<= 2GB` and no swap is active, it provisions an `lz4`-compressed ZRAM swap device to prevent Out-Of-Memory (OOM) crashes on lightweight VPS instances.

---

## 🛠️ Prerequisites

* **OS**: Modern Linux distributions (Ubuntu 20.04+ / Debian 10+ / CentOS 8+ / Rocky Linux / AlmaLinux)
* **Kernel**: Linux Kernel `4.9+` (required for TCP BBR support)
* **Privileges**: Must be executed as `root`
* **Virtualization**: KVM / VMware / Dedicated Servers (Note: OpenVZ/LXC containers may restrict kernel parameters or ZRAM modules; the script gracefully skips unsupported steps)

---

## 🚀 Quick Start

### Option 1: One-Click Local Deployment

Log in to your server as `root` and run:

```bash
bash <(curl -fsSL https://githubusercontent.com<YOUR_USERNAME>/<YOUR_REPO>/main/opt.sh)
```

*(Or download `opt.sh` from this repository and execute `bash opt.sh` directly.)*

---

## 🔄 Uninstall & Revert

To remove all custom configurations and revert to system defaults, run:

```bash
rm -f /etc/sysctl.d/99-net-opt.conf
rm -rf /etc/systemd/system/xray.service.d
systemctl disable --now zram-auto.service 2>/dev/null || true
rm -f /etc/systemd/system/zram-auto.service
sysctl --system
systemctl daemon-reload
```

---

## ⚠️ Notes

1. By default, Steps 2 and 4 raise file descriptor limits and restart the `xray` service. If you run another streaming or proxy daemon (e.g., SRS, Nginx-RTMP, Sing-box), update the service name accordingly.
2. Execute the script during off-peak hours to prevent brief service restarts from interrupting active live streams.

## 📄 License

Distributed under the [MIT License](./LICENSE). Contributions, issues, and feature requests are welcome!
