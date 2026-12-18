#!/usr/bin/env bash
# 镜像自检 —— 构建完立刻跑,确认镜像满足 orchestrator 的全部运行前提,
# 并且 fc-* 制品齐全。在镜像里跑,不需要节点:
#   docker run --rm <image> /opt/e2b/verify-image.sh
set -uo pipefail
P=/opt/e2b/payload
F=0
ok(){  printf 'OK   %s\n' "$1"; }
bad(){ printf 'FAIL %s\n' "$1"; F=$((F+1)); }

echo "=== 1. glibc >= 2.34(orchestrator ELF 硬下限) ==="
G=$(ldd --version 2>/dev/null | awk 'NR==1{print $NF}')
if [ "$(printf '%s\n2.34\n' "$G" | sort -V | head -1)" = "2.34" ]; then
  ok "glibc $G"
else
  bad "glibc $G < 2.34 —— 必须用 glibc 系基础镜像,不能 Alpine/musl/scratch"
fi

echo
echo "=== 2. orchestrator 二进制 ==="
if [ -x "$P/orchestrator" ]; then
  ok "payload/orchestrator 存在且可执行  $(du -h "$P/orchestrator" | cut -f1)"
  echo "     sha256: $(sha256sum "$P/orchestrator" | cut -c1-16)..."
  if ldd "$P/orchestrator" >/dev/null 2>&1; then
    MISS=$(ldd "$P/orchestrator" 2>/dev/null | grep -c 'not found' || true)
    if [ "${MISS:-0}" = "0" ]; then
      ok "动态库全部可解析"
    else
      bad "有 $MISS 个动态库缺失:"
      ldd "$P/orchestrator" 2>/dev/null | grep 'not found' | sed 's/^/       /'
    fi
    NEED=$(objdump -T "$P/orchestrator" 2>/dev/null | grep -oE 'GLIBC_[0-9.]+' | sort -V | tail -1)
    [ -n "$NEED" ] && echo "     需要的 glibc 符号上限: $NEED"
    # 能否真的启动(--help 不应 segfault / 不应报缺库)
    if "$P/orchestrator" --help >/dev/null 2>&1 || [ $? -le 2 ]; then
      ok "二进制可加载执行"
    else
      bad "二进制无法执行"
    fi
  else
    echo "     (静态链接或 ldd 不适用)"
  fi
else
  bad "payload/orchestrator 缺失或不可执行"
fi

echo
echo "=== 3. nsenter(launcher 靠它进宿主机命名空间) ==="
command -v nsenter >/dev/null 2>&1 \
  && ok "$(nsenter --version 2>/dev/null | head -1)" \
  || bad "nsenter 缺失 —— 装 util-linux"

echo
echo "=== 4. orchestrator 在宿主机 exec 的工具 ==="
for t in iptables rsync mkfs.ext4 tune2fs e2fsck ip; do
  command -v "$t" >/dev/null 2>&1 && ok "$t" || bad "$t 缺失"
done

echo
echo "=== 5. fc-* 制品 ==="
# envd
[ -x "$P/fc-envd/envd" ] \
  && ok "fc-envd/envd  $(du -h "$P/fc-envd/envd" | cut -f1)" \
  || bad "fc-envd/envd 缺失"

# kernels
NK=$(find "$P/fc-kernels" -name vmlinux.bin 2>/dev/null | wc -l)
[ "$NK" -ge 1 ] && ok "fc-kernels: $NK 个 vmlinux.bin" || bad "fc-kernels 为空"
find "$P/fc-kernels" -name vmlinux.bin 2>/dev/null | sed "s|$P/fc-kernels/|       |"

# firecracker —— 生产实测用的是 v1.14-0.2.0/amd64
NF=$(find "$P/fc-versions" -name firecracker 2>/dev/null | wc -l)
[ "$NF" -ge 1 ] && ok "fc-versions: $NF 个 firecracker" || bad "fc-versions 为空"
find "$P/fc-versions" -name firecracker 2>/dev/null | sed "s|$P/fc-versions/|       |"
if [ -x "$P/fc-versions/v1.14-0.2.0/amd64/firecracker" ]; then
  ok "生产在用的 v1.14-0.2.0/amd64/firecracker 在"
else
  bad "缺 v1.14-0.2.0/amd64/firecracker —— 生产 7 个 FC 进程都用这个版本"
fi

# busybox
NB=$(find "$P/fc-busybox" -name busybox 2>/dev/null | wc -l)
[ "$NB" -ge 1 ] && ok "fc-busybox: $NB 个 busybox" || bad "fc-busybox 为空"

echo
echo "=== 6. 安装脚本 ==="
[ -x /opt/e2b/install-artifacts.sh ] \
  && ok "install-artifacts.sh 可执行" \
  || bad "install-artifacts.sh 缺失"

echo
echo "=== 7. 架构 ==="
A=$(uname -m)
[ "$A" = "x86_64" ] && ok "arch $A" || bad "arch $A —— 生产二进制是 amd64"

echo
echo "================================================"
if [ "$F" = "0" ]; then
  echo "镜像自检通过 ($(date -Is))"
  exit 0
else
  echo "镜像自检失败:$F 项"
  exit 1
fi
