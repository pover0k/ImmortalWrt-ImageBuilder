#!/bin/sh
# 99-custom.sh 就是immortalwrt固件首次启动时运行的脚本 位于固件内的/etc/uci-defaults/99-custom.sh
# Log file for debugging
LOGFILE="/etc/config/uci-defaults-log.txt"
echo "Starting 99-custom.sh at $(date)" >>$LOGFILE
# 设置主机名映射
uci add dhcp domain
uci set "dhcp.@domain[-1].name=api.curseforge.com"
uci set "dhcp.@domain[-1].ip=3.173.219.112"
uci add dhcp domain
uci set "dhcp.@domain[-1].name=edge.forgecdn.net"
uci set "dhcp.@domain[-1].ip=3.173.219.112"
uci add dhcp domain
uci set "dhcp.@domain[-1].name=media.forgecdn.net"
uci set "dhcp.@domain[-1].ip=3.173.219.112"
uci add dhcp domain
uci set "dhcp.@domain[-1].name=mediafilez.forgecdn.net"
uci set "dhcp.@domain[-1].ip=3.173.219.112"
uci add dhcp domain
uci set "dhcp.@domain[-1].name=upos-sz-mirrorbdb.bilivideo.com"
uci set "dhcp.@domain[-1].ip=121.22.239.41"
uci add dhcp domain
uci set "dhcp.@domain[-1].name=upos-sz-mirrorbdb.bilivideo.com"
uci set "dhcp.@domain[-1].ip=2408:871a:b800:11::7916:ef29"

# 检查配置文件pppoe-settings是否存在 该文件由build.sh动态生成
SETTINGS_FILE="/etc/config/pppoe-settings"
if [ ! -f "$SETTINGS_FILE" ]; then
    echo "PPPoE settings file not found. Skipping." >>$LOGFILE
else
    # 读取pppoe信息($enable_pppoe、$pppoe_account、$pppoe_password)
    . "$SETTINGS_FILE"
fi

