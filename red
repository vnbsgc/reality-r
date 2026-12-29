#!/bin/bash

# ==========================================
# 自检：确保当前是用 bash 在跑，不是 Alpine 默认的 ash
# 这一段必须是纯 POSIX 语法，因为在自举之前它是被 ash 解释的
# ==========================================
if [ -z "$BASH_VERSION" ]; then
    if [ -f /etc/alpine-release ]; then
        echo "[*] 检测到当前不是在 bash 下运行，正在自动安装 bash..."
        if [ "$(id -u)" -eq 0 ]; then
            apk add --no-cache bash >/dev/null 2>&1
        elif command -v sudo >/dev/null 2>&1; then
            sudo apk add --no-cache bash >/dev/null 2>&1
        else
            echo "[✗] 非 root 且无 sudo，无法自动安装 bash，请手动执行: apk add bash"
            exit 1
        fi
        if ! command -v bash >/dev/null 2>&1; then
            echo "[✗] bash 安装失败，请手动检查网络或源配置后重试"
            exit 1
        fi
        echo "[✓] bash 安装完成，正在切换到 bash 重新运行本脚本..."
    fi
    # 无论是刚装好，还是本来就该用 bash 只是被 sh/ash 调用了，这里统一切过去
    exec bash "$0" "$@"
fi

set -e

# ==========================================
# 颜色定义
# ==========================================
RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
BOLD='\033[1;37m'
NC='\033[0m'

# ------------------------------------------
# 0. 判断是否需要 sudo（Alpine 容器/小鸡常见直接以 root 运行，没装 sudo）
# ------------------------------------------
if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
else
    if command -v sudo >/dev/null 2>&1; then
        SUDO="sudo"
    else
        echo -e "${RED}[✗] 当前非 root 且未安装 sudo，请以 root 身份运行本脚本${NC}"
        exit 1
    fi
fi

# ------------------------------------------
# 1. 发行版检测：Debian系 vs Alpine
# ------------------------------------------
if [ -f /etc/alpine-release ]; then
    OS_FAMILY="alpine"
    INIT_SYSTEM="openrc"
elif [ -f /etc/debian_version ]; then
    OS_FAMILY="debian"
    INIT_SYSTEM="systemd"
else
    echo -e "${RED}[✗] 未识别的系统，仅支持 Debian/Ubuntu 或 Alpine${NC}"
    exit 1
fi

# ------------------------------------------
# 2. 统一封装：安装包 / 服务管理
# ------------------------------------------
pkg_install() {
    # $1 = debian包名  $2 = alpine包名
    local deb_pkg="$1" apk_pkg="$2"
    if command -v nginx >/dev/null 2>&1; then
        echo -e "${GREEN}[✓] nginx 已安装，跳过安装步骤${NC}"
        return 0
    fi
    if [ "$OS_FAMILY" = "debian" ]; then
        $SUDO apt-get update -qq
        $SUDO apt-get install -y "$deb_pkg"
    else
        $SUDO apk update -q
        $SUDO apk add --no-cache "$apk_pkg"
    fi
}

pkg_remove() {
    # $1 = debian包名  $2 = alpine包名
    local deb_pkg="$1" apk_pkg="$2"
    if [ "$OS_FAMILY" = "debian" ]; then
        $SUDO apt-get remove -y "$deb_pkg" 2>/dev/null || true
        $SUDO apt-get autoremove -y 2>/dev/null || true
    else
        $SUDO apk del "$apk_pkg" 2>/dev/null || true
    fi
}

svc_enable_start() {
    local svc="$1"
    if [ "$INIT_SYSTEM" = "systemd" ]; then
        $SUDO systemctl enable "$svc" >/dev/null 2>&1
        $SUDO systemctl restart "$svc"
    else
        $SUDO rc-update add "$svc" default >/dev/null 2>&1
        $SUDO rc-service "$svc" restart
    fi
}

svc_stop_disable() {
    local svc="$1"
    if [ "$INIT_SYSTEM" = "systemd" ]; then
        $SUDO systemctl stop "$svc" 2>/dev/null || true
        $SUDO systemctl disable "$svc" 2>/dev/null || true
    else
        $SUDO rc-service "$svc" stop 2>/dev/null || true
        $SUDO rc-update del "$svc" default 2>/dev/null || true
    fi
}

