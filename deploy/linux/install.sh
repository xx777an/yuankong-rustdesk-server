#!/usr/bin/env bash
# Modified by Yuankong fork (2027-01-01): Yuankong Server one-click installer; source offer printed on completion.
# Yuankong Server - Linux one-click installer (Docker Compose or bare-metal systemd)
# Usage:
#   sudo ./install.sh --address <public-ip-or-domain> [--mode auto|docker|bare] [--skip-firewall] [--skip-qr]
# Pinned upstream server version: 1.1.16
set -Eeuo pipefail

VERSION="1.1.16"
IMAGE="rustdesk/rustdesk-server:${VERSION}"
OPT_DIR="/opt/yuankong-server"
DATA_ROOT="/var/lib/yuankong-server"
DATA_DIR="${DATA_ROOT}/data"
LOG_DIR="${DATA_ROOT}/logs"
CONF_FILE="${OPT_DIR}/config.env"
MODE="auto"
ADDRESS=""
SKIP_FIREWALL=0
SKIP_QR=0
BIN_SRC=""
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { printf '\033[1;34m[yuankong]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[yuankong]\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31m[yuankong] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'
    cat <<'EOF'
Options:
  --address <addr>    Public IP or domain clients will use (auto-detect if omitted)
  --mode <mode>       auto (default), docker, or bare
  --bin-dir <dir>     Bare mode: use prebuilt hbbs/hbbr from this directory instead of downloading
  --skip-firewall     Do not modify ufw/firewalld rules
  --skip-qr           Do not install qrencode / render QR
  --help              Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --address) ADDRESS="${2:-}"; shift 2 ;;
        --mode) MODE="${2:-}"; shift 2 ;;
        --bin-dir) BIN_SRC="${2:-}"; shift 2 ;;
        --skip-firewall) SKIP_FIREWALL=1; shift ;;
        --skip-qr) SKIP_QR=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数: $1" ;;
    esac
done

[[ $EUID -eq 0 ]] || die "请使用 root（sudo）运行。"
case "$MODE" in auto|docker|bare) ;; *) die "--mode 只能是 auto/docker/bare" ;; esac

pkg_install() {
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q "$@"
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q "$@"
    else
        return 1
    fi
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"
}

detect_address() {
    local ip=""
    for url in https://api.ipify.org https://ifconfig.me/ip; do
        ip="$(curl -fsS --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { echo "$ip"; return 0; }
    done
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    [[ -n "$ip" ]] && { echo "$ip"; return 0; }
    return 1
}

install_deps() {
    local missing=()
    for c in curl tar; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
    if ! command -v python3 >/dev/null 2>&1; then missing+=(python3); fi
    if [[ "$MODE" == "bare" && -z "$BIN_SRC" ]]; then
        command -v unzip >/dev/null 2>&1 || missing+=(unzip)
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        log "安装依赖: ${missing[*]}"
        pkg_install "${missing[@]}" || die "依赖安装失败: ${missing[*]}"
    fi
}

pick_mode() {
    if [[ "$MODE" == "auto" ]]; then
        if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then MODE="docker"; else MODE="bare"; fi
    fi
    if [[ "$MODE" == "docker" ]]; then
        command -v docker >/dev/null 2>&1 || die "未安装 docker"
        docker info >/dev/null 2>&1 || die "docker 守护进程未运行"
        if docker compose version >/dev/null 2>&1; then COMPOSE=(docker compose); \
        elif command -v docker-compose >/dev/null 2>&1; then COMPOSE=(docker-compose); \
        else die "缺少 docker compose 插件"; fi
    else
        command -v systemctl >/dev/null 2>&1 || die "bare 模式需要 systemd"
    fi
}

write_config() {
    local key="$1"
    cat > "$CONF_FILE" <<EOF
MODE=${MODE}
VERSION=${VERSION}
IMAGE=${IMAGE}
ADDRESS=${ADDRESS}
OPT_DIR=${OPT_DIR}
DATA_DIR=${DATA_DIR}
LOG_DIR=${LOG_DIR}
DATA_ROOT=${DATA_ROOT}
BIN_DIR=${OPT_DIR}/bin
KEY=${key}
EOF
    chmod 600 "$CONF_FILE"
}

gen_key_bare() {
    local pub="${DATA_DIR}/id_ed25519.pub"
    if [[ ! -s "$pub" ]]; then
        log "首次运行 hbbs 生成密钥..."
        runuser -u yuankong -- sh -c "cd '${DATA_DIR}' && timeout 6 '${OPT_DIR}/bin/hbbs' >/dev/null 2>&1" || true
    fi
    [[ -s "$pub" ]] || die "hbbs 未生成密钥 ${pub}"
    tr -d '[:space:]' < "$pub"
}

gen_key_docker() {
    local pub="${DATA_DIR}/id_ed25519.pub"
    if [[ ! -s "$pub" ]]; then
        log "首次运行 hbbs 容器生成密钥..."
        local cid
        cid="$(docker run -d --rm -v "${DATA_DIR}:/data" -w /data "$IMAGE" hbbs)"
        sleep 4
        docker rm -f "$cid" >/dev/null 2>&1 || true
        sleep 1
    fi
    [[ -s "$pub" ]] || die "容器未生成密钥 ${pub}"
    tr -d '[:space:]' < "$pub"
}

