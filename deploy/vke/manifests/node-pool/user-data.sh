#!/usr/bin/env bash
# E2B sandbox 节点 · 部署执行脚本(VKE 节点池 UserData)
#
# kubelet 已启动后执行。所以【不能】用来配 hugepages —— kubelet 只在启动那刻
# 读一次容量,这里改了不会被上报。
#
# 定位:自检 + 留证据。幂等、只读、永远 exit 0。
# 日志:/usr/local/vke/userscripts/ 以及 /var/log/e2b-post-deploy.log
set -uo pipefail
exec >> /var/log/e2b-post-deploy.log 2>&1
echo "=== $(date -Is) post-deploy check ==="

FAIL=0
chk() {
  if eval "$2" >/dev/null 2>&1; then printf 'OK   %s\n' "$1"
  else printf 'FAIL %s\n' "$1"; FAIL=$((FAIL+1)); fi
}

# 这台机器到底能不能跑 Firecracker
chk "/dev/kvm"           '[ -c /dev/kvm ]'
chk "/dev/net/tun"       '[ -c /dev/net/tun ]'
chk "/dev/nbd0"          '[ -b /dev/nbd0 ]'
chk "cgroup v2"          '[ -f /sys/fs/cgroup/cgroup.controllers ]'
chk "page size = 4096"   '[ "$(getconf PAGESIZE)" = 4096 ]'

# preflight 的两道版本闸
chk "kernel >= 6.8"      '[ "$(printf "%s\n6.8\n" "$(uname -r | cut -d- -f1)" | sort -V | head -1)" = "6.8" ]'
chk "glibc >= 2.34"      '[ "$(printf "%s\n2.34\n" "$(ldd --version | awk "NR==1{print \$NF}")" | sort -V | head -1)" = "2.34" ]'

# InitializeScript 的成果
chk "/data1 已挂载"     'mountpoint -q /data1'
chk "hugetlbfs 已挂载"  'mountpoint -q /mnt/hugepages'
chk "hugepages > 0"     '[ "$(awk "/HugePages_Total/{print \$2}" /proc/meminfo)" -gt 0 ]'
chk "nbds_max >= 4096"  '[ "$(cat /sys/module/nbd/parameters/nbds_max 2>/dev/null || echo 0)" -ge 4096 ]'
chk "gc_thresh3 = 8192" '[ "$(sysctl -n net.ipv4.neigh.default.gc_thresh3 2>/dev/null)" = 8192 ]'
chk "max_map_count"     '[ "$(sysctl -n vm.max_map_count 2>/dev/null)" = 1048576 ]'

# orchestrator 要 exec 的
for t in iptables rsync mkfs.ext4 tune2fs e2fsck ip nsenter; do
  chk "tool: $t" "command -v $t"
done

echo "--- 实际值 ---"
echo "kernel:     $(uname -r)"
echo "glibc:      $(ldd --version | awk 'NR==1{print $NF}')"
echo "MemTotal:   $(awk '/MemTotal/{printf "%.0f GiB\n", $2/1048576}' /proc/meminfo)"
echo "hugepages:  $(awk '/HugePages_Total/{print $2}' /proc/meminfo) total / $(awk '/HugePages_Free/{print $2}' /proc/meminfo) free"
echo "cpu:        $(nproc) logical"
echo "/data1:     $(df -h /data1 2>/dev/null | tail -1)"
echo "default if: $(ip route 2>/dev/null | awk '/^default/{print $5; exit}')"
echo "mtu:        $(ip link show "$(ip route | awk '/^default/{print $5; exit}')" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="mtu") print $(i+1)}')"

echo "=== $(date -Is) post-deploy done, ${FAIL} failure(s) ==="

# 故意 exit 0:让节点正常加入集群,问题从日志看。
# 这里 exit 非 0 可能导致节点加不进来,反而更难排查。
exit 0