# 1. 先获取所有物理接口列表
ifnames=""
for iface in /sys/class/net/*; do
    iface_name=$(basename "$iface")
    if [ -e "$iface/device" ] && echo "$iface_name" | grep -Eq '^eth|^en'; then
        ifnames="$ifnames $iface_name"
    fi
done
ifnames=$(echo "$ifnames" | awk '{$1=$1};1')

count=$(echo "$ifnames" | wc -w)
echo "Detected physical interfaces: $ifnames" >>$LOGFILE
echo "Interface count: $count" >>$LOGFILE

# 2. 根据板子型号映射WAN和LAN接口
board_name=$(cat /tmp/sysinfo/board_name 2>/dev/null || echo "unknown")
echo "Board detected: $board_name" >>$LOGFILE

wan_ifname=""
lan_ifnames=""
# 此处特殊处理个别开发板网口顺序问题
case "$board_name" in
    "radxa,e20c"|"friendlyarm,nanopi-r5c")
        wan_ifname="eth1"
        lan_ifnames="eth0"
        echo "Using $board_name mapping: WAN=$wan_ifname LAN=$lan_ifnames" >>"$LOGFILE"
        ;;
    *)
        # 默认第一个接口为WAN，其余为LAN
        wan_ifname=$(echo "$ifnames" | awk '{print $1}')
        lan_ifnames=$(echo "$ifnames" | cut -d ' ' -f2-)
        echo "Using default mapping: WAN=$wan_ifname LAN=$lan_ifnames" >>"$LOGFILE"
        ;;
esac

# 3. 配置网络
if [ "$count" -eq 1 ]; then
    # 单网口设备，DHCP模式
    uci set network.lan.proto='dhcp'
    uci delete network.lan.ipaddr
    uci delete network.lan.netmask
    uci delete network.lan.gateway
    uci delete network.lan.dns
    uci commit network
elif [ "$count" -gt 1 ]; then
    # 多网口设备配置
    # 配置WAN
    uci set network.wan=interface
    uci set network.wan.device="$wan_ifname"
    uci set network.wan.proto='dhcp'

    # 配置WAN6
    uci set network.wan6=interface
    uci set network.wan6.device="$wan_ifname"
    uci set network.wan6.proto='dhcpv6'

    # 查找 br-lan 设备 section
    section=$(uci show network | awk -F '[.=]' '/\.@?device\[\d+\]\.name=.br-lan.$/ {print $2; exit}')
    if [ -z "$section" ]; then
        echo "error：cannot find device 'br-lan'." >>$LOGFILE
    else
        # 删除原有ports
        uci -q delete "network.$section.ports"
        # 添加LAN接口端口
        for port in $lan_ifnames; do
            uci add_list "network.$section.ports"="$port"
        done
        echo "Updated br-lan ports: $lan_ifnames" >>$LOGFILE
    fi

    # LAN口设置静态IP
    uci set network.lan.proto='static'
    # 多网口设备 支持修改为别的管理后台地址 在Github Action 的UI上自行输入即可 
    uci set network.lan.netmask='255.255.255.0'
    # 设置路由器管理后台地址
    IP_VALUE_FILE="/etc/config/custom_router_ip.txt"
    if [ -f "$IP_VALUE_FILE" ]; then
        CUSTOM_IP=$(cat "$IP_VALUE_FILE")
        # 用户在UI上设置的路由器后台管理地址
        uci set network.lan.ipaddr=$CUSTOM_IP
        echo "custom router ip is $CUSTOM_IP" >> $LOGFILE
    else
        uci set network.lan.ipaddr='192.168.100.1'
        echo "default router ip is 192.168.100.1" >> $LOGFILE
    fi

    # PPPoE设置
    echo "enable_pppoe value: $enable_pppoe" >>$LOGFILE
    if [ "$enable_pppoe" = "yes" ]; then
        echo "PPPoE enabled, configuring..." >>$LOGFILE
        uci set network.wan.proto='pppoe'
        uci set network.wan.username="$pppoe_account"
        uci set network.wan.password="$pppoe_password"
        uci set network.wan.peerdns='1'
        uci set network.wan.auto='1'
        uci set network.wan6.proto='none'
        echo "PPPoE config done." >>$LOGFILE
    else
        echo "PPPoE not enabled." >>$LOGFILE
    fi

    uci commit network
fi

# 1. 取消 Fullcone NAT
uci set firewall.@defaults[0].fullcone='0'

# 2. 修改 Allow-Ping (IPv4 入站)
idx=$(uci show firewall | grep "name='Allow-Ping'" | cut -d'[' -f2 | cut -d']' -f1)
[ -n "$idx" ] && uci set firewall.@rule[$idx].target='DROP'

# 3. 完美剔除 Allow-ICMPv6-Forward 中的 echo-request
idx=$(uci show firewall | grep "name='Allow-ICMPv6-Forward'" | cut -d'[' -f2 | cut -d']' -f1)
if [ -n "$idx" ]; then
    uci del_list firewall.@rule[$idx].icmp_type='echo-request'
fi

# 4. 创建 Reject IP 规则
# 直接使用固定的内部 ID (reject_ip) 以防重复创建
uci set firewall.reject_ip=rule
uci set firewall.reject_ip.name='Reject IP'
uci set firewall.reject_ip.proto='all'
uci set firewall.reject_ip.src='lan'
uci set firewall.reject_ip.dest='wan'
uci set firewall.reject_ip.target='REJECT'

# 因为有多个目标 IP，所以我们清空旧的（如果有），并依次添加列表项
uci delete firewall.reject_ip.dest_ip 2>/dev/null
uci add_list firewall.reject_ip.dest_ip='101.91.140.124'
uci add_list firewall.reject_ip.dest_ip='101.91.140.224'
uci add_list firewall.reject_ip.dest_ip='112.64.218.119'
uci add_list firewall.reject_ip.dest_ip='112.65.200.117'
uci add_list firewall.reject_ip.dest_ip='114.116.215.110'
uci add_list firewall.reject_ip.dest_ip='116.63.10.31'
uci add_list firewall.reject_ip.dest_ip='116.63.10.135'
uci add_list firewall.reject_ip.dest_ip='117.144.238.29'
uci add_list firewall.reject_ip.dest_ip='117.185.228.108'
uci add_list firewall.reject_ip.dest_ip='122.9.7.134'
uci add_list firewall.reject_ip.dest_ip='122.9.13.79'
uci add_list firewall.reject_ip.dest_ip='122.9.15.129'
uci add_list firewall.reject_ip.dest_ip='203.119.204.80'
uci add_list firewall.reject_ip.dest_ip='203.119.206.8'
uci add_list firewall.reject_ip.dest_ip='203.119.206.9'
uci add_list firewall.reject_ip.dest_ip='203.119.238.194'
uci add_list firewall.reject_ip.dest_ip='203.119.238.240'
uci add_list firewall.reject_ip.dest_ip='2400:cb00::/32'
uci add_list firewall.reject_ip.dest_ip='2606:4700::/32'
uci add_list firewall.reject_ip.dest_ip='2803:f800::/32'
uci add_list firewall.reject_ip.dest_ip='2405:b500::/32'
uci add_list firewall.reject_ip.dest_ip='2405:8100::/32'
uci add_list firewall.reject_ip.dest_ip='2a06:98c0::/29'
uci add_list firewall.reject_ip.dest_ip='2c0f:f248::/32'
uci add_list firewall.reject_ip.dest_ip='2a01:4f8::/29'

# 5. 创建 bilibili 规则
# 直接使用固定的内部 ID (bilibili) 以防重复创建
uci set firewall.bilibili=rule
uci set firewall.bilibili.name='bilibili'
uci set firewall.bilibili.proto='tcp'
uci set firewall.bilibili.src='lan'
uci set firewall.bilibili.dest='wan'
uci set firewall.bilibili.dest_port='8000 8082'
uci set firewall.bilibili.target='REJECT'
uci set firewall.bilibili.enabled='0'

# 6. 提交并应用
uci commit firewall

# 其他
uci delete network.globals.ula_prefix
uci set dhcp.@dnsmasq[0].min_cache_ttl='600'
uci add_list dhcp.@dnsmasq[0].address='/adtrack.qianwen.com/#'
uci add_list dhcp.@dnsmasq[0].address='/aikobo.cn/#'
uci add_list dhcp.@dnsmasq[0].address='/appsflyer.com/#'
uci add_list dhcp.@dnsmasq[0].address='/appsflyersdk.com/#'
uci add_list dhcp.@dnsmasq[0].address='/bugly.qq.com/#'
uci add_list dhcp.@dnsmasq[0].address='/chat.bilibili.com/#'
uci add_list dhcp.@dnsmasq[0].address='/checktrustworthiness.com/#'
uci add_list dhcp.@dnsmasq[0].address='/cm.bilibili.com/#'
uci add_list dhcp.@dnsmasq[0].address='/data.bilibili.com/#'
uci add_list dhcp.@dnsmasq[0].address='/dataflow.biliapi.com/#'
uci add_list dhcp.@dnsmasq[0].address='/esheep.com/#'
uci add_list dhcp.@dnsmasq[0].address='/graph.facebook.com/#'
uci add_list dhcp.@dnsmasq[0].address='/httpdns.bilivideo.com/#'
uci add_list dhcp.@dnsmasq[0].address='/huasheng.cn/#'
uci add_list dhcp.@dnsmasq[0].address='/huatongcloud.com/#'
uci add_list dhcp.@dnsmasq[0].address='/mcdn.bilivideo.cn/#'
uci add_list dhcp.@dnsmasq[0].address='/mcdn.bilivideo.com/#'
uci add_list dhcp.@dnsmasq[0].address='/miaozhen.com/#'
uci add_list dhcp.@dnsmasq[0].address='/mountaintoys.cn/#'
uci add_list dhcp.@dnsmasq[0].address='/nexitech.cn/#'
uci add_list dhcp.@dnsmasq[0].address='/shuzilm.cn/#'
uci add_list dhcp.@dnsmasq[0].address='/skk.moe/#'
uci add_list dhcp.@dnsmasq[0].address='/smtcdns.com/#'
uci add_list dhcp.@dnsmasq[0].address='/smtcdns.net/#'
uci add_list dhcp.@dnsmasq[0].address='/solar-engine.com/#'
uci add_list dhcp.@dnsmasq[0].address='/solseed.cn/#'
uci add_list dhcp.@dnsmasq[0].address='/sukkaw.com/#'
uci add_list dhcp.@dnsmasq[0].address='/szbdyd.com/#'
uci add_list dhcp.@dnsmasq[0].address='/yirujs.com/221.194.141.155'
uci add_list dhcp.@dnsmasq[0].address='/yirujs.com/2408:871a:6010:4::ff55'
uci commit

exit 0
