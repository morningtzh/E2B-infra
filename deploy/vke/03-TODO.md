<!-- AI-generated -->
# TODO:渐进明晰

> 🤖 AI 生成(2026-11-06)
>
> 按"已确定 → 待验证 → 待决策"三层组织。每轮验证完回来更新这份。

---

## 交接件位置(重要)

同事给的 1.4G 交接件原本在 `/tmp` 下,而那台机器的 `/tmp` 是 **tmpfs,重启就丢**。
已搬到持久盘并用交接方给的清单校验过(10/10 OK):

```
<HANDOFF_DIR>/
  START-HERE.md / REPORT.md / BINARIES-README.md
  binary-manifest.json / inventory.json
  runtime-binaries-and-vm-artifacts.tar.gz   ← orchestrator / envd / kernel / fc / busybox
  source-and-evidence.tar.gz
  private-production-reference.tar.gz         ← 含生产信息,别进 vault / git
  runtime/  context/
```

放 `/storage` 而不是 vault 或 git worktree,是因为里面有生产参考件。

---

## 已经确定的事实

这些不用再查了。

### 生产现状(2026-11-06 只读探测,详见 00 文档)

- **27 个 Nomad 节点**:25 沙箱 + 1 api 网关 + 1 loki。单节点 384 vCPU / 1.5TiB RAM / EPYC 9Y24
- Ubuntu 24.04 + kernel 6.14,hugepages 500000 页(≈976GiB),**平的分配,`nr_overcommit_hugepages=0`**
- orchestrator **合并角色**(`ORCHESTRATOR_SERVICES=orchestrator,template-manager`),`GRPC_PORT=9090`
- PG 是 **Supabase 托管**(API 走 6543 pgbouncer,dashboard 走 5432 直连)
- TOS **path-style=false 且正常工作** —— 不强制 path-style
- client-proxy 用 `API_INTERNAL_GRPC_ADDRESS`,**不是** `SD_` 那套(部署文档过期)
- **k8s 发现能力已在生产源码上核验可用**,两个平面都支持
- `LAUNCH_DARKLY_API_KEY` 实际为空 → 走离线默认值;决定模式的是 key 空不空,不是 `LAUNCH_DARKLY_ENABLE`
- orchestrator 是 **dirty build**(`vcs.modified=true`),那些改动还原不回来 → 第一轮用已校验的二进制
- orchestrator ELF 需要 **glibc 2.34+**,容器基础镜像必须 glibc 系(不能用 Alpine/musl 或 scratch)
- FC `v1.14-0.2.0` 是 **E2B 扩展 release line**,不能用同版本号的 upstream FC 替换后恢复生产快照

### 实验集群(2026-11-06 实测,详见 04 文档)

- **EBM 节点已加入**:`ecs.ebmg3ad.96xlarge`,384 核 / 1.48TiB,**普通节点池**(`machine-pool`),`nodeclaims` 为 0 → Karpenter 没在管 ✅
- 当时三处要处理:没打 taint、hugepages 为 0、内核 6.8 不是生产的 6.14。**前两项已通过节点池脚本解决并重弹验证**(见 Step 1),内核仍是 6.8
- VKE 里**每个节点必须属于某个池**,不是可选项;真正的选择是池类型(普通池 vs 弹性池)
- `custom.metrics` / `external.metrics` API 未装,keda / CA / prometheus-adapter 都没装 —— 自研脚本直接查 PromQL 即可,不用装 adapter
- `prometheus-agent` / `kube-state-metrics` / `node-exporter` / `metrics-server` 已装

### 环境

