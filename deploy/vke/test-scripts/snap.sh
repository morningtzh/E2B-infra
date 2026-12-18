#!/bin/bash
# 节点侧资源快照。纯 ASCII(nsenter 下中文会乱码)。
# 修了 cost.sh 的 bug:netns/iptables 是按【槽位】增长的,不是每沙箱固定数,
# 所以不做 "x / fc" 这种无意义的除法。
hpt=$(awk '/HugePages_Total/{print $2}' /proc/meminfo)
hpf=$(awk '/HugePages_Free/{print $2}' /proc/meminfo)
hpr=$(awk '/HugePages_Rsvd/{print $2}' /proc/meminfo)
fc=$(pgrep -c firecracker 2>/dev/null || true); fc=${fc:-0}
cg=$(ls -d /sys/fs/cgroup/e2b/*/ 2>/dev/null | wc -l)
ns=$(ls /var/run/netns/ 2>/dev/null | wc -l)
nbd=0
for d in /sys/block/nbd*/size; do
  s=$(cat "$d" 2>/dev/null || echo 0)
  [ "$s" != "0" ] && nbd=$((nbd+1))
done
fcrss=0
for p in $(pgrep firecracker 2>/dev/null); do
  r=$(awk '/^VmRSS/{print $2}' "/proc/$p/status" 2>/dev/null || echo 0)
  fcrss=$((fcrss+r))
done
ipt=$(iptables-save 2>/dev/null | grep -c '^-A')
iptn=$(iptables-save -t nat 2>/dev/null | grep -c '^-A')
ct=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo 0)
ctmax=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo 0)
thr=$(ps -eLf 2>/dev/null | wc -l)
load=$(cut -d' ' -f1-3 /proc/loadavg)
d1=$(df -BM /data1 2>/dev/null | awk 'NR==2{print $3}' | tr -dc '0-9')
memav=$(awk '/^MemAvailable/{printf "%.0f", $2/1048576}' /proc/meminfo)

faulted=$((hpt-hpf))
echo "fc=$fc cgroup=$cg"
echo "hp_faulted=$faulted hp_rsvd=$hpr hp_free=$hpf hp_total=$hpt hp_pct=$(( faulted * 100 / hpt ))"
echo "netns=$ns nbd_used=$nbd iptables=$ipt nat=$iptn"
echo "fc_rss_mb=$((fcrss/1024)) threads=$thr conntrack=$ct/$ctmax"
echo "mem_avail_gb=$memav data1_mb=$d1 load=$load"
if [ "$fc" -gt 0 ]; then
  echo "per_sbx: hp_pages=$((faulted/fc)) hp_mib=$(( (faulted/fc)*2 )) rss_mb=$((fcrss/fc/1024))"
fi
