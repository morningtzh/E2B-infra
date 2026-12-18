# orchestrator 运行镜像 + fc-* 制品
#
# 用途:把 orchestrator 二进制和 Firecracker/kernel/envd/busybox 制品装进一个镜像,
# 由 DaemonSet 的 initContainer 安装到宿主机,再由 launcher 通过 nsenter 启动。
#
# ─────────────────────────────────────────────────────────────────────
# 为什么制品放 /opt/e2b/payload 而不是直接 COPY 到 /fc-versions:
#
#   launcher 用 `nsenter -t 1 -m` 进入【宿主机的 mount namespace】执行 orchestrator。
#   那个进程看到的是宿主机根文件系统,看不到容器镜像层。所以:
#     · 只 COPY 到容器里的 /fc-versions —— orchestrator 读不到
#     · 必须由 initContainer 把 payload 装到宿主机的 /fc-* 和 /var/lib/e2b/bin
#   交接文档 START-HERE.md 原文:
#     "如果 launcher 通过 nsenter 使用宿主机 mount namespace 和根文件系统,
#      这些文件需要安装到宿主机可见路径,只 COPY 到容器层不够。"
#
#   install-artifacts.sh 做这件事(挂 hostPath / 到 /host 后 rsync 过去)。
# ─────────────────────────────────────────────────────────────────────
#
# 为什么 fc-* 制品要烤进镜像,不用 fetch-artifacts.sh 从公共桶拉:
#   生产用的 firecracker 是 E2B 定制 release line `v1.14-0.2.0`(含 memfd/UFFD/
#   write-protect 等扩展协议),公共桶里没有。用同版本号的 upstream FC 替换后
#   无法恢复生产快照。而且旧模板可能指向 v1.12.1_* 这些节点上才有的版本。
#
# 硬要求(实测):
#   · 基础镜像必须 glibc 系。orchestrator ELF 依赖 /lib64/ld-linux-x86-64.so.2
#     和 libc.so.6,最高符号版本 GLIBC_2.34。debian:12-slim 是 2.36,满足。
#     不能用 Alpine(musl)或 scratch。
#   · 必须带 nsenter(util-linux)—— launcher 靠它进宿主机命名空间。
#   · orchestrator 会在宿主机 exec:iptables rsync mkfs.ext4 tune2fs e2fsck ip
#     base 自带 mkfs.ext4/tune2fs/e2fsck/nsenter,缺 iptables/rsync/ip。
#
# 构建:
#   docker build -t <registry>/e2b/orchestrator:<tag> .
# 验证:
#   docker run --rm <image> /opt/e2b/verify-image.sh

FROM debian:12-slim

# apt 换国内源 —— 构建机在境内,deb.debian.org 实测会卡住(拉 Packages 索引
# 停在 8790kB 不动)。debian:12 用 deb822 格式的 /etc/apt/sources.list.d/debian.sources。
# 想用官方源构建时传 --build-arg APT_MIRROR=deb.debian.org
ARG APT_MIRROR=mirrors.aliyun.com
RUN set -eux; \
    if [ -f /etc/apt/sources.list.d/debian.sources ]; then \
        sed -i "s|deb.debian.org|${APT_MIRROR}|g" /etc/apt/sources.list.d/debian.sources; \
    fi; \
    if [ -f /etc/apt/sources.list ]; then \
        sed -i "s|deb.debian.org|${APT_MIRROR}|g" /etc/apt/sources.list; \
    fi

# 安装 orchestrator 在宿主机侧会 exec 的工具。
# util-linux 提供 nsenter;e2fsprogs 提供 mkfs.ext4/tune2fs/e2fsck;iproute2 提供 ip。
# rsync 既是 orchestrator 的依赖,也是 install-artifacts.sh 装制品用的。
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      iptables \
      rsync \
      e2fsprogs \
      iproute2 \
      util-linux \
      ca-certificates \
      curl \
 && rm -rf /var/lib/apt/lists/*

# ── orchestrator 二进制 ──────────────────────────────────────────────
# 来源:生产节点 192.168.128.208 的运行进程 /proc/<pid>/exe
#       与 /mnt/nfs/prod/2026.30/orchestrator 字节一致(sha256 d33d3262...)
# 注意:该构建标记 vcs.modified=true,无法从干净提交重建相同文件。
COPY payload/orchestrator /opt/e2b/payload/orchestrator

# ── fc-* 制品 ────────────────────────────────────────────────────────
# 保留原始目录层级。注意两种层级并存:
#   v1.12.1_*          → <ver>/firecracker          (无 arch 子目录)
#   v1.14-0.2.0 / .1_* → <ver>/amd64/firecracker    (有 arch 子目录)
# 不要把 payload 目录整体当成 /fc-versions。
COPY payload/fc-envd/    /opt/e2b/payload/fc-envd/
COPY payload/fc-kernels/ /opt/e2b/payload/fc-kernels/
COPY payload/fc-versions/ /opt/e2b/payload/fc-versions/
COPY payload/fc-busybox/ /opt/e2b/payload/fc-busybox/

RUN chmod 0755 /opt/e2b/payload/orchestrator \
 && chmod 0755 /opt/e2b/payload/fc-envd/envd \
 && find /opt/e2b/payload/fc-versions -name 'firecracker*' -exec chmod 0755 {} + \
 && find /opt/e2b/payload/fc-busybox  -name 'busybox'      -exec chmod 0755 {} + \
 && find /opt/e2b/payload/fc-kernels  -name 'vmlinux.bin'  -exec chmod 0644 {} +

# 安装脚本 + 自检脚本
COPY install-artifacts.sh /opt/e2b/install-artifacts.sh
COPY verify-image.sh      /opt/e2b/verify-image.sh
RUN chmod 0755 /opt/e2b/install-artifacts.sh /opt/e2b/verify-image.sh

# 镜像内不设 ENTRYPOINT —— DaemonSet 用 command 指定:
#   initContainer: /opt/e2b/install-artifacts.sh  (装制品到宿主机)
#   main:          orchestrator-launch.sh         (来自 ConfigMap,nsenter 启动)
CMD ["/bin/bash"]
