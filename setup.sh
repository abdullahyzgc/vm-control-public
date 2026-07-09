#!/usr/bin/env bash

set -euo pipefail

PORT="9123"
ALLOW_ACTIONS="false"
PANEL_IP=""
AGENT_KEY=""
AGENT_SECRET=""
INSTALL_DIR="/opt/vm-control-agent"
ENV_FILE="/etc/vm-control-agent.env"
STATE_DIR="/var/lib/vm-control-agent"

usage() {
    cat <<'USAGE'
VM Control Bash Agent kurulumu

Kullanım:
  sudo bash setup.sh --key srv_xxx --secret xxx --panel-ip PANEL_IP [--port 9123] [--allow-actions]

Parametreler:
  --key            Paneldeki sunucu detay ekranında görünen Public key.
  --secret         Paneldeki sunucu detay ekranında görünen Secret.
  --panel-ip       Laravel panel sunucusunun VDS tarafından görünen IP adresi.
  --port           Agent portu. Varsayılan: 9123.
  --allow-actions  Reboot/shutdown komutlarını aktif eder. Varsayılan kapalı.
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --key)
            AGENT_KEY="${2:-}"
            shift 2
            ;;
        --secret)
            AGENT_SECRET="${2:-}"
            shift 2
            ;;
        --panel-ip)
            PANEL_IP="${2:-}"
            shift 2
            ;;
        --port)
            PORT="${2:-}"
            shift 2
            ;;
        --allow-actions)
            ALLOW_ACTIONS="true"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Bilinmeyen parametre: $1" >&2
            usage
            exit 1
            ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    echo "Bu kurulum root olarak çalıştırılmalı. Örnek: sudo bash setup.sh ..." >&2
    exit 1
fi

if [ -z "$AGENT_KEY" ] || [ -z "$AGENT_SECRET" ] || [ -z "$PANEL_IP" ]; then
    usage
    exit 1
fi

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
    echo "Geçersiz port: $PORT" >&2
    exit 1
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
AGENT_SOURCE="${SCRIPT_DIR}/vm-control-agent.sh"

if [ ! -f "$AGENT_SOURCE" ]; then
    echo "vm-control-agent.sh aynı klasörde bulunamadı: $AGENT_SOURCE" >&2
    exit 1
fi

detect_package_manager() {
    if command -v apt-get >/dev/null 2>&1; then
        echo "apt"
        return
    fi

    if command -v dnf >/dev/null 2>&1; then
        echo "dnf"
        return
    fi

    if command -v yum >/dev/null 2>&1; then
        echo "yum"
        return
    fi

    echo "unknown"
}

install_packages() {
    local pm="$1"
    shift
    local packages=("$@")

    case "$pm" in
        apt)
            apt-get update
            DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
            ;;
        dnf)
            dnf install -y "${packages[@]}"
            ;;
        yum)
            yum install -y "${packages[@]}"
            ;;
        *)
            echo "Paket yöneticisi algılanamadı. Gerekli araçları manuel kontrol edin: bash openssl coreutils gawk findutils sudo" >&2
            ;;
    esac
}

ensure_dependencies() {
    local missing=()

    command -v bash >/dev/null 2>&1 || missing+=("bash")
    command -v openssl >/dev/null 2>&1 || missing+=("openssl")
    command -v sha256sum >/dev/null 2>&1 || missing+=("coreutils")
    command -v awk >/dev/null 2>&1 || missing+=("gawk")
    command -v find >/dev/null 2>&1 || missing+=("findutils")
    command -v sed >/dev/null 2>&1 || missing+=("sed")
    command -v grep >/dev/null 2>&1 || missing+=("grep")

    if [ "$ALLOW_ACTIONS" = "true" ]; then
        command -v sudo >/dev/null 2>&1 || missing+=("sudo")
    fi

    if [ "${#missing[@]}" -gt 0 ]; then
        install_packages "$(detect_package_manager)" "${missing[@]}"
    fi
}

create_user() {
    if id vmcontrol >/dev/null 2>&1; then
        return
    fi

    useradd --system --home "$INSTALL_DIR" --shell /usr/sbin/nologin vmcontrol
}

detect_shutdown_bin() {
    command -v shutdown 2>/dev/null || echo "/sbin/shutdown"
}

