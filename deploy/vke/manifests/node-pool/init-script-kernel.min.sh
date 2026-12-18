#!/usr/bin/env bash
set -uo pipefail
exec >> /var/log/e2b-post.log 2>&1
echo "=== $(date -Is) post start k=$(uname -r) ==="
X=""
for t in iptables rsync mkfs.ext4 tune2fs e2fsck ip nsenter; do command -v $t >/dev/null 2>&1||X="$X $t"; done
if [ -n "$X" ]; then
  echo "install:$X"
  export DEBIAN_FRONTEND=noninteractive
  timeout 180 apt-get update -qq || echo "WARN apt update failed"
  timeout 300 apt-get install -y -qq iptables rsync e2fsprogs iproute2 util-linux || echo "WARN apt install failed"
fi
modprobe nbd nbds_max=4096 max_part=0 2>/dev/null || echo "WARN modprobe nbd failed"
echo "nbds_max=$(cat /sys/module/nbd/parameters/nbds_max 2>/dev/null||echo 0)"
if ! uname -r|grep -q '^6\.14'; then
echo "--- kup from $(uname -r) ---"
systemctl stop elkeid-agent 2>/dev/null; systemctl disable elkeid-agent 2>/dev/null
dkms status 2>/dev/null|cut -d, -f1|sort -u|while read -r m; do [ -n "$m" ]&&dkms remove "$m" --all 2>/dev/null&&echo "rm $m"; done
echo "dkms=[$(dkms status 2>/dev/null|tr '\n' ';')]"
export DEBIAN_FRONTEND=noninteractive
timeout 180 apt-get update -qq||echo "WARN aptupd"
if timeout 900 apt-get install -y -qq linux-image-generic-6.14 linux-headers-generic-6.14; then
B=$(dpkg -C 2>/dev/null|head -3)
[ -n "$B" ]&&echo "FATAL dpkg:$B"||{ echo "reboot scheduled +1min"; shutdown -r +1; }
else echo "WARN kinst failed"; dpkg -C 2>/dev/null|head -3; fi
fi
F=0
c(){ eval "$2" >/dev/null 2>&1 && printf 'OK   %s\n' "$1" || { printf 'FAIL %s\n' "$1"; F=$((F+1)); }; }
c /dev/kvm '[ -c /dev/kvm ]'
c /dev/net/tun '[ -c /dev/net/tun ]'
c /dev/nbd0 '[ -b /dev/nbd0 ]'
c cgroup2 '[ -f /sys/fs/cgroup/cgroup.controllers ]'
c page4k '[ "$(getconf PAGESIZE)" = 4096 ]'
c data1 'mountpoint -q /data1'
c hugetlbfs 'mountpoint -q /mnt/hugepages'
c hugepages '[ "$(awk "/HugePages_Total/{print \$2}" /proc/meminfo)" -gt 0 ]'
c nbds4096 '[ "$(cat /sys/module/nbd/parameters/nbds_max 2>/dev/null||echo 0)" -ge 4096 ]'
c arp8192 '[ "$(sysctl -n net.ipv4.neigh.default.gc_thresh3 2>/dev/null)" = 8192 ]'
for t in iptables rsync mkfs.ext4 e2fsck ip nsenter; do c "tool:$t" "command -v $t"; done
echo "kernel=$(uname -r) glibc=$(ldd --version|awk 'NR==1{print $NF}') cpu=$(nproc)"
echo "mem=$(awk '/MemTotal/{printf "%.0fGiB",$2/1048576}' /proc/meminfo) hp=$(awk '/HugePages_Total/{print $2}' /proc/meminfo)/$(awk '/HugePages_Free/{print $2}' /proc/meminfo)"
echo "peak=$(stat -c %A /sys/fs/cgroup/memory.peak 2>/dev/null||echo NONE)"
echo "=== $(date -Is) post done F=$F ==="
exit 0
