#!/bin/bash
# 轻量 CPU 采样:只读 /proc/stat 全局 + orchestrator 主进程。
# 不遍历所有 /proc/[0-9]*(那台机器 12000+ 线程,上次那样做超时了)。
N="${1:-12}"

OPID=$(pgrep -f '/var/lib/e2b/bin/orchestrator' 2>/dev/null | head -1)

read_stat() { awk '/^cpu /{idle=$5+$6; tot=0; for(i=2;i<=9;i++) tot+=$i; print tot, idle}' /proc/stat; }
read_proc() { if [ -n "$OPID" ]; then awk '{print $14+$15}' "/proc/$OPID/stat" 2>/dev/null || echo 0; else echo 0; fi; }
read_thr()  { if [ -n "$OPID" ]; then awk '/^Threads/{print $2}' "/proc/$OPID/status" 2>/dev/null || echo 0; else echo 0; fi; }

set -- $(read_stat); T0=$1; I0=$2
P0=$(read_proc)
FC0=$(pgrep -c firecracker 2>/dev/null || true); FC0=${FC0:-0}
sleep "$N"
set -- $(read_stat); T1=$1; I1=$2
P1=$(read_proc)
FC1=$(pgrep -c firecracker 2>/dev/null || true); FC1=${FC1:-0}

DT=$((T1-T0)); DI=$((I1-I0)); DP=$((P1-P0))
CORES=$(nproc)

echo "  window=${N}s cores=$CORES"
if [ "$DT" -gt 0 ]; then
  BUSY=$(( (DT-DI) * 100 / DT ))
  echo "  all-cpu busy ${BUSY}%  =>  $(awk -v a=$((DT-DI)) -v n="$N" 'BEGIN{printf "%.1f", a/(n*100)}') cores busy"
fi
echo "  orchestrator pid=${OPID:-none}  used $(awk -v d="$DP" -v n="$N" 'BEGIN{printf "%.2f", d/(n*100)}') cores  threads=$(read_thr)"
echo "  firecracker procs $FC0 -> $FC1"
echo "  load=$(cut -d' ' -f1-3 /proc/loadavg)"
echo "  $(awk '/^procs_running/{r=$2} /^procs_blocked/{b=$2} END{print "procs_running="r"  procs_blocked="b}' /proc/stat)"
