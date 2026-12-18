# Firecracker 只读层共享实验

在同一台宿主机上，普通块设备可以复用镜像文件的宿主页缓存，每个客机仍会把读到的内容存进自己的页缓存。这里把同一个 EROFS 文件作为只读 virtio-pmem 设备交给多台虚拟机，客机经 DAX 直接读取映射，OverlayFS 把写入留在各自的 ext4 可写盘。实验用普通文件就能实现共享，无需物理持久内存。

这条分支保留研究原型和验证工具。现有构建流程仍依赖预置层，离线封存器与模板管理器之间没有自动交接。

## 从哪里读代码

- [节点层存储](../../packages/orchestrator/pkg/layerstore)按作用域、摘要和对齐后的长度定位文件。同一节点上的多个进程需要映射同一个文件对象，复制成内容相同的两份文件会产生两套缓存。
- [模板清单](../../packages/orchestrator/pkg/template/server/pmem_static_layers.go)读取静态文件，按模板 ID 选择层。[元数据](../../packages/orchestrator/pkg/template/metadata/pmem_layout.go)携带层、内核对应的 initramfs 和可写盘布局。[编排器](../../packages/orchestrator/pkg/sandbox/pmem.go)在启动和恢复时检查并持有层文件，等待 Firecracker 退出后再释放。
- [客机启动](../../firecracker/fc-initramfs/README.md)按超级块 UUID 识别各层，检查挂载参数和文件 DAX 属性，再组装根文件系统。[冻结逻辑](../../packages/envd/internal/api/fsfreeze_target_linux.go)核对可写盘身份，冻结 ext4，并通过原描述符解冻。冻结时拒绝在线升级。
- [离线封存](../../packages/orchestrator/cmd/e2b-seal-lab)在独立虚拟机里处理一致的磁盘副本。[客机工具](../../packages/orchestrator/cmd/e2b-seal)处理权限、白化文件、目录替换、硬链接和根目录元数据。客机完成刷盘后才发成功消息。宿主机等虚拟机退出，核验结果、长度、超级块和摘要，再导入节点静态存储。

## 数据与口径

八台虚拟机在同一宿主机上回放相同的文件页清单。每台配置 2 vCPU 和 4 GiB RAM。两组都使用同一工作负载对应的 EROFS 文件，仅切换块设备与 pmem/DAX。统计各 Firecracker 进程 PSS 扣除只读层映射 PSS 后的合计，再加一次层文件的驻留量。用显式大页时需另行核对 hugetlb 记账。

| 页集 | virtio-blk | virtio-pmem + DAX | 减少 |
|---|---:|---:|---:|
| Requests | 4,312.69 MiB | 2,357.84 MiB | 45.33% |
| Django | 4,635.30 MiB | 2,416.48 MiB | 47.87% |

数字来自历史回放结果表。页集取自两次任务结束时仍驻留的文件页，可能包含预读。回放没有运行完整 Agent，也没有测整机容量或生产成本。另一组冷缓存对照显示，从单台增加到八台时，八组中层文件驻留量的最大绝对差为 216 KiB。映射仍有页描述符开销，重叠度低时可能得不偿失。

另有两项独立的 ext4 调优。实验分支对新构建模板将根盘预读改为 16 KiB。对照 128 KiB，执行 Python 负载后，宿主机私有内存中位数少 16 MiB，顺序读 1.83 GB 的耗时中位数从 1.368 秒增至 1.497 秒。每组只有三台。所有样本中的 pytest 均为 29 项通过、1 项失败，只能比较相同任务片段。SWIOTLB 优化默认关闭，4 GiB 客机只在冷启动测得 64 MiB 的收益，恢复并执行负载后未见节省。这些差值不能与页集回放收益相加。

## 验证与限制

历史测试分别覆盖手工快照与 UFFD 恢复、编排器接入 ext4 根、实验驱动器启动 OverlayFS 根和可写盘冻结。跨机恢复要求目标节点可从快照记录的路径重新打开对应层。模板分发、自动封存、数据库登记、跨节点回收及恢复后生成冷启动盘的完整流程均未完成。

在 packages/orchestrator 目录可以分包运行普通测试。真实挂载和虚拟机测试只在独立 Linux 裸金属环境运行。

```sh
go test -p 1 -parallel 1 ./cmd/e2b-seal ./cmd/e2b-seal-lab ./pkg/layerstore
go vet -p 1 ./cmd/e2b-seal ./cmd/e2b-seal-lab ./pkg/layerstore
```

[内核构建说明](../../firecracker/fc-kernels/README.md)列出实验配置。[启动与封存说明](../../firecracker/fc-initramfs/README.md)包含三轮 KVM 封存和启动的步骤。带 seal_guest 与 seal_kvm 标签的测试只做了编译检查。NFSv3 挂载的实测使用早期单独编译的内核，当前仓库配方仍待实机验证。

快照实验的 [UFFD 辅助程序](../../packages/orchestrator/cmd/v1-uffd-serve)按当前接口整理。在 Linux 上使用 cgo 和 `go build -tags pmem_lab ./cmd/v1-uffd-serve` 构建。用 `-mem` 指定快照内存文件、`-sock` 指定私有目录内的 Unix 套接字、`-bs` 指定 4096 或 2097152。辅助程序服务一次恢复。历史测量用的是早期版本。

即使不使用只读层，卷挂载也会拒绝保留目录 /run/e2b-root、其父目录和解析到这些位置的路径。预读策略也会作用于普通 ext4 模板。将此分支用于其他环境前应单独评估这两处行为变化。