svc_is_active() {
    local svc="$1"
    if [ "$INIT_SYSTEM" = "systemd" ]; then
        systemctl is-active --quiet "$svc" 2>/dev/null
    else
        rc-service "$svc" status 2>/dev/null | grep -q "started"
    fi
}

svc_status_print() {
    local svc="$1"
    if [ "$INIT_SYSTEM" = "systemd" ]; then
        $SUDO systemctl status "$svc" --no-pager
    else
        $SUDO rc-service "$svc" status
    fi
}

# 从本脚本写入的 nginx 配置文件中解析当前重定向目标域名
# 返回值：通过 echo 输出域名，找不到则输出空字符串
get_current_domain() {
    local conf_file=""
    if [ "$OS_FAMILY" = "debian" ]; then
        conf_file="/etc/nginx/sites-available/reality-80"
    else
        conf_file="/etc/nginx/http.d/reality-80.conf"
    fi

    if [ ! -f "$conf_file" ]; then
        echo ""
        return 1
    fi

    # 匹配形如: return 302 https://example.com$request_uri;
    local domain
    domain=$($SUDO sed -n -E 's#.*return[[:space:]]+302[[:space:]]+https?://([^$;/]+).*#\1#p' "$conf_file" 2>/dev/null | head -n1)
    echo "$domain"
}

# ==========================================
# 部署逻辑
# ==========================================
do_deploy() {
    echo -e "\n${CYAN}[*] 检查/安装 nginx...${NC}"
    pkg_install "nginx-light" "nginx"

    CURRENT_HOSTNAME=$(hostname)
    if ! grep -q "$CURRENT_HOSTNAME" /etc/hosts; then
        echo "127.0.1.1 $CURRENT_HOSTNAME" | $SUDO tee -a /etc/hosts > /dev/null
        echo -e "${GREEN}[✓] 已自动修复 Hostname 解析 (${BOLD}$CURRENT_HOSTNAME${GREEN})${NC}"
    fi

    echo -e "\n${CYAN}[*] 正在检查 80 端口占用情况...${NC}"
    KNOWN_SAFE_SERVICES="nginx apache2 httpd caddy lighttpd"
    for SERVICE in $KNOWN_SAFE_SERVICES; do
        if svc_is_active "$SERVICE" 2>/dev/null; then
            echo -e "${YELLOW}[!] 检测到已知 web 服务 $SERVICE 正在运行，正在停止...${NC}"
            svc_stop_disable "$SERVICE"
        fi
    done

    if command -v ss >/dev/null 2>&1; then
        LISTENER=$($SUDO ss -H -tlnp 2>/dev/null | grep ':80 ' || true)
        if [ -n "$LISTENER" ]; then
            echo -e "${RED}[!] 80端口仍被占用，详情如下：${NC}"
            echo "$LISTENER"
            read -p "$(echo -e "${YELLOW}是否强制结束占用该端口的进程？[y/N]: ${NC}")" CONFIRM_KILL
            if [[ "$CONFIRM_KILL" =~ ^[Yy]$ ]]; then
                if command -v fuser >/dev/null 2>&1; then
                    $SUDO fuser -k 80/tcp 2>/dev/null || true
                else
                    PIDS=$(echo "$LISTENER" | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u)
                    for PID in $PIDS; do
                        $SUDO kill -9 "$PID" 2>/dev/null || true
                    done
                fi
                echo -e "${GREEN}[✓] 已尝试结束相关进程${NC}"
            else
                echo -e "${RED}[✗] 用户取消，80端口仍被占用，nginx 可能无法正常启动，操作中止${NC}"
                return 1
            fi
        else
            echo -e "${GREEN}[✓] 80端口当前空闲${NC}"
        fi
    else
        echo -e "${YELLOW}[!] 未找到 ss 命令，跳过端口占用检测${NC}"
    fi

    echo ""
    while true; do
        read -p "$(echo -e "${YELLOW}请输入需要重定向的目标域名 (例如: www.nvidia.com) [默认: ${GREEN}www.nvidia.com${YELLOW}]: ${NC}")" INPUT_DOMAIN
        INPUT_DOMAIN=${INPUT_DOMAIN:-www.nvidia.com}
        TARGET_DOMAIN=$(echo "$INPUT_DOMAIN" | sed -e 's|^https://||' -e 's|^http://||' -e 's|/*$||')

        if [[ "$TARGET_DOMAIN" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$ ]]; then
            break
        else
            echo -e "${RED}[✗] 域名格式不合法，请重新输入${NC}"
        fi
    done

    echo -e "${GREEN}------------------------------------------${NC}"
    echo -e "目标重定向域名已设置为: ${BOLD}https://${TARGET_DOMAIN}${NC}"
    echo -e "${GREEN}------------------------------------------${NC}"

    echo -e "\n${CYAN}[*] 正在配置 nginx 全局参数...${NC}"
    if ! grep -q "server_tokens off;" /etc/nginx/nginx.conf; then
        $SUDO sed -i '/http {/a \    server_tokens off;' /etc/nginx/nginx.conf
    fi
    if grep -q "worker_processes" /etc/nginx/nginx.conf; then
        $SUDO sed -i 's/worker_processes.*/worker_processes 1;/' /etc/nginx/nginx.conf
    fi
    if grep -q "worker_connections" /etc/nginx/nginx.conf; then
        $SUDO sed -i 's/worker_connections.*/worker_connections 512;/' /etc/nginx/nginx.conf
    fi

    echo -e "${CYAN}[*] 正在写入 nginx 302 重定向配置...${NC}"
    CONF_CONTENT="server {
    listen 80 default_server;
    listen [::]:80 default_server;

    server_name _;

    location / {
        return 302 https://${TARGET_DOMAIN}\$request_uri;
    }
}"

    if [ "$OS_FAMILY" = "debian" ]; then
        echo "$CONF_CONTENT" | $SUDO tee /etc/nginx/sites-available/reality-80 > /dev/null
        $SUDO rm -f /etc/nginx/sites-enabled/default
        $SUDO ln -sf /etc/nginx/sites-available/reality-80 /etc/nginx/sites-enabled/reality-80
    else
        $SUDO mkdir -p /etc/nginx/http.d
        $SUDO rm -f /etc/nginx/http.d/default.conf
        echo "$CONF_CONTENT" | $SUDO tee /etc/nginx/http.d/reality-80.conf > /dev/null
    fi

    echo -e "${CYAN}[*] 正在检查 nginx 配置语法...${NC}"
    if ! $SUDO nginx -t; then
        echo -e "${RED}[✗] nginx 配置语法错误，请检查上面输出${NC}"
        return 1
    fi

    echo -e "${CYAN}[*] 正在启动/重载 nginx...${NC}"
    svc_enable_start "nginx"

    if [ "$INIT_SYSTEM" = "systemd" ]; then
        $SUDO mkdir -p /etc/systemd/system/nginx.service.d
        $SUDO tee /etc/systemd/system/nginx.service.d/limit.conf > /dev/null <<LIMEOF