- VKE 集群已建好,`cn-hongkong-b`,v1.36.1-vke.7,CNI 是 cello(VPC-CNI)
- **privileged + hostNetwork + hostPID 全放行**(无 PSA,server dry-run 通过)—— 托管 k8s 跑 E2B 最大的不确定性已排除
- 网段规划不冲突:pod `192.168.129.0/24` / service `10.84.0.0/16` vs E2B 的 `10.11.0.0/16` + `10.12.0.0/16`
- MTU 1500,不需要 MSS clamp
- 现有节点是普通 ECS(`ecs.g4i.2xlarge`),**不能跑 sandbox**,但适合当控制面
- 你们的自定义镜像(Ubuntu 24.04 + 内核 6.14)满足 preflight 全部要求;火山默认 Ubuntu 22.04(5.15)和 veLinux 2(5.15/6.6)都不达标

### 代码

- 本地 worktree 落后 upstream **1118 个 commit**(2026-07-03 → 2026-11-04)
- `e2b-dev/infra` 已改名 `e2b-dev/runtime`
- 上游 `iac/` 整个删了(2026-09-10,173 文件 / -22395 行),Nomad jobspec 一个不剩 → **你们的 `iac/` 从此没有上游**
- 上游没有任何多机部署文件:27 个 `.tf` 全在 `embed/` 下且都是单机;`embed/kubernetes/statefulset.yaml` 是 `replicas: 1` + `nodeSelector` 钉死
- 但 `packages/nomad-nodepool-apm` 还在维护,README 提到 `orchestrator-ee` 这个 Nomad service job → 推测 E2B 企业版多机还在 Nomad 上,退役的是公开 OSS IaC

### 必须改的配置(详见 01 文档)

- `AWS_S3_FORCE_PATH_STYLE` → 代码只认 `S3_USE_PATH_STYLE`
- `ARTIFACTS_REGISTRY_PROVIDER` → 包已删,改 `DOCKERHUB_REMOTE_REPOSITORY_PROVIDER`
- 存储配置可以改用 URL 风格(`TEMPLATE_STORAGE_URL=s3://...?s3ForcePathStyle=true`),旧风格仍支持
- api pod 要跟着设 `ORCHESTRATOR_PORT=9090`(或统一改回 5008)

### 原先的两个阻塞项(都已解掉)

1. **节点零出网** ✅ 根因是新建子网没加入 SNAT 规则,加进去即通。**以后每新建子网都要加**
2. **EBM 节点池必须建成普通池** ✅ 已建成普通池。弹性池的 Karpenter 会按 `Underutilized/Delete` 删掉跑满 sandbox 的节点(已实测:一个只有 DaemonSet 的节点存活 11 分钟被删)

当前进度(2026-11-10):**全链路已跑通** —— 建模板 / 起沙箱 / VM 内执行命令 /
pause+resume / 日志与指标进 ClickHouse 全部实测通过,内核已手工升到与生产一致的 6.14。

剩下三件事,都不是"能不能跑"的问题了:

```
[x] 内核进节点池脚本 —— 新节点出生即 6.14,实测通过(2026-11-10)
[ ] 自定义机器镜像 —— 上生产前要做。能消掉那 94 秒"Ready 但内核错"的窗口,
      并把节点就绪时间从 10 分钟压回 3.5 分钟。
      ⚠️ 可能的捷径:生产那 23 台 EBM 用的 <PROD_IMAGE_ID>
         在【同账号同地域同可用区同规格】,节点池 NodeConfig.ImageId 本来
         就能改。要先确认那个镜像能不能给 VKE 用(需要 DescribeImages 只读授权)
[ ] 网络隔离边界 —— sandbox 访问不到 VPC 这条【没验】,是安全项,不能靠推断
[ ] 安全/凭据收尾 —— PG 密码轮换、镜像仓改只读机器人账号
      (elkeid 不用管了:查清它本来就没在跑,见 08 文档第二节)
[ ] 两台 384 核 EBM 在同时计费,功能上留一台够。建议删 119 保 159
```

---

## 下一步:按顺序做

### Step 0 — 解决出网 ✅ 已完成(2026-11-06)