setup_bare() {
    log "裸机 systemd 模式安装 v${VERSION}"
    BIN_DIR="${OPT_DIR}/bin"
    mkdir -p "$BIN_DIR" "$DATA_DIR" "$LOG_DIR"
    if [[ -n "$BIN_SRC" ]]; then
        [[ -f "$BIN_SRC/hbbs" && -f "$BIN_SRC/hbbr" ]] || die "--bin-dir 需包含 hbbs 与 hbbr"
        install -m 0755 "$BIN_SRC/hbbs" "$BIN_DIR/hbbs"
        install -m 0755 "$BIN_SRC/hbbr" "$BIN_DIR/hbbr"
    else
        local arch url tmp
        case "$(uname -m)" in
            x86_64|amd64) arch="amd64" ;;
            aarch64|arm64) arch="arm64v8" ;;
            armv7l|armv7) arch="armv7" ;;
            i386|i686) arch="i386" ;;
            *) die "不支持的 CPU 架构: $(uname -m)" ;;
        esac
        url="https://github.com/rustdesk/rustdesk-server/releases/download/${VERSION}/rustdesk-server-linux-${arch}.zip"
        tmp="$(mktemp -d)"
        log "下载 ${url}"
        curl -fL --retry 3 --connect-timeout 15 -o "${tmp}/server.zip" "$url" || { rm -rf "$tmp"; die "下载失败"; }
        unzip -o -q "${tmp}/server.zip" -d "${tmp}"
        local hbbs_f hbbr_f
        hbbs_f="$(find "${tmp}" -type f -name hbbs | head -n1)"
        hbbr_f="$(find "${tmp}" -type f -name hbbr | head -n1)"
        [[ -n "$hbbs_f" && -n "$hbbr_f" ]] || { rm -rf "$tmp"; die "压缩包中缺少 hbbs/hbbr"; }
        install -m 0755 "$hbbs_f" "$BIN_DIR/hbbs"
        install -m 0755 "$hbbr_f" "$BIN_DIR/hbbr"
        rm -rf "$tmp"
    fi

    if ! id -u yuankong >/dev/null 2>&1; then
        useradd --system --home-dir "$DATA_ROOT" --shell /usr/sbin/nologin yuankong
    fi
    chown -R yuankong:yuankong "$DATA_ROOT"
    KEY="$(gen_key_bare)"
    KEY="${KEY//[$'\r\n\t ']/}"
    write_config "$KEY"
    chmod 755 "$OPT_DIR"
    chmod 755 "$BIN_DIR" "$BIN_DIR"/*

    cat > /etc/systemd/system/yuankong-hbbr.service <<EOF
[Unit]
Description=Yuankong Server HBBR relay
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=yuankong
Group=yuankong
WorkingDirectory=${DATA_DIR}
ExecStart=${BIN_DIR}/hbbr -k ${KEY}
Restart=always
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=${DATA_ROOT}
StandardOutput=journal
StandardError=journal
SyslogIdentifier=yuankong-hbbr
[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/yuankong-hbbs.service <<EOF
[Unit]
Description=Yuankong Server HBBS rendezvous/ID server
After=network-online.target yuankong-hbbr.service
Wants=network-online.target
Requires=yuankong-hbbr.service
[Service]
Type=simple
User=yuankong
Group=yuankong
WorkingDirectory=${DATA_DIR}
ExecStart=${BIN_DIR}/hbbs -r ${ADDRESS} -k ${KEY}
Environment=DB_URL=${DATA_DIR}/db_v2.sqlite3
Restart=always
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=${DATA_ROOT}
StandardOutput=journal
StandardError=journal
SyslogIdentifier=yuankong-hbbs
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now yuankong-hbbr.service yuankong-hbbs.service
    sleep 3
    systemctl is-active --quiet yuankong-hbbr.service || die "yuankong-hbbr 启动失败，查看: journalctl -u yuankong-hbbr -n 50"
    systemctl is-active --quiet yuankong-hbbs.service || die "yuankong-hbbs 启动失败，查看: journalctl -u yuankong-hbbs -n 50"
}

setup_docker() {
    log "Docker Compose 模式安装 v${VERSION}"
    mkdir -p "$DATA_DIR" "$LOG_DIR"

    if [[ ! -s "${DATA_DIR}/id_ed25519" ]]; then
        if [[ -n "$BIN_SRC" && -f "$BIN_SRC/id_ed25519" && -f "$BIN_SRC/id_ed25519.pub" ]]; then
            install -m 0600 "$BIN_SRC/id_ed25519" "${DATA_DIR}/id_ed25519"
            install -m 0644 "$BIN_SRC/id_ed25519.pub" "${DATA_DIR}/id_ed25519.pub"
        fi
    fi
    KEY="$(gen_key_docker)"
    write_config "$KEY"

    cat > "${OPT_DIR}/docker-compose.yml" <<EOF
services:
  hbbr:
    image: ${IMAGE}
    container_name: yuankong-hbbr
    network_mode: host
    command: hbbr -k \${YK_KEY}
    volumes:
      - \${YK_DATA_DIR}:/data
    working_dir: /data
    restart: unless-stopped
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
  hbbs:
    image: ${IMAGE}
    container_name: yuankong-hbbs
    network_mode: host
    depends_on:
      - hbbr
    command: hbbs -r \${YK_ADDRESS} -k \${YK_KEY}
    volumes:
      - \${YK_DATA_DIR}:/data
    working_dir: /data
    restart: unless-stopped
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
EOF
    cat > "${OPT_DIR}/.env" <<EOF
YK_ADDRESS=${ADDRESS}
YK_KEY=${KEY}
YK_DATA_DIR=${DATA_DIR}
EOF
    chmod 600 "${OPT_DIR}/.env"
    "${COMPOSE[@]}" -f "${OPT_DIR}/docker-compose.yml" --env-file "${OPT_DIR}/.env" up -d
    sleep 4
    local ok=0
    for p in 21115 21116 21117 21118 21119; do
        if (timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${p}" >/dev/null 2>&1); then ok=$((ok+1)); fi
    done
    [[ $ok -ge 3 ]] || warn "仅检测到 ${ok} 个端口监听，请检查: docker ps && docker logs yuankong-hbbs --tail 50"
}

setup_firewall() {
    [[ $SKIP_FIREWALL -eq 1 ]] && { log "跳过防火墙配置"; return 0; }
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi 'active'; then
        ufw allow 21115:21119/tcp >/dev/null
        ufw allow 21116/udp >/dev/null
        log "已放行 ufw: TCP 21115-21119, UDP 21116"
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port=21115-21119/tcp >/dev/null
        firewall-cmd --permanent --add-port=21116/udp >/dev/null
        firewall-cmd --reload >/dev/null
        log "已放行 firewalld: TCP 21115-21119, UDP 21116"
    else
        warn "未检测到已启用的 ufw/firewalld；请确认云安全组已放行 TCP 21115-21119 和 UDP 21116"
    fi
}

main() {
    install_deps
    pick_mode
    if [[ -z "$ADDRESS" ]]; then
        ADDRESS="$(detect_address)" || die "无法自动获取公网地址，请用 --address 指定"
    fi
    mkdir -p "$OPT_DIR" "$DATA_ROOT"
    install -m 0755 "${SCRIPT_DIR}/yk-server" "${OPT_DIR}/yk-server"
    install -m 0755 "${SCRIPT_DIR}/gen_invite.py" "${OPT_DIR}/gen_invite.py"
    if [[ ! -s "${DATA_ROOT}/data/id_ed25519" && ! -e "${DATA_DIR}/id_ed25519" ]]; then :; fi

    if [[ "$MODE" == "docker" ]]; then setup_docker; else setup_bare; fi
    setup_firewall

    local invite
    invite="$(python3 "${OPT_DIR}/gen_invite.py" encode "$ADDRESS" "$ADDRESS" "" "$KEY")"
    printf '%s\n' "$invite" > "${DATA_ROOT}/invite.txt"
    command -v qrencode >/dev/null 2>&1 || { [[ $SKIP_QR -eq 1 ]] || pkg_install qrencode >/dev/null 2>&1 || true; }
    local qr_png=""
    if command -v qrencode >/dev/null 2>&1; then
        qrencode -o "${DATA_ROOT}/invite-qr.png" "$invite" 2>/dev/null || true
        [[ -f "${DATA_ROOT}/invite-qr.png" ]] && qr_png="${DATA_ROOT}/invite-qr.png"
    fi
    ln -sf "${OPT_DIR}/yk-server" /usr/local/bin/yk-server

    echo ""
    echo "================ Yuankong Server 部署完成 ================"
    echo "模式        : ${MODE}"
    echo "服务器地址  : ${ADDRESS}"
    echo "端口        : TCP 21115/21116/21117/21118/21119, UDP 21116"
    echo "Key         : ${KEY}"
    echo "邀请码      : ${invite}"
    echo "数据目录    : ${DATA_DIR}"
    echo "日志目录    : ${LOG_DIR}"
    [[ -n "$qr_png" ]] && echo "二维码图片  : ${qr_png}"
    echo "管理命令    : yk-server status | invite | logs | backup | upgrade | rollback"
    echo "客户端      : 设置 → 服务器地址/邀请码，粘贴邀请码或扫码；或手动填服务器地址与 Key"
    echo "注意        : 云服务器安全组需放行 TCP 21115-21119 和 UDP 21116"
    echo "源码        : 客户端 https://github.com/xx777an/yuankong-rustdesk ；服务端部署脚本 https://github.com/xx777an/yuankong-rustdesk-server ；服务端上游 1.1.16 https://github.com/rustdesk/rustdesk-server/tree/1.1.16"
    echo "========================================================="
    if [[ $SKIP_QR -eq 0 ]] && command -v qrencode >/dev/null 2>&1; then
        echo ""
        qrencode -t ANSIUTF8 "$invite" || true
    fi
}

main "$@"