[Service]
MemoryMax=64M
LIMEOF
        $SUDO systemctl daemon-reload
        $SUDO systemctl restart nginx
    else
        echo -e "${YELLOW}[i] OpenRC 无原生 systemd 风格的 MemoryMax 限制，已跳过此步骤${NC}"
    fi

    echo ""
    echo -e "${CYAN}==========================================${NC}"
    echo -e "${CYAN}          最终服务运行状态检查            ${NC}"
    echo -e "${CYAN}==========================================${NC}"
    svc_status_print "nginx"

    echo ""
    echo -e "${YELLOW}[*] 本地响应测试结果：${NC}"
    echo -e "${GREEN}------------------------------------------${NC}"
    curl -sI http://127.0.0.1 || echo -e "${RED}[✗] 本地测试请求失败，请检查 nginx 日志${NC}"
    echo -e "${GREEN}------------------------------------------${NC}"
    echo -e "${GREEN}[✓] 部署完成！80 端口已通过 nginx 重定向至 https://${TARGET_DOMAIN}${NC}\n"
}

# ==========================================
# 卸载逻辑
# ==========================================
do_uninstall() {
    echo -e "\n${CYAN}==========================================${NC}"
    echo -e "${CYAN}   卸载 REALITY 80端口重定向 (nginx版)   ${NC}"
    echo -e "${CYAN}==========================================${NC}"

    if ! command -v nginx >/dev/null 2>&1; then
        echo -e "${YELLOW}[!] 未检测到 nginx，可能尚未部署过，跳过${NC}"
        return 0
    fi

    read -p "$(echo -e "${YELLOW}确认要卸载本脚本部署的 302 重定向配置？[y/N]: ${NC}")" CONFIRM
    if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
        echo -e "${YELLOW}[!] 已取消${NC}"
        return 0
    fi

    echo -e "${CYAN}[*] 正在停止 nginx 服务...${NC}"
    svc_stop_disable "nginx"

    echo -e "${CYAN}[*] 正在删除本脚本写入的配置文件...${NC}"
    if [ "$OS_FAMILY" = "debian" ]; then
        $SUDO rm -f /etc/nginx/sites-available/reality-80
        $SUDO rm -f /etc/nginx/sites-enabled/reality-80
    else
        $SUDO rm -f /etc/nginx/http.d/reality-80.conf
    fi

    if [ "$INIT_SYSTEM" = "systemd" ]; then
        $SUDO rm -f /etc/systemd/system/nginx.service.d/limit.conf
        $SUDO rmdir /etc/systemd/system/nginx.service.d 2>/dev/null || true
        $SUDO systemctl daemon-reload
    fi
    echo -e "${GREEN}[✓] 配置文件已清理${NC}"

    read -p "$(echo -e "${YELLOW}是否连 nginx 软件包一并卸载？[y/N]（如果这台机器上 nginx 还有别的用途，请选 N）: ${NC}")" CONFIRM_PKG
    if [[ "$CONFIRM_PKG" =~ ^[Yy]$ ]]; then
        pkg_remove "nginx-light" "nginx"
        echo -e "${GREEN}[✓] nginx 软件包已卸载${NC}"
    else
        echo -e "${YELLOW}[i] 已保留 nginx 软件包（服务已停止，不会再占用80端口）${NC}"
    fi

    echo -e "\n${GREEN}[✓] 卸载完成${NC}\n"
}

