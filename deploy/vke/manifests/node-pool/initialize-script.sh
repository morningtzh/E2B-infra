#!/usr/bin/env bash
# E2B sandbox 节点 · 部署前脚本(VKE 节点池 InitializeScript)
#
# 跑在 kubelet 启动之前。这是 hugepages 唯一正确的位置 ——
# kubelet 只在启动那一刻读一次 hugepages 容量,部署后脚本已经太晚。
#
# 幂等:可重复执行。日志在 /usr/local/vke/userscripts 和 /var/log/e2b-pre-deploy.log
set -uo pipefail
exec >> /var/log/e2b-pre-deploy.log 2>&1
echo "=== $(date -Is) pre-deploy start ==="

# ---------- 1. 本地盘 → /data1 ----------
# 节点池配了一块 100G ESSD 数据盘(Ext4)。不硬编码设备名:挑最大的未挂载裸盘。
if ! mountpoint -q /data1; then
  DISK=""
  while read -r d; do
    [ "$(lsblk -nro NAME "$d" 2>/dev/null | wc -l)" = 1 ] || continue   # 跳过有分区的(系统盘)
    sz=$(blockdev --getsize64 "$d" 2>/dev/null || echo 0)
    [ -n "$DISK" ] && [ "$sz" -le "$DISK_SZ" ] && continue
    DISK="$d"; DISK_SZ="$sz"
  done < <(lsblk -dnpo NAME,TYPE,MOUNTPOINT | awk '$2=="disk" && $3=="" {print $1}')

  mkdir -p /data1
  if [ -n "$DISK" ]; then
    blkid "$DISK" >/dev/null 2>&1 || mkfs.ext4 -F "$DISK"
    UUID=$(blkid -s UUID -o value "$DISK")
    grep -q "$UUID" /etc/fstab 2>/dev/null || \
      echo "UUID=$UUID /data1 ext4 defaults,noatime,nodiratime 0 2" >> /etc/fstab
    mount /data1 && echo "mounted $DISK ($((DISK_SZ/1024/1024/1024))G) -> /data1"
  else
    echo "WARN: 没找到可用裸盘,/data1 落在系统盘(只有 40G,不够跑模板构建)"
  fi
fi
mkdir -p /data1/orchestrator/{build,build-templates,kernels,sandbox,template,volumes} /data1/tmp

# ---------- 2. hugepages(必须在 kubelet 之前)----------
# 生产是内存 85%。第一轮用 60% 验链路,稳定后再调。
MEM_KB=$(awk '/MemTotal/{print $2}' /proc/meminfo)
PCT="${E2B_HUGEPAGE_PERCENT:-60}"
PAGES=$(( MEM_KB * PCT / 100 / 2048 ))

echo "vm.nr_hugepages=${PAGES}" > /etc/sysctl.d/90-e2b-hugepages.conf
sysctl -q -p /etc/sysctl.d/90-e2b-hugepages.conf

GOT=$(cat /proc/sys/vm/nr_hugepages)
echo "hugepages: want=${PAGES} got=${GOT} (${PCT}% of $((MEM_KB/1024/1024))GiB)"
[ "$GOT" -ge $(( PAGES * 95 / 100 )) ] || echo "WARN: 预留不足 95%,内存可能已碎片化"

mkdir -p /mnt/hugepages
mountpoint -q /mnt/hugepages || mount -t hugetlbfs none /mnt/hugepages
grep -q '^none /mnt/hugepages' /etc/fstab 2>/dev/null || \
  echo "none /mnt/hugepages hugetlbfs defaults 0 0" >> /etc/fstab

# ---------- 3. 重启后能自动恢复的配置 ----------
# 写进 /etc → 重启自动生效 → DaemonSet 的 initContainer 不用重复做
printf 'nbd\ntun\nkvm\n' > /etc/modules-load.d/e2b.conf
echo "options nbd nbds_max=4096 max_part=0" > /etc/modprobe.d/e2b-nbd.conf

cat > /etc/sysctl.d/99-e2b.conf <<'EOF'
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

cat > /etc/udev/rules.d/97-nbd-device.rules <<'EOF'
ACTION=="add|change", KERNEL=="nbd*", OPTIONS:="nowatch"
KERNEL=="nbd*", GROUP="disk", MODE="0660"
EOF
udevadm control --reload-rules 2>/dev/null && udevadm trigger 2>/dev/null || true

modprobe nbd nbds_max=4096 max_part=0 2>/dev/null || true
modprobe tun 2>/dev/null || true
modprobe kvm 2>/dev/null || true

# ---------- 4. orchestrator 会在宿主机 exec 的工具 ----------
MISSING=""
for t in iptables rsync mkfs.ext4 tune2fs e2fsck ip nsenter; do
  command -v "$t" >/dev/null 2>&1 || MISSING="$MISSING $t"
done
if [ -n "$MISSING" ]; then
  echo "installing:$MISSING"
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o DPkg::Lock::Timeout=300 update -qq
  apt-get -o DPkg::Lock::Timeout=300 install -y -qq \
    iptables rsync e2fsprogs iproute2 util-linux
fi

echo "=== $(date -Is) pre-deploy done  kvm=$([ -c /dev/kvm ] && echo YES || echo NO) ==="
