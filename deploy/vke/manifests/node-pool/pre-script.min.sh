#!/usr/bin/env bash
# VKE PreScript —— 部署节点前执行(kubelet 启动之前)
# 两条禁令:
#   1. 禁止网络操作 —— 此阶段 NAT 路由可能未就绪
#   2. 禁止加载 nbd(nbds_max=4096)—— 会让 VKE node-init 的块设备遍历淹没日志管道
set -uo pipefail
exec >> /var/log/e2b-pre.log 2>&1
echo "=== $(date -Is) pre start ==="
if ! mountpoint -q /data1; then
  D=""; S=0
  while read -r d; do
    [ "$(lsblk -nro NAME "$d" 2>/dev/null|wc -l)" = 1 ] || continue
    z=$(blockdev --getsize64 "$d" 2>/dev/null||echo 0)
    [ "$z" -gt "$S" ] && { D="$d"; S="$z"; }
  done < <(lsblk -dnpo NAME,TYPE,MOUNTPOINT|awk '$2=="disk"&&$3==""{print $1}')
  mkdir -p /data1
  if [ -n "$D" ]; then
    blkid "$D" >/dev/null 2>&1 || mkfs.ext4 -F "$D"
    U=$(blkid -s UUID -o value "$D")
    grep -q "$U" /etc/fstab 2>/dev/null || echo "UUID=$U /data1 ext4 defaults,noatime,nodiratime 0 2" >>/etc/fstab
    mount /data1 && echo "disk $D $((S/1073741824))G -> /data1"
  else echo "WARN no spare disk"; fi
fi
mkdir -p /data1/orchestrator/{build,build-templates,kernels,sandbox,template,volumes} /data1/tmp
M=$(awk '/MemTotal/{print $2}' /proc/meminfo); P="${E2B_HUGEPAGE_PERCENT:-60}"
N=$((M*P/100/2048))
echo "vm.nr_hugepages=$N" >/etc/sysctl.d/90-e2b-hugepages.conf
sysctl -q -p /etc/sysctl.d/90-e2b-hugepages.conf
G=$(cat /proc/sys/vm/nr_hugepages); echo "hugepages want=$N got=$G (${P}% of $((M/1048576))GiB)"
[ "$G" -ge $((N*95/100)) ] || echo "WARN hugepage short"
mkdir -p /mnt/hugepages
mountpoint -q /mnt/hugepages || mount -t hugetlbfs none /mnt/hugepages
grep -q '^none /mnt/hugepages' /etc/fstab 2>/dev/null || echo "none /mnt/hugepages hugetlbfs defaults 0 0" >>/etc/fstab
printf 'nbd\ntun\nkvm\n' >/etc/modules-load.d/e2b.conf
echo "options nbd nbds_max=4096 max_part=0" >/etc/modprobe.d/e2b-nbd.conf
cat >/etc/sysctl.d/99-e2b.conf <<'EOF'
net.ipv4.neigh.default.gc_thresh1=2048
net.ipv4.neigh.default.gc_thresh2=4096
net.ipv4.neigh.default.gc_thresh3=8192
net.ipv6.neigh.default.gc_thresh1=2048
net.ipv6.neigh.default.gc_thresh2=4096
net.ipv6.neigh.default.gc_thresh3=8192
vm.max_map_count=1048576
net.core.somaxconn=65535
net.core.netdev_max_backlog=65535
net.ipv4.tcp_max_syn_backlog=65535
net.ipv4.ip_forward=1
vm.dirty_background_ratio=20
vm.dirty_ratio=40
EOF
sysctl -q --system
cat >/etc/udev/rules.d/97-nbd-device.rules <<'EOF'
ACTION=="add|change", KERNEL=="nbd*", OPTIONS:="nowatch"
KERNEL=="nbd*", GROUP="disk", MODE="0660"
EOF
udevadm control --reload-rules 2>/dev/null && udevadm trigger 2>/dev/null || true
# 注意:这里【不】加载 nbd。
# nbds_max=4096 会立刻创建 4096 个 /sys/block/nbd* 设备,而 VKE 的 node-init
# (install.sh)会遍历所有块设备并逐个 echo 调试信息 —— 4096 个设备产出约 2.6 万行
# 日志,把 cloud-init 的 tee 管道写满,install.sh 阻塞在 pipe_write 永不返回。
# 配置写进 /etc/modprobe.d 即可,实际加载留给 InitializeScript(node-init 之后)。
modprobe tun 2>/dev/null||true; modprobe kvm 2>/dev/null||true
echo "=== $(date -Is) pre done kvm=$([ -c /dev/kvm ]&&echo YES||echo NO) ==="