根因是**新建子网没加入 SNAT 规则** —— NAT 网关本来就有,但 SNAT 按子网粒度配,
新子网不在规则里就静默没有出网。加进去后立刻通。

```
[x] 新子网加入 SNAT 规则
[x] 验证:debian:12-slim 4.876s 拉完
[x] 五域全部可达(无超时):docker.io / us-docker.pkg.dev /
    storage.googleapis.com / github.com / raw.githubusercontent.com
[x] artifact HEAD 验证:envd / vmlinux.bin 都 200
    → fetch-artifacts.sh 不需要改 BUCKET 指自建桶
```

**以后每新建子网都要加进 SNAT 规则。** 详见 05 文档。

### Step 1 — EBM 节点池 ✅ 已完成(2026-11-09 重弹验证)

节点池配置改完之后**删掉旧节点重新弹了一台**,所有项一次到位,没有手工补救动作。

```
[x] 普通节点池(machine-pool),kubectl get nodeclaims.karpenter.sh 为空
[x] label  NodeType=Sandbox
[x] taint  e2b.dev/sandbox=true:NoSchedule   (DaemonSet 已配 toleration)
[x] hugepages:capacity = allocatable = 928604Mi(约 907GiB)
      → PreScript(kubelet 启动前)预留,不需要手工重启 kubelet
[x] nbds_max=4096 —— 放 InitializeScript(kubelet 后)。
      放 PreScript 会把节点初始化拖死,见 06 文档坑 1
[x] 节点自检 16 项全过,/dev/kvm 存在
[x] 创建到 Running 约 3.5 分钟
[x] 内核 6.14.0-37-generic —— 已写进节点池 InitializeScript,新节点出生即 6.14
      实测通过(2026-11-10):扩容发起 → 内核正确可用,10 分 01 秒
      脚本 manifests/node-pool/init-script-kernel.min.sh
      为什么必须 6.14 已经查清了(不用再问同事):cgroup v2 的 memory.peak
      在 6.8 上是 0444 只读,orchestrator 读完写 0 重置的动作失败
      → cgroup_memory_peak_bytes 从"区间峰值"退化成"历史累计峰值"(只增不减)。
      6.14 上是 0644,升级后实测 111 个采样里峰值下降 26 次,语义恢复。
      ⚠️ 曾有 94 秒窗口(节点 Ready 之后、重启之前内核还是 6.8 且可调度)
         → 已用 kernel-gate initContainer 堵住,见下一条
      详见 08 文档第三节

[x] kernel-gate initContainer —— 宿主机内核不对就不让 orchestrator 起来
      脚本在 20-host-setup-configmap.yaml 的 kernel-gate.sh,开关 KG_MIN_KERNEL=6.14
      顺序:preflight → kernel-gate → host-setup → install-artifacts
      ⚠️ 必须是 initContainer:api 的发现侧【不看 Ready】,
         readinessProbe 失败的 pod 照样被派沙箱(已实测,见 01 文档 D3)。
         只有 Pending 的 pod 才摘得掉
      双向实测:KG_MIN_KERNEL=99.0 → pod Init:Error、nodes_count 2→1;
                改回 6.14 → 50 秒恢复
      ⚠️ fail-closed 不自愈不告警 —— 要加 desiredNumberScheduled != numberReady
         持续 15 分钟的告警,否则节点静默少一台没人知道
```

节点规格复核:384 核中 380 可分配;1511GiB 内存被 hugepages 划走后剩 578GiB 常规内存;
pods 上限 64(此前那台是 211,随规格/网络模式变)。

节点池的两个脚本、taint、KubeletConfig 全部走 OpenAPI 改,过程与踩坑见 06 文档。
两条要先看:**PreScript 里不能建大量块设备**;**改池子配置不会自动下发到已有节点**
(要么重弹,要么调 `UpdateNodePoolNodesConfig`)。

同时要问火山的两件事:

```
[x] EBM 节点 pods 上限 —— 这台是 64,和规格/网络模式相关
[x] DeleteNodes 会同步减"期望节点数" —— 已确认,缩容脚本只需一个 API 调用
```

### Step 2 — EBM 上跑 preflight ✅ 已完成

```
[x] /dev/kvm 存在    ← EBM 能不能跑 sandbox 的唯一硬闸
[x] /dev/nbd0 存在,nbds_max=4096
[x] glibc 2.39(下限 2.34)
[x] cgroup v2 / tun / page_size 4096 / arch x86_64
[x] iptables rsync mkfs.ext4 tune2fs e2fsck ip 全在
[x] 节点侧自检 16 项:失败数 0
```

preflight 的 10 项:arch / page_size(4096) / kernel(≥6.8) / kvm / tun / cgroup2 /
glibc(≥2.34) / nbd / tools / disk(≥20G)。这台全过。

### Step 3 — ~~embed 单机验证~~ ✅ 跳过了,四件事被多机实测直接覆盖

原计划是先在 EBM 上跑 embed 单机验掉四件事,再写 manifest。实际路径是直接上多机,
这四件事在 Step 7 的全链路冒烟里一并验掉了:

```
[x] TOS —— 能用,但【只接受 virtual-host 寻址】。path-style 返回 InvalidPathAccess
      所以 S3_USE_PATH_STYLE 要留 false(和生产一致)。
      内网 endpoint:<TOS_ENDPOINT>
[x] 火山托管 Redis —— 免密 + 白名单,连通
[x] 外网连通性 —— 宿主机 netns 能连 registry-1.docker.io:443
      另外 fc-* 制品已全部烤进镜像,不再依赖公共桶(生产用的是 E2B 扩展
      release line v1.14-0.2.0,公共桶里没有)
[x] DOCKERHUB_REMOTE_REPOSITORY_PROVIDER —— 够用,而且发现【留空更简单】:
      留空 → noop repository → 直接从 tag 所在 registry 拉,
      dockerhub 官方镜像可直接当模板基础镜像,不用自己推
```

**没走 embed 单机这一步,所以"单机能跑"这个中间结论是缺的** —— 但既然多机已经通了,
补回去没有价值。记在这里是为了说明:后面如果要排查"是编排问题还是 E2B 本身问题",
没有这个单机基线可以对照。

### Step 4 — 确认 client-proxy 版本(唯一可能要改代码的地方)

```
[ ] 看 e2b-north 分支的 packages/client-proxy/internal/cfg/model.go
[ ] 确认它吃 SD_ 那套(Consul DNS)还是 APIInternalGRPCAddress 那套
[ ] 如果是前者 → k8s 上没 Consul,要改代码或提供 DNS 源
```

### Step 5 — manifest + orchestrator 镜像 ✅ 基本完成(2026-11-09)

`manifests/` 下五个文件全部通过 `kubectl --dry-run=server`。
namespace / RBAC / ConfigMap 已 apply 到集群。

```
[x] 10-namespace-rbac.yaml          已 apply
[x] 20-host-setup-configmap.yaml    已 apply(3 个脚本;fetch-artifacts.sh 已移除)
[x] 30-orchestrator-daemonset.yaml  dry-run 通过,镜像地址已填实
[x] 40-control-plane.yaml           dry-run 通过,三个镜像地址已填实
[x] 50-secrets.example.yaml         模板,待填 PG / Redis / TOS 三组值
[ ] SANDBOX_DOMAIN 还是占位符(40-control-plane.yaml)
[ ] Vector(sandbox 日志)—— 还没写
[ ] Ingress + 通配符证书 —— 还没写
```

**镜像来源**:api / db-migrator / client-proxy / dashboard 现有环境里就有,直接用;
只有 orchestrator 要自己打(生产那个是 Nomad raw_exec 的裸二进制,没有镜像)。

**orchestrator 镜像已在 dev 网关机上构建并自检通过**(`e2b/orchestrator:2026.30-nfs`,610MB):