write_agent_files() {
    local shutdown_bin
    shutdown_bin="$(detect_shutdown_bin)"

    install -d -o vmcontrol -g vmcontrol -m 0750 "$INSTALL_DIR"
    install -d -o vmcontrol -g vmcontrol -m 0750 "$STATE_DIR"
    install -o vmcontrol -g vmcontrol -m 0750 "$AGENT_SOURCE" "$INSTALL_DIR/vm-control-agent.sh"

    install -m 0600 /dev/null "$ENV_FILE"
    cat > "$ENV_FILE" <<EOF
VM_CONTROL_AGENT_KEY=${AGENT_KEY}
VM_CONTROL_AGENT_SECRET=${AGENT_SECRET}
VM_CONTROL_ALLOWED_SOURCE=${PANEL_IP}
VM_CONTROL_ALLOW_ACTIONS=${ALLOW_ACTIONS}
VM_CONTROL_NONCE_DIR=${STATE_DIR}/nonces
VM_CONTROL_SHUTDOWN_BIN=${shutdown_bin}
EOF
}

write_systemd_units() {
    cat > /etc/systemd/system/vm-control-agent.socket <<EOF
[Unit]
Description=VM Control Agent Socket

[Socket]
ListenStream=0.0.0.0:${PORT}
NoDelay=true
Accept=true

[Install]
WantedBy=sockets.target
EOF

    cat > /etc/systemd/system/vm-control-agent@.service <<EOF
[Unit]
Description=VM Control Agent Connection
After=network-online.target

[Service]
Type=simple
User=vmcontrol
Group=vmcontrol
EnvironmentFile=${ENV_FILE}
ExecStart=${INSTALL_DIR}/vm-control-agent.sh
StandardInput=socket
StandardOutput=socket
StandardError=journal
StateDirectory=vm-control-agent
StateDirectoryMode=0750
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=${STATE_DIR}
NoNewPrivileges=$(if [ "$ALLOW_ACTIONS" = "true" ]; then echo "false"; else echo "true"; fi)
EOF
}

configure_sudoers() {
    if [ "$ALLOW_ACTIONS" != "true" ]; then
        rm -f /etc/sudoers.d/vm-control-agent 2>/dev/null || true
        return
    fi

    local shutdown_bin
    shutdown_bin="$(detect_shutdown_bin)"

    cat > /etc/sudoers.d/vm-control-agent <<EOF
vmcontrol ALL=(root) NOPASSWD: ${shutdown_bin} -r +1, ${shutdown_bin} -h +1
EOF
    chmod 0440 /etc/sudoers.d/vm-control-agent

    if command -v visudo >/dev/null 2>&1; then
        visudo -cf /etc/sudoers.d/vm-control-agent
    fi
}

open_firewall_for_source() {
    local source_ip="$1"
    local port="$2"

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        ufw allow from "$source_ip" to any port "$port" proto tcp
        return
    fi

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        local family="ipv4"

        if printf '%s' "$source_ip" | grep -q ':'; then
            family="ipv6"
        fi

        firewall-cmd --permanent --add-rich-rule="rule family=\"${family}\" source address=\"${source_ip}\" port port=\"${port}\" protocol=\"tcp\" accept"
        firewall-cmd --reload
        return
    fi

    if printf '%s' "$source_ip" | grep -q ':' && command -v ip6tables >/dev/null 2>&1; then
        ip6tables -C INPUT -p tcp -s "$source_ip" --dport "$port" -j ACCEPT 2>/dev/null || \
            ip6tables -I INPUT -p tcp -s "$source_ip" --dport "$port" -j ACCEPT
        echo "Not: ip6tables kuralı eklendi; kalıcı olması dağıtım yapılandırmasına bağlıdır."
        return
    fi

    if command -v iptables >/dev/null 2>&1; then
        iptables -C INPUT -p tcp -s "$source_ip" --dport "$port" -j ACCEPT 2>/dev/null || \
            iptables -I INPUT -p tcp -s "$source_ip" --dport "$port" -j ACCEPT
        echo "Not: iptables kuralı eklendi; kalıcı olması dağıtım yapılandırmasına bağlıdır."
        return
    fi

    echo "Aktif firewall aracı bulunamadı. Portu manuel açmanız gerekebilir: ${port}/tcp sadece ${source_ip}"
}

start_services() {
    systemctl daemon-reload
    systemctl enable --now vm-control-agent.socket
    systemctl restart vm-control-agent.socket
}

ensure_dependencies
create_user
write_agent_files
write_systemd_units
configure_sudoers
open_firewall_for_source "$PANEL_IP" "$PORT"
start_services

echo
echo "VM Control agent kuruldu."
echo "Agent URL: http://SUNUCU_IP:${PORT}"
echo "Panel IP kısıtı: ${PANEL_IP}"
echo "Power aksiyonları: ${ALLOW_ACTIONS}"
echo
echo "Durum kontrolü:"
echo "  systemctl status vm-control-agent.socket"
echo "  journalctl -u 'vm-control-agent@*' -n 50 --no-pager"