# ==========================================
# 状态查看逻辑
# ==========================================
do_status() {
    echo -e "\n${CYAN}==========================================${NC}"
    echo -e "${CYAN}          当前重定向状态查询              ${NC}"
    echo -e "${CYAN}==========================================${NC}"

    if ! command -v nginx >/dev/null 2>&1; then
        echo -e "${YELLOW}[!] 未检测到 nginx，尚未部署${NC}"
        return 0
    fi

    local domain
    domain=$(get_current_domain)

    if [ -z "$domain" ]; then
        echo -e "${YELLOW}[!] 未找到本脚本写入的重定向配置文件，可能尚未部署或已被手动修改${NC}"
    else
        echo -e "${GREEN}[✓] 当前重定向目标域名: ${BOLD}https://${domain}${NC}"
    fi

    echo ""
    if svc_is_active "nginx"; then
        echo -e "${GREEN}[✓] nginx 正在运行${NC}"
    else
        echo -e "${RED}[✗] nginx 未运行${NC}"
    fi

    if [ -n "$domain" ]; then
        echo ""
        echo -e "${YELLOW}[*] 本地响应测试结果：${NC}"
        echo -e "${GREEN}------------------------------------------${NC}"
        curl -sI http://127.0.0.1 || echo -e "${RED}[✗] 本地测试请求失败，请检查 nginx 日志${NC}"
        echo -e "${GREEN}------------------------------------------${NC}"
    fi
    echo ""
}

# ==========================================
# 主菜单
# ==========================================
echo -e "${CYAN}==========================================${NC}"
echo -e "${CYAN}  REALITY 80端口 302重定向 (nginx, Debian/Alpine)  ${NC}"
echo -e "${CYAN}==========================================${NC}"
echo -e "${GREEN}[✓] 检测到系统类型: ${BOLD}${OS_FAMILY}${NC}"

while true; do
    echo ""
    echo -e "${BOLD}请选择操作：${NC}"
    echo -e "  ${GREEN}1${NC}) 部署 / 重新部署 302重定向"
    echo -e "  ${RED}2${NC}) 卸载"
    echo -e "  ${CYAN}3${NC}) 查看当前重定向状态"
    echo -e "  ${YELLOW}0${NC}) 退出"
    read -p "请输入选项 [0-3]: " MENU_CHOICE

    case "$MENU_CHOICE" in
        1)
            do_deploy
            ;;
        2)
            do_uninstall
            ;;
        3)
            do_status
            ;;
        0)
            echo -e "${CYAN}已退出${NC}"
            exit 0
            ;;
        *)
            echo -e "${RED}[✗] 无效选项，请重新输入${NC}"
            ;;
    esac
done