```
[x] FROM debian:12-slim —— glibc 2.36,过 2.34 下限
      (构建时加 ARG APT_MIRROR=mirrors.aliyun.com;deb.debian.org 从北京会卡住)
[x] 装齐 nsenter + iptables rsync e2fsprogs iproute2
[x] payload 245MB:orchestrator 二进制(sha256 d33d3262…,和交接件一致)、
      envd、2 个内核(6.1.102 / 6.1.158)、6 个 firecracker
      (含生产在用的 v1.14-0.2.0/amd64)、busybox 1.36.1
      → 排除了 debug 符号和 arm64
[x] 镜像内自检 verify-image.sh 7 节全 OK
[x] install-artifacts.sh 按 sha256 幂等,实测第二次运行 0 次写入
[ ] 推仓库 —— 待定,见「待决策」
```

**为什么制品不能只 COPY 进镜像**:启动器用 `nsenter -t 1 -m` 进宿主机 mount namespace
执行 orchestrator,那个进程看不到容器镜像层。所以 initContainer 要先把制品装到宿主机路径。
这一步同时替掉了上游 `fetch-artifacts.sh` —— 生产用的 FC 是 E2B 扩展 release line
`v1.14-0.2.0`,公共桶里没有,而旧模板可能指向 `v1.12.1_*`,所以全部烤进镜像。

DaemonSet 的 initContainer 顺序:`preflight → host-setup → install-artifacts`。

### Step 5b — 原计划的 manifest 细节

```
[ ] host-setup DaemonSet(privileged initContainer + nsenter -t 1)
    内容见 02 文档第一节,以你们文档为准 + 补上游缺的 sysctl
[ ] orchestrator DaemonSet(hostNetwork!privileged,hostPath /data1/*)
[ ] template-manager DaemonSet(ORCHESTRATOR_SERVICES=template-manager)
[ ] 控制面 Deployment(api / dashboard-api / client-proxy)
    SERVICE_DISCOVERY_PROVIDER=kubernetes + label selector
[ ] Vector(sandbox 日志不走容器 stdout,VKE 日志服务收不到)
[ ] ALB Ingress + 通配符 DNS + 通配符证书
```

### Step 6 — 数据库 bootstrap ✅ 已完成(2026-11-10)

比原计划简单(不用插 clusters 行),但多了两个共享实例的冲突要规避。

```
[x] 确认不需要往 clusters 表插行 —— 本地 cluster 是代码注入的 uuid.Nil
      实测印证:api 日志里 cluster.id = 00000000-0000-0000-0000-000000000000
[x] 确认不需要绑 teams.cluster_id —— 留 NULL 就是"用本地 cluster"
[x] 规避冲突一:CREATE ROLE authenticated 已存在(同实例 <生产库B> 建过)
      手工补 auth.users + auth.uid() + GRANT,跳过 CREATE ROLE
[x] 规避冲突二:GRANT trigger_user TO postgres 无合法 grantor
      手工跑那条迁移的 67/68 条语句,剔掉这一句(它是空操作),补 _migrations 记录
[x] 剩余 148 条迁移一次跑完,db-migrator 退出码 0
      版本 20261023112902 = api 的 expected_migration
[x] 建 team:smoke-test(id 29e4c6eb-...,cluster_id NULL,tier base_v1)
[x] 建 api-key:走 POST /admin/teams/{id}/api-keys(不是手工插哈希)
```

⚠️ 这两个规避是**临时的**,详见 **07 文档**。真正的解法是给实验环境单开 RDS 实例,
或用 `e2b-maintainer` 跑 migrator。

### Step 7 — 冒烟 ✅ 全链路跑通(2026-11-10)

**已验证的(2026-11-10):**

