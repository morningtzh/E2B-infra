#!/usr/bin/env bash
# 把镜像里的 orchestrator 二进制和 fc-* 制品安装到【宿主机】文件系统。
#
# 为什么需要这一步:
#   launcher 用 `nsenter -t 1 -m` 进宿主机 mount namespace 执行 orchestrator,
#   那个进程看到的是宿主机根文件系统,看不到容器镜像层。所以制品必须落到宿主机。
#   交接文档原文:"只 COPY 到容器层不够"。
#
# 用法(DaemonSet initContainer):
#   volumeMounts: hostPath / -> /host
#   command: ["/opt/e2b/install-artifacts.sh"]
#
# 幂等:用 sha256 比对,内容相同就跳过,不重复写。
set -uo pipefail

HOST_ROOT="${HOST_ROOT:-/host}"
SRC="${SRC:-/opt/e2b/payload}"
# 默认值必须和 orchestrator-launch.sh 里写死的 exec 路径一致
# (上游原版硬编码 /var/lib/e2b/bin/orchestrator)。装到别处 launcher 会 exec 空气。
ORCH_DEST="${ORCH_DEST:-/var/lib/e2b/bin/orchestrator}"

log(){ echo "install-artifacts: $*"; }
die(){ echo "install-artifacts: $1" >&2; echo "FIX: $2" >&2; exit 1; }

[ -d "$HOST_ROOT" ] || die "$HOST_ROOT 不存在" \
  "DaemonSet 要挂 hostPath / 到 $HOST_ROOT(initContainer 需要 privileged)"
[ -d "$SRC" ] || die "$SRC 不存在" "镜像构建时 payload 没进去,检查 Dockerfile 的 COPY"

F=0

# install_one <源文件> <宿主机目标路径(不含 HOST_ROOT 前缀)> <mode>
install_one() {
  local src="$1" rel="$2" mode="$3"
  local dest="${HOST_ROOT}${rel}"
  [ -f "$src" ] || { log "WARN 源缺失 $src"; F=$((F+1)); return; }
  if [ -f "$dest" ]; then
    local a b
    a=$(sha256sum "$src"  | cut -d' ' -f1)
    b=$(sha256sum "$dest" | cut -d' ' -f1)
    if [ "$a" = "$b" ]; then
      chmod "$mode" "$dest" 2>/dev/null || true
      return
    fi
  fi
  mkdir -p "$(dirname "$dest")" || { log "WARN mkdir 失败 $(dirname "$dest")"; F=$((F+1)); return; }
  # 原子写:先写 .tmp 再 mv,避免 orchestrator 正在读时被截断
  if cp "$src" "$dest.tmp" && chmod "$mode" "$dest.tmp" && mv -f "$dest.tmp" "$dest"; then
    log "installed $rel"
  else
    rm -f "$dest.tmp" 2>/dev/null
    log "WARN 安装失败 $rel"; F=$((F+1))
  fi
}

log "=== 开始 ($(date -Is)) ==="

# ── 1. orchestrator 二进制 ──────────────────────────────────────────
install_one "$SRC/orchestrator" "$ORCH_DEST" 0755

# ── 2. fc-* 制品 ────────────────────────────────────────────────────
# 保留目录层级。v1.12.1_* 无 arch 子目录,v1.14-* 有 amd64/ —— 用 find 遍历
# 而不是假设固定深度。
install_one "$SRC/fc-envd/envd" "/fc-envd/envd" 0755

while IFS= read -r f; do
  install_one "$f" "/fc-kernels/${f#$SRC/fc-kernels/}" 0644
done < <(find "$SRC/fc-kernels" -type f -name 'vmlinux.bin' 2>/dev/null)

while IFS= read -r f; do
  install_one "$f" "/fc-versions/${f#$SRC/fc-versions/}" 0755
done < <(find "$SRC/fc-versions" -type f -name 'firecracker' 2>/dev/null)

while IFS= read -r f; do
  install_one "$f" "/fc-busybox/${f#$SRC/fc-busybox/}" 0755
done < <(find "$SRC/fc-busybox" -type f -name 'busybox' 2>/dev/null)

# ── 3. orchestrator 需要的空目录 ────────────────────────────────────
# /fc-vm 是 sandbox rootfs 的挂载点;/var/run/netns 在 tmpfs 上,重启会丢
for d in /fc-vm /var/run/netns /var/lib/e2b/bin; do
  mkdir -p "${HOST_ROOT}${d}" 2>/dev/null || { log "WARN mkdir $d 失败"; F=$((F+1)); }
done

# ── 4. 汇报 ─────────────────────────────────────────────────────────
log "--- 宿主机上的制品 ---"
for p in "$ORCH_DEST" /fc-envd/envd; do
  if [ -f "${HOST_ROOT}${p}" ]; then
    log "  $p  $(du -h "${HOST_ROOT}${p}" | cut -f1)"
  else
    log "  $p  缺失"; F=$((F+1))
  fi
done
log "  /fc-versions: $(find "${HOST_ROOT}/fc-versions" -name firecracker 2>/dev/null | wc -l) 个 firecracker"
log "  /fc-kernels:  $(find "${HOST_ROOT}/fc-kernels" -name vmlinux.bin 2>/dev/null | wc -l) 个 kernel"
log "  /fc-busybox:  $(find "${HOST_ROOT}/fc-busybox" -name busybox 2>/dev/null | wc -l) 个 busybox"

if [ "$F" = "0" ]; then
  log "=== 完成,无错误 ($(date -Is)) ==="
  exit 0
else
  log "=== 完成,但有 $F 项异常 ($(date -Is)) ==="
  # 不 exit 1:让 DaemonSet 继续起,问题从日志看。
  # 真正的硬前提由 preflight.sh 把关。
  exit 0
fi
