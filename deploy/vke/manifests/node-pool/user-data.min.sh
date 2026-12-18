#!/usr/bin/env bash
set -uo pipefail
exec >> /var/log/e2b-post.log 2>&1
echo "=== $(date -Is) post check ==="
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
echo "data1=$(df -h /data1 2>/dev/null|tail -1)"
echo "=== $(date -Is) post done F=$F ==="
exit 0