```
[x] 全部组件就绪
      orchestrator(DaemonSet,EBM 节点)      ready, 0 重启
      vector(DaemonSet,3 节点)               ready
      api / client-proxy(Deployment)          ready
      clickhouse(StatefulSet)                 ready
[x] k8s 服务发现实测可用 ← 02 文档里一直标"已核验未实测"的那条
      api 日志: nodes_count=1, template_managers_count=1, status=Healthy
      两个发现平面共用 label e2b.dev/role=orchestrator(合并角色成立)
[x] GET  /health      HTTP 200
[x] GET  /sandboxes   []  HTTP 200   (api-key 认证 + DB 读通)
[x] GET  /templates   []  HTTP 200
[x] POST /sandboxes   404 "template 'nonexistent-template' not found"
      → api 的模板查找路径通,错误码正确
[x] 日志链路端到端:宿主机命名空间 POST → Vector → ClickHouse sandbox_logs
      列映射正确(team_id 落成 UUID,sandbox_id/template_id/service/level 都对)
[x] ORCHESTRATOR_PORT=9090 生效,api 没去连默认的 5008
```

**核心能力也验过了(2026-11-10,内核升 6.14 后重跑一遍):**

```
[x] 建模板 —— 不需要自己推基础镜像!dockerhub 官方镜像直接可用
      DOCKERHUB_REMOTE_REPOSITORY_PROVIDER 留空 → noop repository
      → 直接从 tag 所在 registry 拉。宿主机 netns 能连 registry-1.docker.io:443
      ⚠️ 验证时必须传 "force": true —— 否则命中 TOS 层缓存,2 秒返回
         CACHED [base] FROM ubuntu:22.04,根本没起构建 VM,等于什么都没验
[x] 起 sandbox,跑命令     ← Firecracker / hugepages / NBD 都在这条路上
      guest 内核 6.1.158 / 2 核 / 985MB / Ubuntu 22.04.5
[x] pause / resume         ← 快照与 UFFD
      pause 204 → resume 201 → state=running
      (pause 会派生一个带 base_env_id 的私有快照模板)
[x] sandbox 端口转发(路由头,不需要域名/证书,见 01 文档 A9)
      实测要用 client-proxy 的 ClusterIP 或节点 IP 当 Host,
      ⚠️ 用 Service DNS 名会被 parseHost 当成 {port}-{id} 解析 →
         "Invalid sandbox port"。shouldParseHeaders 只在 Host 是
         IP / localhost / sandbox.<domain> 时才走路由头
[x] 指标与日志进 ClickHouse —— 但表分三条链路,见 08 文档第六节
```

**还没验的:**

```
[ ] sandbox 内访问外网(验 10.12.0.0/16 的 MASQUERADE)
      间接证据:模板构建的 VM 里 apt 拉到了 49.4MB,说明构建 microVM 能出网。
      但【运行中的 sandbox】没单独测过,而且 ALLOW_SANDBOX_INTERNAL_CIDRS 是空的
[ ] sandbox 内访问不到 VPC(验隔离边界)← 这条是安全相关,必须单独验
[x] 摘机器流程 —— 全程实测通过(2026-11-10,详见 09 文档八点七)
      POST /nodes/{id} {"status":"draining"} → 204,状态 ready → draining
      隔离验证:已有 30 个沙箱不被杀;新建 20 个全部落到保留节点,被排空那台接 0 个
      排空 510 秒 —— 等沙箱【自然到期】,API 不主动驱逐
        ⚠️ 所以生产摘机器的耗时 = 节点上最长寿沙箱的剩余时间,可能几小时
      DeleteNodes(Drain=true) → 26 秒从 VKE 消失,DesiredReplicas 自动 2→1
      服务连续:删完立刻在剩下那台起 20 个,20/20 成功
      ⚠️ api 的 /nodes 在删除后约 60 秒内仍会列出已删节点(status=draining)
         判断节点是否真删掉要查 VKE 的 ListNodes,不要查 api 的 /nodes
      ⚠️ 删节点前的校验要用【两条线】交叉验证:
         VKE MetadataName = k8s 节点名;VKE InstanceId = k8s providerID
         (ListNodes 的返回里【没有】IP 字段,按 IP 找会失败)
```

