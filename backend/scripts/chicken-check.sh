#!/bin/bash
# chicken-check.sh — PVE 切鸡检测脚本 (v15)
# 用法:
#   chicken-check.sh --all                  批量扫描（并行，GA模式进VM检查，无GA标记needs_disk）
#   chicken-check.sh --vmid <id>            单台扫描（GA优先，无GA则磁盘挂载）
#   chicken-check.sh --vmid <id> --disk     强制磁盘挂载模式
#   chicken-check.sh --check-agent          检测脚本是否已安装
#
# 检测原理：
#   GA模式  : qm guest exec 进入VM检查 文件/systemd/bash_history/网络（1-3秒/台）
#   磁盘模式: 复制磁盘→qemu-nbd只读挂载→检查文件系统（10-60秒/台，仅单台）
# 检测特征：/opt/incus, incushlii-agent, NodeHatch痕迹(项目/证书/zabbly源/8443), incus/lxd服务, history关键词(含jeeyio.com/net),
#           jeeyio.com / jeeyio.net 域名引用（进程命令行 + 配置文件；只按域名匹配，不按 IP——CF 共享 IP 会误判；
#           不扫二进制文件和 *.log 日志——代理访问记录库/日志里的域名只说明有人访问过该网站）,
#           Podman 容器分裂（≥2 容器 + 代理核心 + 实例化特征：同镜像≥3 个容器 或 ≥2 个容器开放 SSH 22 端口）,
#           NarwhalCloud(fuckip.me) 分销 agent（v15）：Runman(runman-agent，Rust) / narwhal-agent(Go) 的专有路径·服务·进程·实例,
#           配置里的平台对接地址 hosting.fuckip.me、bash/zsh 历史中的安装与操作命令
# 注意：nodeget-agent 是开源监控 NodeGet(github.com/NodeSeekDev/NodeGet) 的正常组件，不属于切鸡特征
# 输出：JSON

set -uo pipefail

SELF="$0"
MODE="all"
TARGET_VMID=""
VM_STATUS=""
FORCE_DISK=false
ONELINE=false
PARALLEL="${CHICKEN_PARALLEL:-20}"
# v15：8 → 12 秒。qm guest exec 自身启动约 1.5~2 秒，且每 1 秒才轮询一次结果；VM 内配置扫描最长 5 秒。
#      8 秒时慢机器（1 核、高负载）已在 7.2~7.7 秒随机超时变成待磁盘扫描，VM 内多 0.3 秒就可能多跨一个轮询周期（+1 秒）
GA_TIMEOUT=12
MOUNT_POINT="/tmp/chicken-mount-$$"
CC_VERSION="15"   # 脚本版本：--version 与单台模式输出的 script_version 共用，须与后端 SCRIPT_VERSION 一致

while [[ $# -gt 0 ]]; do
    case $1 in
        --vmid) TARGET_VMID="$2"; MODE="single"; shift 2 ;;
        --vmstatus) VM_STATUS="$2"; shift 2 ;;
        --all) MODE="all"; shift ;;
        --disk) FORCE_DISK=true; shift ;;
        --oneline) ONELINE=true; shift ;;
        --check-agent) echo '{"ok":true,"agent":"installed"}'; exit 0 ;;
        --version) echo "$CC_VERSION"; exit 0 ;;
        *) shift ;;
    esac
done

