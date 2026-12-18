#!/bin/bash
# iptables 成本微基准。全部在【临时自建 chain / 临时 netns】里做,
# 不碰 orchestrator 正在用的规则。纯 ASCII。
set -u

echo "=== 0. 当前表规模 ==="
echo "  filter 规则 $(iptables-save 2>/dev/null | grep -c '^-A')"
echo "  nat    规则 $(iptables-save -t nat 2>/dev/null | grep -c '^-A')"
echo "  netns      $(ls /var/run/netns/ 2>/dev/null | wc -l)"

echo
echo "=== 1. iptables-save 全表 dump 耗时(纯只读,反映表大小的影响)==="
for i in 1 2 3 4 5; do
  s=$(date +%s%N)
  iptables-save >/dev/null 2>&1
  e=$(date +%s%N)
  echo "  #$i  $(( (e-s)/1000000 )) ms"
done

echo
echo "=== 2. 单条规则 add/del 耗时(在自建 chain 里,不影响现网规则)==="
iptables -N E2BBENCH 2>/dev/null || iptables -F E2BBENCH 2>/dev/null
tot=0
for i in $(seq 1 20); do
  s=$(date +%s%N)
  iptables -A E2BBENCH -s "10.199.$((i/256)).$((i%256))/32" -j ACCEPT 2>/dev/null
  e=$(date +%s%N)
  d=$(( (e-s)/1000000 ))
  tot=$((tot+d))
  [ "$i" -le 5 ] && echo "  add #$i  ${d} ms"
done
echo "  20 条 add 合计 ${tot} ms,平均 $((tot/20)) ms/条"

echo
echo "=== 3. 并发 iptables 是否被 xtables 锁串行化 ==="
echo "  (10 个并发各加 1 条规则;若锁串行,总耗时约等于 10 x 单条耗时)"
s=$(date +%s%N)
for i in $(seq 1 10); do
  iptables -A E2BBENCH -s "10.200.$((i/256)).$((i%256))/32" -j ACCEPT 2>/dev/null &
done
wait
e=$(date +%s%N)
par=$(( (e-s)/1000000 ))
echo "  10 个并发合计 ${par} ms"
echo "  串行预期 $((tot/20*10)) ms;若接近 -> 锁串行化成立"

echo
echo "=== 4. 跨 netns 并发:xtables 锁是全局还是 per-netns ==="
ip netns add e2bb1 2>/dev/null
ip netns add e2bb2 2>/dev/null
# 先各自建 chain
ip netns exec e2bb1 iptables -N B1 2>/dev/null
ip netns exec e2bb2 iptables -N B2 2>/dev/null
s=$(date +%s%N)
for i in $(seq 1 5); do
  ip netns exec e2bb1 iptables -A B1 -s "10.201.0.$i/32" -j ACCEPT 2>/dev/null &
  ip netns exec e2bb2 iptables -A B2 -s "10.202.0.$i/32" -j ACCEPT 2>/dev/null &
done
wait
e=$(date +%s%N)
echo "  两个 netns 各 5 条并发,合计 $(( (e-s)/1000000 )) ms"
echo "  (含 ip netns exec 的 fork 开销,只看量级)"

echo
echo "=== 5. 清理基准产物 ==="
iptables -F E2BBENCH 2>/dev/null && iptables -X E2BBENCH 2>/dev/null && echo "  E2BBENCH chain 已删"
ip netns del e2bb1 2>/dev/null && echo "  netns e2bb1 已删"
ip netns del e2bb2 2>/dev/null && echo "  netns e2bb2 已删"
echo "  复查 filter 规则数 $(iptables-save 2>/dev/null | grep -c '^-A')  (应回到开头的值)"