**说清当前的边界:** 控制面 + 核心沙箱能力(建模板 / 起沙箱 / VM 内执行 /
快照恢复)+ 并发容量(800 个)+ 缩容流程都通了。**剩下未验的只有
网络隔离边界** —— 那是安全项,不能靠推断。

~~⚠️ 这轮验证跑在手工升到 6.14 的那台上,重弹节点会退回 6.8~~
**已不成立**:内核升级进了节点池 InitializeScript,新节点出生即 6.14。
那台手工升级的机器(192.168.129.119)已在缩容测试中删掉,
现在池里只剩 192.168.129.159 —— 它是 init 脚本的产物,可复现。

⚠️ **当前 Sandbox 池只有 1 台,沙箱容量 400 个。** 要扩回两台的话,
新节点约需 10 分钟才可用(装内核 + 重启在 InitializeScript 里),不是 3.5 分钟。

## ⚠️ 凭据与安全待办(需要你操作)

这几条是实验环境搭建过程中产生的,优先级比功能项高。

### 1. PG 密码要轮换 —— 我泄露了

排查共享实例冲突时,我用 `kubectl get secret -o custom-columns=...:.data` 取字段,
那个写法会把**整个 data 字段打出来**,密码进了会话记录。

严重程度取决于这个账号的权限 —— 实测它不低:

```
E2B-Cluster  有 createrole / createdb
             是 pg_rds_superuser 成员
             能 CONNECT 到同实例的 <生产库A> 和 <生产库B>
```

**也就是说这个密码能碰到两个生产库。** 轮换后记得更新
`secret/e2b-deps` 里的连接串并重启 api / orchestrator。

教训记一下:取 Secret 的单个字段要用 `-o jsonpath='{.data.<key>}' | base64 -d`,
不要用 `custom-columns` 指向 `.data`。

### 2. 镜像仓凭据应该换成只读机器人账号

现在 `secret/cr-volces` 用的是 `<镜像仓账号>` —— **个人账号,带 push 权限**。
集群只需要 pull。建议建一个只读机器人账号替换。

### 3. AK/SK 的实际可见范围比约束宽

见 06 文档坑 4:这个 AK 能列出全账号 23 台 EBM(其中 19 台是 prod 生产的
`prod-sandbox-node`)。"只能操作这个 VKE"这个约束**在凭据层面不存在**,
只存在于我的签名器白名单里。建子用户 + IAM 策略限定到 `vke` service 和目标集群
才是真正的边界。

### 4. 共享 RDS 实例

见 07 文档。两个迁移冲突是手工规避的,正解是给实验环境单开实例,
或用 `e2b-maintainer` 跑 migrator。

---

## 待决策

### 短期可以绕的

| 事项 | 绕法 | 正解 | 什么时候必须做正解 |
|---|---|---|---|
| 火山 CR 适配 | `DOCKERHUB_REMOTE_REPOSITORY_PROVIDER=Local` | 写 `repository_volcengine.go` | 多 build 节点要共享模板镜像时 |
| Redis 密码 | 免密 + 白名单(现有做法) | 移植上游 `redis.go` | 安全要求收紧时 |
| `LOKI_URL` required | 配空值 | 对齐上游改可选 | 想彻底不部署 Loki 时 |
| 发现层缓存 | 不加 | 移植上游 `Cached` | api 请求量上来打爆 k8s API server 时 |

### ~~orchestrator 镜像推哪个仓库~~ ✅ 已解决

改用 `hk-dev-api`(150.5.145.11)构建 —— 这台**本来就登录着**
`bp-dockerhub-relay-cn-hongkong`,和另外三个 E2B 镜像同仓库,
VKE 的 `cr-volces` 拉取凭据也已覆盖。不需要搬任何凭据,manifest 地址不用改。