# ---- VM 内检测逻辑（base64 编码后经 qm guest exec 传入，避免引号地狱）----
CHECK_B64=$(cat <<'CHECKEOF' | base64 | tr -d '\n'
found=""
[ -d /opt/incus ] && found="${found}incus_dir "
[ -e /usr/local/bin/incushlii-agent ] && found="${found}incushlii_agent "
[ -d /var/lib/incus ] && found="${found}incus_data "
# LXD 需有运营痕迹才计: 已init(lxd.db/database)或有容器/存储池
# (Debian 12 apt装lxd未init时也有/var/lib/lxd目录, 纯目录不算切鸡)
lxd_used=""
[ -f /var/lib/lxd/lxd.db ] && lxd_used=1
[ -d /var/lib/lxd/database ] && lxd_used=1
ls /var/lib/lxd/containers 2>/dev/null | grep -q . && lxd_used=1
ls /var/lib/lxd/disks 2>/dev/null | grep -q . && lxd_used=1
[ -n "$lxd_used" ] && found="${found}lxd "
# NodeHatch（基于Incus的VPS分割面板）专属痕迹
nh_proj=$( (incus project list 2>/dev/null || /opt/incus/bin/incus project list 2>/dev/null) | grep -ci nodehatch || true)
[ "${nh_proj:-0}" -gt 0 ] && found="${found}nodehatch_proj "
nh_cert=$( (incus config trust list 2>/dev/null || /opt/incus/bin/incus config trust list 2>/dev/null) | grep -ci nodehatch || true)
[ "${nh_cert:-0}" -gt 0 ] && found="${found}nodehatch_cert "
[ -f /etc/apt/sources.list.d/zabbly-incus-stable.sources ] && found="${found}zabbly_incus "
# 注意：/usr/local/bin/nodeget-agent 是开源监控 NodeGet（github.com/NodeSeekDev/NodeGet）的
# 正常组件，不是切鸡特征，不检测
svc=$(ls /etc/systemd/system/ 2>/dev/null | grep -ciE "incus|shlii|nodehatch" || true)
det=""
# 明细段(##key=item1|item2)：随数量一起上报具体命中的服务名/命令/连接，供平台详情展示
# 清洗: 去掉引号/反斜杠/#/|(会破坏提取与分段), 历史命令截断100字符
[ "${svc:-0}" -gt 0 ] && found="${found}svc:${svc} " \
  && det="##svc=$(ls /etc/systemd/system/ 2>/dev/null | grep -iE "incus|shlii|nodehatch" | sed 's/["\\#|,]/ /g' | tr '\n' ',' | sed 's/,$//')"
for h in /root/.bash_history /home/*/.bash_history; do
  [ -f "$h" ] || continue
  hc=$(grep -ciE "shlii\.io|incushlii|nodehatch|docs\.nodehatch\.com|jeeyio\.(com|net)" "$h" 2>/dev/null || true)
  [ "${hc:-0}" -gt 0 ] && found="${found}hist:${hc} " \
    && det="${det}##hist=$(grep -ihE "shlii\.io|incushlii|nodehatch|docs\.nodehatch\.com|jeeyio\.(com|net)" "$h" 2>/dev/null | sed 's/["\\#|,]/ /g' | cut -c1-100 | tr '\n' ',' | sed 's/,$//')"
done
# 网络连接是瞬态的：一次采样，计数与明细同源，避免两次ss之间连接断开导致计数有明细无
net_lines=$(ss -tnp 2>/dev/null | grep -iE "incushlii|shlii|nodehatch")
net=$(echo "$net_lines" | grep -c .)
[ "${net:-0}" -gt 0 ] && found="${found}net:${net} " \
  && det="${det}##net=$(echo "$net_lines" | sed 's/["\\#|,]/ /g' | cut -c1-100 | tr '\n' ',' | sed 's/,$//')"
# jeeyio 通信检测：只按域名匹配，不按 IP（jeeyio 在 Cloudflare 共享 IP 上，按 IP 会误判到无关站点）
# 命中来源：进程命令行中出现域名（正在运行的客户端）+ 常见配置目录中的域名引用（订阅/代理配置）
# v13：跳过二进制文件(-I)与 *.log 日志——代理访问记录库(bbolt/sqlite)和访问日志里的域名只说明有人访问过该网站
#      （lattice-agent state.db、xray core.log 误报案）；日志含轮转名(.log.1/.log-20261125)，不分大小写
#      BusyBox grep 的 -I 可能不支持或不生效：先探测，不支持则只过滤日志（BusyBox 上二进制文件仍可能命中，同 v12）
# v15：配置目录只扫一遍，同时找 jeeyio 与 NarwhalCloud 对接地址（hosting.fuckip.me / narwhal-cloud 安装源）——
#      GA 整次执行有时限，单独再扫一遍容易超时，超时即漏检；命中文件再逐个分类（文件数很少）
#      先扫系统配置目录、家目录放最后：慢机器 5 秒内扫不完、或命中过多被截断时，先保住系统配置
gI=""; [ "$(echo x | grep -I -c x 2>/dev/null)" = "1" ] && gI="-I"
cfg_hits=$(timeout 5 grep -rilE $gI "jeeyio\.(com|net)|hosting\.fuckip\.me|narwhal-cloud/runman-agent" /etc /usr/local/etc /opt /root /home 2>/dev/null </dev/null | grep -ivE '\.log([.-][0-9-]+)?$' | head -60)
j_lines=$( { ps -eo args 2>/dev/null | grep -iE "jeeyio\.(com|net)" | grep -v grep;
            echo "$cfg_hits" | grep . | while IFS= read -r f; do grep -qiE "jeeyio\.(com|net)" "$f" 2>/dev/null </dev/null && echo "$f"; done | head -20; } )
jn=$(echo "$j_lines" | grep -c . || true)
[ "${jn:-0}" -gt 0 ] && found="${found}jeeyio:${jn} " \
  && det="${det}##jeeyio=$(echo "$j_lines" | sed 's/["\\#|,]/ /g' | cut -c1-100 | tr '\n' ',' | sed 's/,$//')"
# 8443 只有在 incusd 进程监听时才算特征（其他软件也常用8443，避免误报）
l8443=$(ss -tlnp 2>/dev/null | grep ':8443' | grep -ci incusd || true)
[ "${l8443:-0}" -gt 0 ] && found="${found}api_8443 "
# Podman 容器分裂（NAT VPS 分销新形态）：以下条件同时满足才计，避免误判开发机/自用基建
#   podman 存在 + ≥2 个运行容器 + sing-box/xray 代理核心在跑
#   + 实例化特征（v13）：同一镜像 ≥3 个容器（批量开小鸡）或 ≥2 个容器开放 SSH 22/tcp（逐个卖 SSH 入口）
#     自用「代理+监控」等各异镜像、不开 SSH 的容器不计（sing-box+node-exporter+smokeping 误报案）
if command -v podman >/dev/null 2>&1; then
  pl=$(timeout 3 podman ps --format '{{.Image}}|{{.Ports}}' 2>/dev/null)
  pc=$(echo "$pl" | grep -c .)
  if [ "$pc" -ge 2 ] 2>/dev/null && { pgrep -x sing-box >/dev/null 2>&1 || pgrep -x xray >/dev/null 2>&1; }; then
    top=$(echo "$pl" | grep . | cut -d'|' -f1 | sort | uniq -c | sort -rn | head -1)
    tn=$(echo "$top" | awk '{print $1}')
    # 端口列形如 "22/tcp"、"0.0.0.0:2201->22/tcp"、"22/tcp, 80/tcp"、区间 "->22-23/tcp"/"20-22/tcp"
    # 前缀限定避免误中 2222/tcp；宿主机侧端口（"->" 之前）不会以 /tcp 结尾，不会误中
    sn=$(echo "$pl" | cut -d'|' -f2- | grep -cE '(^|[ ,>-])22(/tcp|-[0-9]+/tcp)' || true)
    if [ "${tn:-0}" -ge 3 ] 2>/dev/null || [ "${sn:-0}" -ge 2 ] 2>/dev/null; then
      found="${found}podman_split "
      det="${det}##podman_split=$(echo "$top" | awk '{print $2" x"$1}' | sed 's/["\\#|,]/ /g'),ssh22 x${sn:-0},running ${pc}"
    fi
  fi
fi
# NarwhalCloud（fuckip.me）分销 agent（v15）：两代 agent 的专有路径 / 服务 / 进程，任一即计（切鸡实锤）
#   runman        = Runman（runman-agent-rs，Rust）。配置路径、实例进程「__supervise …/runtime.json」、实例服务
#                   runman-<id>.service 写死在程序里，程序改名也查得到；不带 --purge 卸载会留下
#                   /var/lib/runman-agent（明细只有它 = 装过已卸）
#   narwhal_agent = 旧版 narwhal-agent（Go；podman / KVM(cloud-hypervisor) / Incus 三种后端）
#   rfw、8792 面板端口、lxcfs 两代都会装，但各有通用用途，不单独计
nw_has() { [ -e "$1" ] || [ -L "$1" ]; }
rm_d=""
for p in /usr/local/bin/runman-agent /etc/runman-agent /var/lib/runman-agent /run/runman-agent \
         /etc/systemd/system/runman-agent.service /etc/systemd/system/lxcfs.service.d/runman.conf \
         /etc/sysctl.d/90-runman.conf /etc/modules-load.d/runman.conf; do
  nw_has "$p" && rm_d="${rm_d}${p},"
done
pgrep -x runman-agent >/dev/null 2>&1 && rm_d="${rm_d}process runman-agent,"
n=$(ps -eo args 2>/dev/null | grep -cE '[[:space:]]__supervise[[:space:]]+[^[:space:]]*runtime\.json' || true)
[ "${n:-0}" -gt 0 ] && rm_d="${rm_d}running instances ${n},"
n=$(ls /run/systemd/transient 2>/dev/null | grep -cE '^runman-.+\.service$' || true)
[ "${n:-0}" -gt 0 ] && rm_d="${rm_d}instance units ${n},"
ou=$(ls /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system 2>/dev/null | grep -E '^runman-[^ ]*\.(service|timer|socket)$' | grep -vE '^runman-(agent|podman-forwarding)\.service$' | sort -u | head -5 | tr '\n' ',')
[ -n "$ou" ] && rm_d="${rm_d}units ${ou}"
[ -e /sys/class/net/rmbr0 ] && rm_d="${rm_d}bridge rmbr0,"
timeout 2 nft list tables 2>/dev/null </dev/null | grep -qE '^table (inet|bridge) runman$' && rm_d="${rm_d}nft table runman,"
if [ -n "$rm_d" ]; then
  n=$(ls /var/lib/runman-agent/instances 2>/dev/null | grep -c . || true)
  [ "${n:-0}" -gt 0 ] && rm_d="${rm_d}instance dirs ${n},"
  grep -qsE '^[[:space:]]*token[[:space:]]*=[[:space:]]*"[^"]+"' /etc/runman-agent/config.toml && rm_d="${rm_d}platform token set,"
  found="${found}runman "
  det="${det}##runman=$(echo "${rm_d%,}" | sed 's/["\\#|]/ /g' | cut -c1-400)"
fi
nw_d=""
for p in /opt/narwhal-agent /var/lib/narwhal-agent /etc/narwhal-agent /etc/systemd/system/narwhal-agent.service \
         /etc/sysctl.d/99-narwhalcloud.conf /etc/systemd/system/runman-podman-forwarding.service \
         /usr/local/sbin/runman-podman-forwarding /etc/modules-load.d/runman-incus.conf \
         /etc/containers/registries.conf.d/99-runman-mirror.conf /etc/containers/networks/narwhal-net.json; do
  nw_has "$p" && nw_d="${nw_d}${p},"
done
pgrep -x narwhal-agent >/dev/null 2>&1 && nw_d="${nw_d}process narwhal-agent,"
[ -e /sys/class/net/narwhal-net ] && nw_d="${nw_d}bridge narwhal-net,"
# 普通卸载会保留后端状态：podman 容器 / 镜像 / /data 数据盘（graphroot 挪到回环盘 /xfs_disk.img 挂的 /data），
# 以及 KVM 后端 /opt/vm-images 里各实例 cloud-init 写死的回报地址 10.91.0.1:8792/api/vm-status
grep -qs narwhalcloud /var/lib/containers/storage/overlay-images/images.json /data/containers/storage/overlay-images/images.json && nw_d="${nw_d}podman images narwhalcloud,"
[ -e /xfs_disk.img ] && grep -qs 'graphroot = "/data/containers/storage"' /etc/containers/storage.conf && nw_d="${nw_d}podman storage /xfs_disk.img,"
grep -qsF '8792/api/vm-status' /opt/vm-images/instances/*/cloudinit/user-data 2>/dev/null </dev/null && nw_d="${nw_d}/opt/vm-images cloud-init vm-status,"
ou=$(ls /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system 2>/dev/null | grep -E '^narwhal-agent[^ ]*\.(service|timer|socket)$' | grep -vx 'narwhal-agent.service' | sort -u | head -5 | tr '\n' ',')
[ -n "$ou" ] && nw_d="${nw_d}units ${ou}"
[ -n "$nw_d" ] && found="${found}narwhal_agent " && det="${det}##narwhal_agent=$(echo "${nw_d%,}" | sed 's/["\\#|]/ /g' | cut -c1-400)"
# 分销面板痕迹分级：
#   panel_run    = 运营证据（systemd服务/代理配置里出现品牌；v15 起含配置目录里的平台对接地址 / narwhal-cloud 安装源；
#                  家目录下的隐藏文件/目录不算——命令历史归 panel_hist，工具缓存/会话记录只说明查过资料）—— 分销运营实锤
#   panel_hist:N = 命令历史提及 —— 明细是安装/操作 agent 的命令即装过的证据；只是 ping 测试点则为弱信号，人工复核
pr=$(grep -rioE "narwhalcloud|fuckip" /etc/systemd/system /usr/local/etc 2>/dev/null | sed 's/["\\#|,]/ /g' | cut -c1-80 | head -3 | tr '\n' ',' | sed 's/,$//')
nf=$(echo "$cfg_hits" | grep . | grep -vE '^/(root|home/[^/]+)/\.' | while IFS= read -r f; do grep -qiE "hosting\.fuckip\.me|narwhal-cloud/runman-agent" "$f" 2>/dev/null </dev/null && echo "$f"; done | head -5 | sed 's/["\\#|,]/ /g' | cut -c1-80 | tr '\n' ',' | sed 's/,$//')
[ -n "$nf" ] && pr="${pr:+${pr},}${nf}"
[ -n "$pr" ] && found="${found}panel_run " && det="${det}##panel_run=${pr}"
# v15：查 root 与 /home 下所有用户的命令历史（*_history 含 bash/zsh/ash，及 zsh 的 .zhistory/.histfile）；补上安装源 narwhal-cloud（带横杠，旧正则漏掉）、runman-agent、narwhal-agent
#      -a：zsh 历史含多字节字符时 GNU grep 会当二进制只回一句「匹配」；BusyBox 不支持 -a 时不加
gA=""; [ "$(echo x | grep -a -c x 2>/dev/null)" = "1" ] && gA="-a"
ph=0; phd=""
for h in /root/.*_history /root/.zhistory /root/.histfile /home/*/.*_history /home/*/.zhistory /home/*/.histfile; do
  [ -f "$h" ] || continue
  c=$(grep $gA -ciE "narwhal-?cloud|fuckip|runman-agent|narwhal-agent" "$h" 2>/dev/null </dev/null || true)
  [ "${c:-0}" -gt 0 ] 2>/dev/null || continue
  ph=$((ph + c))
  phd="${phd}$(grep $gA -inE "narwhal-?cloud|fuckip|runman-agent|narwhal-agent" "$h" 2>/dev/null </dev/null | sed 's/["\\#|,]/ /g' | cut -c1-90 | head -3 | tr '\n' ',')"
done
[ "$ph" -gt 0 ] && found="${found}panel_hist:${ph} " && det="${det}##panel_hist=$(echo "${phd%,}" | cut -c1-600)"
[ -n "$found" ] && echo "FOUND:${found}${det}" || echo "CLEAN"
CHECKEOF
)

# 从 qm guest exec 的 JSON 输出中提取 out-data 内容
extract_out() {
    # 输入: {"exitcode":0,"exited":1,"out-data":"CLEAN\n",...}
    grep -o '"out-data"[[:space:]]*:[[:space:]]*"[^"]*"' \
        | sed 's/.*:[[:space:]]*"//; s/"$//; s/\\n//g'
}

# GA 模式检测：进入 VM 内部
check_vm_ga() {
    local vmid="$1"
    local out
    out=$(timeout "$GA_TIMEOUT" qm guest exec "$vmid" -- bash -c "echo $CHECK_B64 | base64 -d | bash" 2>/dev/null | extract_out)
    if echo "$out" | grep -q "FOUND:"; then
        local ev
        ev=$(echo "$out" | sed 's/.*FOUND://; s/[[:space:]]*$//')
        echo "detected|ga|$ev"
    elif echo "$out" | grep -q "CLEAN"; then
        echo "clean|ga|"
    else
        # GA在线但exec被禁用/超时（如管理员策略）→ 归为待检测，走磁盘扫描
        echo "needs_disk_scan|ga|ga_exec_disabled"
    fi
}

# 磁盘挂载检测：复制磁盘→qemu-nbd只读挂载→检查文件系统
# v14：被超时 kill / 断线时卸载并断开 nbd，避免残留挂载占住 /dev/nbd1
disk_cleanup() {
    umount -l "$MOUNT_POINT" 2>/dev/null
    qemu-nbd --disconnect /dev/nbd1 >/dev/null 2>&1
    rmdir "$MOUNT_POINT" 2>/dev/null
}

# 只读挂载 /dev/<分区> 到 $MOUNT_POINT（$2 = 附加挂载参数，如 subvol=@）：不回放日志——ext 系列 noload、XFS norecovery
# （noload 会报错）、btrfs rescue=nologreplay（运行中/断电的盘有未回放日志，只读设备上直接 ro 挂载会失败：
# log replay required on RO media）；失败再纯 ro 试一次（老内核不认 rescue=）
disk_mount_ro() {
    local fstype mopts="ro" extra="${2:+,$2}"
    fstype=$(blkid -s TYPE -o value "/dev/$1" 2>/dev/null)
    [ -z "$fstype" ] && return 1
    case "$fstype" in
        ext2|ext3|ext4) mopts="ro,noload" ;;
        xfs)            mopts="ro,norecovery" ;;
        btrfs)          mopts="ro,rescue=nologreplay" ;;
    esac
    mount -o "$mopts$extra" "/dev/$1" "$MOUNT_POINT" 9>&- 2>/dev/null || mount -o "ro$extra" "/dev/$1" "$MOUNT_POINT" 9>&- 2>/dev/null
}

# 是否为 Linux 系统根分区（Debian 的 etc/os-release 是指向 ../usr/lib/os-release 的相对链接，-e 会跟随）
disk_is_root() {
    [ -d "$1/etc" ] && { [ -e "$1/etc/os-release" ] || [ -e "$1/usr/lib/os-release" ] || [ -f "$1/etc/passwd" ]; }
}

# 客户机目录 → 挂载点下的真实路径；解析到挂载点之外的丢弃（客户机里指向绝对路径的符号链接会指回宿主机）
disk_dirs() {
    local d r
    for d in "$@"; do
        r=$(readlink -f "$MOUNT_POINT/$d" 2>/dev/null) || continue
        case "$r" in "$MOUNT_POINT"/*) [ -d "$r" ] && printf '%s\n' "$r" ;; esac
    done
}

# 客户机 systemd 单元目录里的单元文件名（去重）
disk_units() {
    local d
    for d in $(disk_dirs etc/systemd/system lib/systemd/system usr/lib/systemd/system); do
        ls "$d" 2>/dev/null
    done | sort -u
}

check_vm_disk() {
    local vmid="$1"
    # 查找磁盘路径（支持 local-lvm 和 dir 存储）
    local disk_line disk_path
    disk_line=$(qm config "$vmid" 2>/dev/null | grep -E '^(scsi0|virtio0|sata0|ide0):' | head -1)
    if [ -z "$disk_line" ]; then
        echo "error|disk|no_disk_config"; return
    fi
    local disk_vol
    disk_vol=$(echo "$disk_line" | sed 's/^[^:]*: *//; s/,.*//')

    local nbd_dev="/dev/nbd1"
    # v14：每台宿主机只有一个 /dev/nbd1，磁盘扫描互斥（平台已按宿主机串行，这里防手动/多实例并发）
    exec 9>/var/lock/chicken-check-disk.lock
    if ! flock -w 120 9; then
        echo "error|disk|disk_busy"; return
    fi
    trap 'disk_cleanup; exit 143' TERM INT HUP
    # v14：清理上次异常退出残留的挂载（否则 nbd1 断不开，后续挂载全部失败）
    awk '$1 ~ /^\/dev\/nbd1(p[0-9]+)?$/ {print $2}' /proc/mounts | while read -r mp; do
        umount -l "$mp" 2>/dev/null
        case "$mp" in /tmp/chicken-mount-*) rmdir "$mp" 2>/dev/null ;; esac
    done
    modprobe nbd max_part=8 2>/dev/null || true
    qemu-nbd --disconnect "$nbd_dev" >/dev/null 2>&1 || true
    sleep 1

    # 解析实际磁盘文件路径
    local real_path
    real_path=$(pvesm path "$disk_vol" 2>/dev/null)
    if [ -z "$real_path" ]; then
        echo "error|disk|path_not_found"; return
    fi

    # LVM 块设备直接连，qcow2/raw 文件也可连
    # 9>&-：锁的文件描述符不传给 qemu-nbd 后台进程/挂载助手，否则脚本被强杀后它们残留会一直占着锁
    if ! qemu-nbd --read-only --connect="$nbd_dev" "$real_path" 9>&- 2>/dev/null; then
        echo "error|disk|nbd_failed"; return
    fi
    sleep 2

    mkdir -p "$MOUNT_POINT"
    local mounted=0 part fallback=""
    # v15：逐个分区挂上并确认是系统根分区才检查——旧逻辑挂上第一个能挂的分区就查，/boot 或数据分区排在前面时
    #      （如 Arch：p2=/boot、p1=根）整台漏检；btrfs 根在子卷 @ 时（Ubuntu 等）换 subvol=@ 重挂
    #      都不像根分区（RouterOS 等设备系统）时退回旧逻辑：查第一个能挂上的分区
    for part in $( { printf '%s\n' nbd1p2 nbd1p5 nbd1p3 nbd1p1; ls /dev 2>/dev/null | grep -E '^nbd1p[0-9]+$'; echo nbd1; } | awk '!seen[$0]++'); do
        disk_mount_ro "$part" || continue
        if disk_is_root "$MOUNT_POINT"; then mounted=1; break; fi
        if [ -d "$MOUNT_POINT/@/etc" ] && [ ! -L "$MOUNT_POINT/@" ]; then
            umount "$MOUNT_POINT" 2>/dev/null || umount -l "$MOUNT_POINT" 2>/dev/null
            if disk_mount_ro "$part" subvol=@; then
                if disk_is_root "$MOUNT_POINT"; then mounted=1; break; fi
                umount "$MOUNT_POINT" 2>/dev/null || umount -l "$MOUNT_POINT" 2>/dev/null
            fi
        else
            umount "$MOUNT_POINT" 2>/dev/null || umount -l "$MOUNT_POINT" 2>/dev/null
        fi
        [ -z "$fallback" ] && fallback="$part"
    done
    if [ $mounted -eq 0 ] && [ -n "$fallback" ]; then
        disk_mount_ro "$fallback" && mounted=1
    fi

    local result="error|disk|mount_failed"
    if [ $mounted -eq 1 ]; then
        local found=""
        [ -d "$MOUNT_POINT/opt/incus" ] && found="${found}incus_dir "
        [ -e "$MOUNT_POINT/usr/local/bin/incushlii-agent" ] && found="${found}incushlii_agent "
        [ -d "$MOUNT_POINT/var/lib/incus" ] && found="${found}incus_data "
        # LXD 需有运营痕迹才计: 已init或有容器/存储池(纯目录是Debian闲置包, 不算)
        lxd_used=""
        [ -f "$MOUNT_POINT/var/lib/lxd/lxd.db" ] && lxd_used=1
        [ -d "$MOUNT_POINT/var/lib/lxd/database" ] && lxd_used=1
        ls "$MOUNT_POINT/var/lib/lxd/containers" 2>/dev/null | grep -q . && lxd_used=1
        ls "$MOUNT_POINT/var/lib/lxd/disks" 2>/dev/null | grep -q . && lxd_used=1
        [ -n "$lxd_used" ] && found="${found}lxd "
        # NodeHatch 痕迹（zabbly 源是它 install.sh 写入的 Incus 软件源）
        [ -f "$MOUNT_POINT/etc/apt/sources.list.d/zabbly-incus-stable.sources" ] && found="${found}zabbly_incus "
        # nodeget-agent 是开源监控 NodeGet 的正常组件，不是切鸡特征，不检测
        local svc
        svc=$(ls "$MOUNT_POINT/etc/systemd/system/" 2>/dev/null | grep -ciE "incus|shlii|nodehatch" || true)
        local det=""
        [ "${svc:-0}" -gt 0 ] && found="${found}svc:${svc} " \
          && det="##svc=$(ls "$MOUNT_POINT/etc/systemd/system/" 2>/dev/null | grep -iE "incus|shlii|nodehatch" | sed 's/["\\#|,]/ /g' | tr '\n' ',' | sed 's/,$//')"
        local hc
        hc=$(grep -ciE "shlii\.io|incushlii|nodehatch|docs\.nodehatch\.com|jeeyio\.(com|net)" "$MOUNT_POINT/root/.bash_history" 2>/dev/null || true)
        [ "${hc:-0}" -gt 0 ] && found="${found}hist:${hc} " \
          && det="${det}##hist=$(grep -ihE "shlii\.io|incushlii|nodehatch|docs\.nodehatch\.com|jeeyio\.(com|net)" "$MOUNT_POINT/root/.bash_history" 2>/dev/null | sed 's/["\\#|,]/ /g' | cut -c1-100 | tr '\n' ',' | sed 's/,$//')"
        # jeeyio 域名引用（配置文件）：只按域名匹配，不按 IP（Cloudflare 共享 IP 会误判）
        # v13：跳过二进制文件(-I，宿主机为 GNU grep)与 *.log 日志（同 GA：访问记录里的域名不代表装了 jeeyio）
        local j_lines
        j_lines=$(timeout 8 grep -rilIE "jeeyio\.(com|net)" "$MOUNT_POINT/etc" "$MOUNT_POINT/root" "$MOUNT_POINT/opt" "$MOUNT_POINT/home" 2>/dev/null | grep -ivE '\.log([.-][0-9-]+)?$' | sed "s|$MOUNT_POINT||" | head -20)
        local jn
        jn=$(echo "$j_lines" | grep -c . || true)
        [ "${jn:-0}" -gt 0 ] && found="${found}jeeyio:${jn} " \
          && det="${det}##jeeyio=$(echo "$j_lines" | sed 's/["\\#|,]/ /g' | cut -c1-100 | tr '\n' ',' | sed 's/,$//')"
        # Podman 容器分裂（磁盘态）：容器存储层非空 + 代理核心二进制存在
        #   + v13：同一镜像 ≥3 个容器（读 containers.json；磁盘态拿不到端口信息，只用同镜像条件）
        local cs="$MOUNT_POINT/var/lib/containers/storage"
        if [ -d "$cs/overlay" ] && ls "$cs/overlay" 2>/dev/null | grep -q . \
           && { [ -x "$MOUNT_POINT/usr/local/bin/sing-box" ] || [ -x "$MOUNT_POINT/usr/bin/sing-box" ] || [ -x "$MOUNT_POINT/usr/local/bin/xray" ] || [ -x "$MOUNT_POINT/usr/bin/xray" ]; }; then
            local ptop ptn
            ptop=$(grep -oE '"image":[[:space:]]*"[0-9a-f]{64}"' "$cs/overlay-containers/containers.json" 2>/dev/null | sort | uniq -c | sort -rn | head -1)
            ptn=$(echo "$ptop" | awk '{print $1}')
            if [ "${ptn:-0}" -ge 3 ] 2>/dev/null; then
                local piid pname
                piid=$(echo "$ptop" | grep -oE '[0-9a-f]{64}')
                # 只在同一镜像对象内（不跨 "}"）找 names；digests 数组排在 names 前，不能用 "]" 截断
                pname=$(grep -oE "\"id\":[[:space:]]*\"${piid}\"[^}]*\"names\":[[:space:]]*\[\"[^\"]+" "$cs/overlay-images/images.json" 2>/dev/null | head -1 | sed 's/.*\["//')
                found="${found}podman_split "
                det="${det}##podman_split=$(echo "${pname:-${piid:0:12}} x${ptn}" | sed 's/["\\#|,]/ /g')"
            fi
        fi
        # v15：NarwhalCloud 分销 agent（与 GA 同一套专有路径；磁盘态看不到进程 / 网桥 / nft 表 / /run）
        #      磁盘模式的明细直接拼进 JSON（GA 模式由 qm 转义），控制字符（Tab/ESC 等）要换掉，否则整条结果解析失败
        local p n ou rm_d="" nw_d=""
        for p in /usr/local/bin/runman-agent /etc/runman-agent /var/lib/runman-agent \
                 /etc/systemd/system/runman-agent.service /etc/systemd/system/lxcfs.service.d/runman.conf \
                 /etc/sysctl.d/90-runman.conf /etc/modules-load.d/runman.conf; do
            { [ -e "$MOUNT_POINT$p" ] || [ -L "$MOUNT_POINT$p" ]; } && rm_d="${rm_d}${p},"
        done
        ou=$(disk_units | grep -E '^runman-[^ ]*\.(service|timer|socket)$' | grep -vE '^runman-(agent|podman-forwarding)\.service$' | head -5 | tr '\n' ',')
        [ -n "$ou" ] && rm_d="${rm_d}units ${ou}"
        if [ -n "$rm_d" ]; then
            n=$(ls "$MOUNT_POINT/var/lib/runman-agent/instances" 2>/dev/null | grep -c . || true)
            [ "${n:-0}" -gt 0 ] && rm_d="${rm_d}instance dirs ${n},"
            grep -qsE '^[[:space:]]*token[[:space:]]*=[[:space:]]*"[^"]+"' "$MOUNT_POINT/etc/runman-agent/config.toml" && rm_d="${rm_d}platform token set,"
            found="${found}runman "
            det="${det}##runman=$(echo "${rm_d%,}" | sed 's/["\\#|[:cntrl:]]/ /g' | cut -c1-400)"
        fi
        for p in /opt/narwhal-agent /var/lib/narwhal-agent /etc/narwhal-agent /etc/systemd/system/narwhal-agent.service \
                 /etc/sysctl.d/99-narwhalcloud.conf /etc/systemd/system/runman-podman-forwarding.service \
                 /usr/local/sbin/runman-podman-forwarding /etc/modules-load.d/runman-incus.conf \
                 /etc/containers/registries.conf.d/99-runman-mirror.conf /etc/containers/networks/narwhal-net.json; do
            { [ -e "$MOUNT_POINT$p" ] || [ -L "$MOUNT_POINT$p" ]; } && nw_d="${nw_d}${p},"
        done
        grep -qs narwhalcloud "$cs/overlay-images/images.json" "$MOUNT_POINT/data/containers/storage/overlay-images/images.json" && nw_d="${nw_d}podman images narwhalcloud,"
        [ -e "$MOUNT_POINT/xfs_disk.img" ] && grep -qs 'graphroot = "/data/containers/storage"' "$MOUNT_POINT/etc/containers/storage.conf" && nw_d="${nw_d}podman storage /xfs_disk.img,"
        grep -qsF '8792/api/vm-status' "$MOUNT_POINT"/opt/vm-images/instances/*/cloudinit/user-data 2>/dev/null && nw_d="${nw_d}/opt/vm-images cloud-init vm-status,"
        ou=$(disk_units | grep -E '^narwhal-agent[^ ]*\.(service|timer|socket)$' | grep -vx 'narwhal-agent.service' | head -5 | tr '\n' ',')
        [ -n "$ou" ] && nw_d="${nw_d}units ${ou}"
        [ -n "$nw_d" ] && found="${found}narwhal_agent " && det="${det}##narwhal_agent=$(echo "${nw_d%,}" | sed 's/["\\#|[:cntrl:]]/ /g' | cut -c1-400)"
        # 分销面板痕迹分级（同 GA：panel_run 强 / panel_hist 看明细）
        pr=$(grep -rioE "narwhalcloud|fuckip" "$MOUNT_POINT/etc/systemd/system" "$MOUNT_POINT/usr/local/etc" 2>/dev/null | sed "s#$MOUNT_POINT##g" | sed 's/["\\#|,[:cntrl:]]/ /g' | cut -c1-80 | head -3 | tr '\n' ',' | sed 's/,$//')
        # v15：配置目录里的平台对接地址 / narwhal-cloud 安装源（磁盘模式没有 8 秒限制，单独扫一遍；目录为空时不能调 grep -r，否则扫当前目录）
        local nd nf=""
        nd=$(disk_dirs etc usr/local/etc opt root home)
        [ -n "$nd" ] && nf=$(timeout 8 grep -rilIE "hosting\.fuckip\.me|narwhal-cloud/runman-agent" $nd 2>/dev/null | grep -ivE '\.log([.-][0-9-]+)?$' | sed "s#$MOUNT_POINT##" | grep -vE '^/(root|home/[^/]+)/\.' | head -5 | sed 's/["\\#|,[:cntrl:]]/ /g' | cut -c1-80 | tr '\n' ',' | sed 's/,$//')
        [ -n "$nf" ] && pr="${pr:+${pr},}${nf}"
        [ -n "$pr" ] && found="${found}panel_run " && det="${det}##panel_run=${pr}"
        # v15：root 与 /home 下所有用户的命令历史（*_history 含 bash/zsh/ash，及 .zhistory/.histfile）；补上 narwhal-cloud（带横杠）、runman-agent、narwhal-agent
        local h c r ph=0 phd=""
        for h in "$MOUNT_POINT"/root/.*_history "$MOUNT_POINT"/root/.zhistory "$MOUNT_POINT"/root/.histfile "$MOUNT_POINT"/home/*/.*_history "$MOUNT_POINT"/home/*/.zhistory "$MOUNT_POINT"/home/*/.histfile; do
            [ -f "$h" ] && [ ! -L "$h" ] || continue
            r=$(readlink -f "$h" 2>/dev/null); case "$r" in "$MOUNT_POINT"/*) ;; *) continue ;; esac
            c=$(grep -aciE "narwhal-?cloud|fuckip|runman-agent|narwhal-agent" "$h" 2>/dev/null || true)
            [ "${c:-0}" -gt 0 ] 2>/dev/null || continue
            ph=$((ph + c))
            phd="${phd}$(grep -ainE "narwhal-?cloud|fuckip|runman-agent|narwhal-agent" "$h" 2>/dev/null | sed 's/["\\#|,[:cntrl:]]/ /g' | cut -c1-90 | head -3 | tr '\n' ',')"
        done
        [ "$ph" -gt 0 ] && found="${found}panel_hist:${ph} " && det="${det}##panel_hist=$(echo "${phd%,}" | cut -c1-600)"
        umount "$MOUNT_POINT" 2>/dev/null
        if [ -n "$found" ]; then
            result="detected|disk|${found% }${det}"
        else
            result="clean|disk|"
        fi
    fi

    qemu-nbd --disconnect "$nbd_dev" >/dev/null 2>&1 || true
    rmdir "$MOUNT_POINT" 2>/dev/null || true
    echo "$result"
}

# 检测单个 VM 并输出一行 JSON
# 注意：批量模式通过 xargs 带 --vmid 自调用，此时 MODE=="single"，
# 不能用 MODE 区分批量/单台 —— 批量调用的标志是显式传了 --vmstatus
detect_and_output() {
    local vmid="$1" vmstatus="$2"
    local batch=false
    [ -n "$vmstatus" ] && batch=true

    # 批量模式：stopped VM 跳过（磁盘扫描太慢，需手动触发）
    if $batch && [ "$vmstatus" != "running" ]; then
        echo "{\"vmid\":\"$vmid\",\"method\":\"none\",\"status\":\"skipped\",\"evidence\":\"vm_stopped\"}"
        return
    fi

    local r
    if [ "$FORCE_DISK" = true ]; then
        r=$(check_vm_disk "$vmid")
    elif timeout 3 qm guest cmd "$vmid" ping &>/dev/null; then
        r=$(check_vm_ga "$vmid")
    elif $batch; then
        # 批量模式无GA → 标记待磁盘扫描（不阻塞批量）
        r="needs_disk_scan|none|no_guest_agent"
    else
        # 单台模式无GA → 磁盘挂载
        r=$(check_vm_disk "$vmid")
    fi

    local st m ev
    st=$(echo "$r" | cut -d'|' -f1)
    m=$(echo "$r" | cut -d'|' -f2)
    ev=$(echo "$r" | cut -d'|' -f3)
    echo "{\"vmid\":\"$vmid\",\"method\":\"$m\",\"status\":\"$st\",\"evidence\":\"$ev\"}"
}

# ---- oneline 模式（供 xargs 并行调用）----
if [ "$ONELINE" = true ]; then
    detect_and_output "$TARGET_VMID" "$VM_STATUS"
    exit 0
fi

# ---- 单台模式 ----
if [ "$MODE" = "single" ] && [ -n "$TARGET_VMID" ]; then
    # v15：带上脚本版本——后端只把当前版本规则扫出的干净结果计入磁盘扫描白名单（宿主机脚本没更新时不攒白名单）
    echo '{"script_version":"'"$CC_VERSION"'","results":['
    # 第三参数留空 = 非批量（无GA时走磁盘挂载完整检测）
    detect_and_output "$TARGET_VMID" ""
    echo ']}'
    exit 0
fi

# ---- 批量模式：xargs 并行自调用 ----
# 进度文件：每处理完一个 VM 写入 "已处理数 已发现数"，供平台后端轮询实现实时进度
PROGRESS_FILE="${CHICKEN_PROGRESS:-}"
[ -n "$PROGRESS_FILE" ] && : > "$PROGRESS_FILE" 2>/dev/null

echo '{"results":['
sep=""
n=0; found=0
qm list 2>/dev/null | awk 'NR>1 && $1 ~ /^[0-9]+$/ {print $1"|"$(NF-3)}' \
    | xargs -P "$PARALLEL" -I LINE bash -c 'v="${1%%|*}"; s="${1##*|}"; exec "'"$SELF"'" --oneline --vmid "$v" --vmstatus "$s"' _ LINE \
    | while IFS= read -r line; do
        [ -z "$line" ] && continue
        n=$((n+1))
        case "$line" in *'"detected"'*) found=$((found+1));; esac
        printf '%s%s' "$sep" "$line"
        sep=","
        [ -n "$PROGRESS_FILE" ] && echo "$n $found" > "$PROGRESS_FILE" 2>/dev/null
      done
echo
echo ']}'
