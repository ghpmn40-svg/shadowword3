#!/usr/bin/env bash
# One-link installer for the fixed vpn-ui fork:
#
#   bash <(curl -Ls https://raw.githubusercontent.com/ghpmn40-svg/shadowword3/main/install.sh)
#
# Downloads this fork's deploy.sh and runs it against this fork's releases,
# so the installed binary includes the no-restart fix (creating/editing a
# user does not restart OpenVPN/Xray or disconnect subscriptions).
set -euo pipefail

REPO="ghpmn40-svg/shadowword3"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

if command -v curl >/dev/null 2>&1; then
  curl -fsSL "https://raw.githubusercontent.com/$REPO/main/deploy.sh" -o "$TMP"
elif command -v wget >/dev/null 2>&1; then
  wget -qO "$TMP" "https://raw.githubusercontent.com/$REPO/main/deploy.sh"
else
  echo "need curl or wget" >&2
  exit 1
fi

VPN_UI_REPO="$REPO" bash "$TMP" "$@"

# --- shadowword3 speed tuning (applied at install, persistent) ---
apply_speed_tuning() {
  cat > /etc/sysctl.d/99-shadowword3-speed.conf <<'EOF'
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.core.netdev_max_backlog = 32768
net.core.rps_sock_flow_entries = 32768
net.ipv4.tcp_rmem = 4096 131072 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.ipv4.udp_mem = 131072 174762 262144
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
EOF
  sysctl -p /etc/sysctl.d/99-shadowword3-speed.conf >/dev/null 2>&1 || true
  cat > /usr/local/bin/shadowword3-speed.sh <<'EOF'
#!/usr/bin/env bash
for i in $(ls /sys/class/net | grep -vE '^(lo|tun|wg|docker|veth)'); do
  ip link set "$i" txqueuelen 10000 2>/dev/null || true
done
exit 0
EOF
  chmod +x /usr/local/bin/shadowword3-speed.sh
  cat > /etc/systemd/system/shadowword3-speed.service <<'EOF'
[Unit]
Description=shadowword3 network speed tuning
After=network.target
[Service]
Type=oneshot
ExecStart=/usr/local/bin/shadowword3-speed.sh
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable --now shadowword3-speed.service >/dev/null 2>&1 || /usr/local/bin/shadowword3-speed.sh || true
  echo "speed tuning: applied (BBR, large buffers)"
}
apply_speed_tuning || true

# --- shadowword3 OpenVPN DCO (kernel data channel, Rebecca-style) ---
# Installs the distro OpenVPN with DCO plus the kernel module. Any failure
# is non-fatal: the panel falls back to its bundled userspace daemon.
apply_dco() {
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    NEEDRESTART_SUSPEND=1 apt-get install -y -qq openvpn openvpn-dco-dkms dkms "linux-headers-$(uname -r)" >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q openvpn kmod-ovpn-dco dkms >/dev/null 2>&1 || dnf install -y -q openvpn >/dev/null 2>&1 || true
  fi
  systemctl disable --now openvpn.service >/dev/null 2>&1 || true
  modprobe ovpn 2>/dev/null || modprobe ovpn-dco-v2 2>/dev/null || modprobe ovpn-dco 2>/dev/null || true
  for m in ovpn ovpn-dco-v2 ovpn-dco; do
    echo "$m" > /etc/modules-load.d/shadowword3-dco.conf 2>/dev/null && break
  done
  if [ -d /sys/module/ovpn ] || [ -d /sys/module/ovpn_dco_v2 ] || [ -d /sys/module/ovpn_dco ]; then
    echo "OpenVPN DCO: kernel module loaded"
  else
    echo "OpenVPN DCO: unavailable on this server, using bundled daemon"
  fi
}
apply_dco || true
# Restart only the panel process so it re-probes DCO; tunnels are adopted.
P="$(systemctl show vpn-ui -p MainPID --value 2>/dev/null || true)"
if [ -n "${P:-}" ] && [ "$P" != "0" ]; then kill -9 "$P" 2>/dev/null || true; sleep 8; fi

# --- shadowword3 OpenVPN direct kernel NAT (full speed) ---
# Panel code writes masquerade rules itself, but on update the running
# daemons are adopted and nft is not re-applied, so apply the direct table
# here too. Without it OpenVPN traffic keeps going through Xray (slow).
if command -v nft >/dev/null 2>&1; then
  nft delete table inet shadowword_direct 2>/dev/null || true
  nft -f - <<'NFT' || true
table inet shadowword_direct {
  chain prerouting {
    type filter hook prerouting priority mangle - 10; policy accept;
    ip saddr { 10.2.0.0/16, 10.3.0.0/16 } meta mark set 0x000000ff
  }
  chain forward {
    type filter hook forward priority filter - 10; policy accept;
    ip saddr { 10.2.0.0/16, 10.3.0.0/16 } accept
    ip daddr { 10.2.0.0/16, 10.3.0.0/16 } ct state established,related accept
  }
  chain postrouting {
    type nat hook postrouting priority srcnat - 10; policy accept;
    ip saddr { 10.2.0.0/16, 10.3.0.0/16 } masquerade
  }
}
NFT
  echo "OpenVPN direct NAT: applied"
fi