### 要定方向的

**`iac/` 怎么维护。** 上游删了,那 134 个 tf/hcl 从此是你们自己的代码。建议:

- 在 CLAUDE.md 或 README 里写明"上游已于 2026-09 删除此目录,我们自行维护",否则下个人 rebase 时会以为搞丢了
- 走 k8s 之后 Nomad 那部分可以归档,但别急着删 —— 现有生产还在跑

**要不要上火山 Infra Manager。** 它是托管 Terraform/OpenTofu(state + 加锁 + GitOps + 执行计划预览 + 失败回滚)。对"iac 没有上游了"这个处境是有价值的,但:

- 只管基础设施层(VPC / VKE / 节点池 / LB / 托管 store),不管 k8s manifest —— 后者还需要 Argo/Flux 或 CI 里 kubectl
- 火山的 E2B 模块要自己写(E2B 官方 TF 只有 GCP/AWS/Azure)

**fork 的维护策略。** 既然 orchestrator / envd 现在都有官方 released 二进制(`storage.googleapis.com/e2b-artifact-binaries`,实测可下:envd 10.5MB / orchestrator 132.6MB),如果 fork 的理由只是"要本地编译",那理由已经不成立。值得重新评估 fork 里到底改了哪些 package。

---

## 需要向同事确认

```
[ ] /data2 现在是闲置还是有用途?(配置里只出现 /data1)
[x] 内核为什么选 6.14 而不是 6.8 —— 不用问了,自己查清了:
    6.8 上 cgroup v2 的 memory.peak 是 0444 只读,orchestrator 重置不了,
    指标语义退化。6.14 是 0644。详见 08 文档第一节
[ ] elkeid(HIDS)怎么处置 ← 这条要问安全,不是技术选择。
    它的 DKMS 模块在 6.14 上编译不过,会让内核包 postinst 失败。
    三条路:保持 stop+disable / apt purge / 找 6.14 兼容版本,
    前两条等于 HIDS 失效,合规上能不能接受要安全那边定
[ ] 要部署的是哪个分支的代码?(决定 01 文档 A1/A3/A5 是否真是问题)
[ ] e2b-north 那个私有 Gitea 仓库和这个 fork 的关系
[ ] 现有生产的 Nomad jobspec 里 kill_timeout 设了吗?
    —— orchestrator 优雅排空需要 15s+ 才能走完"标 Draining → 传播",
       Nomad 默认 kill_timeout 是 5s,不够。client 侧 max_kill_timeout=24h
       只是上限,jobspec 不主动要就还是 5s
```

最后那条值得单独验一下,它影响现有生产:

```bash
nomad job inspect orchestrator | jq '.Job.TaskGroups[].Tasks[] | {Name, KillTimeout, KillSignal}'
```

如果 `KillTimeout` 是 `5000000000`(5s 纳秒),那么现在每次摘机器都在硬杀 sandbox,而不是优雅排空。

不过探测报告提到有 `e2b-autoscale-scalein` 脚本,逻辑是 stop-placement → drain → 等沙箱结束 → 回收。如果摘机器走的是这个脚本而不是直接停 job,那 `kill_timeout` 的影响会小很多。**两条路径哪条是实际在用的,需要确认。**

### 顺带发现的现网风险(和迁移无关,建议单独跟进)

**VEPFS 快满了。**

```
/volcano-vepfs  6.0T 总量,剩余约 42G,df 显示 100%
```

而 API 的默认持久卷类型就是 `vepfs`。满了之后新建带持久卷的沙箱会失败。

**那个 job 名字。** 承载 25 个生产沙箱节点的 job 叫 `template-manager-orchestrator-dev-test`,`ENVIRONMENT=dev`,`E2B_DEBUG=true`。名字和环境变量都像测试环境,实际是生产。建议改名,否则迟早有人按 "dev" 的心态去动它。
