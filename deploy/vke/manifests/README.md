<!-- AI-generated -->
# VKE 实验环境 manifest

> 🤖 AI 生成(2026-11-06 起,2026-11-09 更新)。全部通过 `kubectl --dry-run=server` 校验。

## 当前状态

| 文件 | 内容 | 状态 |
|---|---|---|
| `10-namespace-rbac.yaml` | namespace + api 的 SA/Role/RoleBinding | **已 apply** |
| `20-host-setup-configmap.yaml` | 四个宿主机脚本(preflight / **kernel-gate** / host-setup / orchestrator-launch) | **已 apply** |
| `30-orchestrator-daemonset.yaml` | orchestrator DaemonSet(合并角色)+ 内核闸门 | **已部署**,2 节点 ready 0 重启 |
| `40-control-plane.yaml` | api + client-proxy + Service | **已部署**,两个都 ready |
| `50-secrets.example.yaml` | Secret 模板 | 四个 Secret 都已建好 |
| `60-vector.yaml` | Vector 日志采集(hostNetwork DaemonSet) | **已部署**,3 节点就绪 |
| `70-clickhouse.yaml` | ClickHouse 单节点 + 迁移 Job | **已部署**,30 条迁移全过 |
| `71-clickhouse-migrations.yaml` | 30 个迁移 SQL(脚本生成) | **已部署** |

## ⚠️ readinessProbe 摘不掉流 —— 只有 initContainer 能

这条是实测结清的(2026-11-10),它决定了内核闸门的形态,也会影响以后任何
"想让某台节点暂时不接沙箱"的设计。

api 的服务发现(`shared/pkg/servicediscovery/kube/pods.go`)唯一的过滤条件是:

```go
if p.Status.Phase != corev1.PodRunning { continue }
```

源码注释写明 `the Ready condition is deliberately not consulted`。
实测验证:把 orchestrator 的 readinessProbe 指到关闭的端口,pod 变成
`Running`/`Ready=False`,**api 的 `nodes_count` 一点没变**,照样往上派沙箱。

| 手段 | pod 状态 | 发现侧 |
|---|---|---|
| readinessProbe 失败 | `Running` / Ready=false | **看得到**,照样派沙箱 ❌ |
| initContainer 失败 | **`Pending`** | 看不到 ✅ |

要摘一台节点只有三条路:initContainer 挡住(回到 Pending)、删 pod、
或走 E2B 自己的 `ServiceStatusOverride(Draining)`。详见 01 文档 D3。

## 内核闸门 kernel-gate

`30-orchestrator-daemonset.yaml` 里有个 initContainer 做内核版本硬闸,
不达标就 `exit 1`,pod 停在 `Pending`,api 发现不到这台节点。

```
initContainer 顺序:preflight → kernel-gate → host-setup → install-artifacts
脚本:20-host-setup-configmap.yaml 的 kernel-gate.sh
开关:KG_MIN_KERNEL(默认 6.14,临时放行改 6.8)
```

**为什么需要它**:preflight 的内核下限是 6.8(上游原版,`local floor=6.8` 写死在
函数里、不能用环境变量抬高)。6.8 能跑沙箱所以它放行,但 6.8 上
`memory.peak` 是 0444 只读 → sandbox 指标从区间峰值退化成历史累计峰值。
要 6.14 是**我们的策略**,比上游严,所以单独一个闸,不改上游文件。

**它堵的主要场景**:节点池 InitializeScript 装内核需要重启,而它跑在 kubelet
**之后** —— 节点会先以 6.8 Ready(实测 94 秒窗口),这期间建的沙箱会被重启杀掉。
顺带也覆盖换错 ImageId、新池忘配脚本、手工降级。

**双向都验过**:本地伪造 `KG_UNAME_R` 单测 8 组版本比较(含 `6.9`/`6.2` 两个
字符串比较陷阱 —— 必须用 `sort -V`);集群上把 `KG_MIN_KERNEL` 调到 99.0,
实测 pod 变 `Init:Error`、`nodes_count` 2→1,改回后 50 秒恢复。

**⚠️ 两个代价:**

```
① fail-closed 不自愈、不告警
   内核升级失败的节点会一直 Init:Error,orchestrator 永远不起来,
   而对 E2B 来说那台只是"不存在",容量少一台,没有任何东西会告诉你。
   建议加告警:desiredNumberScheduled != numberReady 持续 > 15 分钟
   排查:kubectl -n e2b-experiment logs <pod> -c kernel-gate

② maxUnavailable=1 让故障一台一台慢慢显现
   实测把闸门配错时只有第一台被拦,第二台一直 Running ——
   滚动更新卡在那个永不 ready 的 pod 上不往下走。
   好处是配错不会打垮整个集群;坏处是别因为"还有节点在跑"就以为闸门没问题
```

脚本里还有个 `probe_mempeak`,建临时 cgroup 直接试写 `memory.peak`,
输出 `writable(-rw-r--r--)` 之类。但它**只打日志、不作为放行依据** ——
失败方向没验过(手头没 6.8 机器了),而且 root 对 0444 有 DAC 绕过,
`open` 可能成功、`write` 才失败,这个行为我没在 6.8 上实测。

## ⚠️ ClickHouse 里的表是三条独立链路喂的

配了一条不代表另外两条通。这个踩过 —— 只给 api 配了 `CLICKHOUSE_CONNECTION_STRING`
(读侧),漏了 orchestrator(写侧),结果 `sandbox_host_stats` 一直 0 行。

```
① sandbox_host_stats / sandbox_events
     orchestrator ──直连 native(9000)──> 表
     开关:orchestrator 的 CLICKHOUSE_CONNECTION_STRING        ✅ 已配

② sandbox_logs
     envd → orchestrator hyperloop → Vector → 表
     开关:LOGS_COLLECTOR_ADDRESS + Vector 的 clickhouse sink   ✅ 已配

③ sandbox_metrics_gauge / team_metrics_gauge / team_metrics_sum
     orchestrator & api ──OTLP──> OTel collector
       → metrics_gauge / metrics_sum(Null 引擎)→ 物化视图 → 表
     开关:OTEL_COLLECTOR_GRPC_ENDPOINT                        ❌ 空,三张表 0 行
```

③ 排查有个陷阱:**源表 `metrics_gauge` 是 Null 引擎**(写入即丢弃,只触发物化视图),
所以查源表永远 0 行,哪怕链路完全正常 —— 这个观察提供不了任何信息。
它和日志里那条"无害噪音"`failed to upload metrics: exporter export timeout`
是同一个根因。详见 08 文档第六节。

集群里已经建好的:

```
namespace/e2b-experiment
serviceaccount/e2b-api            + role/rolebinding(pods list 权限)
serviceaccount/e2b-orchestrator
configmap/e2b-host-setup          (3 个脚本)
secret/cr-volces                  (镜像拉取凭据,从现有集群复制)
```

节点侧也已全部就绪,见下面「节点侧」一节。

## 镜像

四个控制面镜像现有环境里就有,地址已填进 manifest,都在
`bp-dockerhub-relay-cn-hongkong`(VKE 的 `cr-volces` 凭据已覆盖这个仓库):

```
e2b/api:2026.30.hugepage
e2b/db-migrator:2026.30.hugepage
e2b/client-proxy:2026.30.hugepage
```

只有 **orchestrator 要自己打** —— 生产那个是 Nomad `raw_exec` 跑的裸二进制,没有镜像。
构建上下文和 Dockerfile 在 `orchestrator-image/`,在 `hk-dev-api` 上构建
(那台本来就登录着 HK relay,不需要搬凭据)。

**orchestrator 镜像的硬要求**(实测):

```
基础镜像必须 glibc 系    orchestrator ELF 依赖 /lib64/ld-linux-x86-64.so.2
                         和 libc.so.6,最高符号版本 GLIBC_2.34。
                         debian:12-slim 是 2.36,满足。Alpine(musl)和 scratch 起不来。
必须带 nsenter           launcher 靠它进宿主机命名空间(util-linux)
宿主机工具               iptables rsync mkfs.ext4 tune2fs e2fsck ip
apt 源                   构建机在境内时传 --build-arg APT_MIRROR=mirrors.aliyun.com,
                         deb.debian.org 实测会卡在 Packages 索引
```

**为什么 fc-* 制品要烤进镜像、再由 initContainer 装到宿主机:**
launcher 用 `nsenter -t 1 -m` 进宿主机 mount namespace 执行 orchestrator,
那个进程看到的是宿主机根文件系统,**看不到容器镜像层**。所以只 COPY 到容器里不够。
这同时替掉了上游的 `fetch-artifacts.sh` —— 生产用的 Firecracker 是 E2B 扩展
release line `v1.14-0.2.0`,公共桶里没有。

⚠️ `install-artifacts.sh` 的 `ORCH_DEST` 必须是 `/var/lib/e2b/bin/orchestrator` ——
`orchestrator-launch.sh` 是上游原版,这个路径**写死在脚本里**。装到别处 launcher 会
exec 一个不存在的文件,pod 起来就死。

## 部署顺序

```bash
export KUBECONFIG=<LOCAL_SECRETS_DIR>/E2B/E2B-Cluster-kube.conf

# 前两个已经 apply 过了,改了才需要重跑
kubectl apply -f 10-namespace-rbac.yaml
kubectl apply -f 20-host-setup-configmap.yaml

# Secret(填好之后)
kubectl apply -f 50-secrets.yaml

# 日志采集 —— 建议在 orchestrator 之前起。
# orchestrator 的 LOGS_COLLECTOR_ADDRESS 指向 localhost:30006,
# Vector 不在的话上报会 connection refused(不致命,但日志就丢了)
kubectl apply -f 60-vector.yaml

# 先起 orchestrator —— initContainer 的 preflight 会验证节点能力,
# 这一步失败就不用往下走了
kubectl apply -f 30-orchestrator-daemonset.yaml
kubectl -n e2b-experiment logs -l app.kubernetes.io/name=orchestrator \
  -c preflight --tail=50

# preflight 过了再起控制面
kubectl apply -f 40-control-plane.yaml

# 可选:要用 sandbox 日志读 / metrics 时才需要
kubectl apply -f 71-clickhouse-migrations.yaml
kubectl apply -f 70-clickhouse.yaml
kubectl -n e2b-experiment logs job/clickhouse-migrator
```

**先 orchestrator 后控制面**,因为 preflight 是整条链路里最可能失败的一步
(`/dev/kvm`、内核版本、hugepages),而且它只读、失败了也不会留下脏状态。

## 节点侧:已全部就绪

节点池配置改完后**删掉旧节点重新弹了一台验证**,所有项一次到位,没有手工补救:

```
[x] taint       e2b.dev/sandbox=true:NoSchedule   (写进节点池,新节点出生就带)
[x] label       NodeType=Sandbox
[x] hugepages   capacity = allocatable = 928604Mi(约 907GiB)
                  走【部署节点前脚本】,kubelet 启动前预留,不需手工重启
[x] nbds_max=4096
                  走【部署节点后脚本】。放前面会把节点初始化拖死 ——
                  4096 个 /sys/block/nbd* 让 VKE 的 install.sh(带 set -x)
                  输出两万多行,灌满 cloud-init 的 tee 管道,kubelet 装不上。
                  详见 06 文档坑 1
[x] /dev/kvm 存在,节点自检 16 项全过
[x] 创建到 Running 约 3.5 分钟
[x] /data1 格式化挂载 —— 由【我们自己的 PreScript】做,不是节点池镜像做的
                  pre-script.min.sh 里有完整逻辑:挑最大的空闲裸盘 → mkfs.ext4
                  → 按 UUID 写 fstab → mount。host-setup.sh 只建子目录。
                  ⚠️ 精简 PreScript 时别把这段删了,删了 /data1 就没了
                  注意 NVMe 设备名跨重启会漂移(实测 nvme0n1 ↔ nvme1n1),
                  所以 fstab 必须用 UUID —— 脚本里已经是 UUID,不受影响
[x] 内核 6.14.0-37-generic(与生产一致),已写进节点池 InitializeScript
                  新节点出生即 6.14,实测通过(2026-11-10)。
                  脚本 node-pool/init-script-kernel.min.sh
                  代价:节点就绪 3.5 分钟 → 10 分 01 秒
                  ⚠️ 遗留 94 秒窗口:节点 Ready=True 之后、重启之前内核还是 6.8
                     且完全可调度,这期间建的沙箱会被重启杀掉。
                     实验环境没流量没踩到,【生产会】。自定义镜像没这个窗口。
                  详见 08 文档第三节
```

打 taint 是安全的 —— 实测集群里四个 kube-system DaemonSet(cello / csi-ebs-node /
csi-nas-node / node-exporter)都有 catch-all toleration(`operator: Exists` 无 key),
不会被驱逐。用 `NoSchedule` 不要 `NoExecute`。

## 几个关键设计点

**orchestrator 用 nsenter 启动,不是容器进程。** 两种做法的 mount/cgroup/资源记账语义
不同,这里选 nsenter 是因为它最接近生产的 `raw_exec`。**这个选择需要实测验证**
(02 文档未知项 #9)—— 要确认 microVM 的 cgroup 归属和谁的 limit 管着它。

### ⚠️ 宿主机命名空间解析不到集群 Service DNS

这条是实测出来的,决定了 Vector 的形态。orchestrator 读的是**宿主机的** resolv.conf:

```
pod 里(ClusterFirstWithHostNet)   nameserver 10.84.0.10      ← coredns
宿主机 mount ns 里                 nameserver 100.96.0.2/.3   ← 云厂商 DNS

实测:宿主机里解析 api-internal-grpc.e2b-experiment.svc.cluster.local → 失败
      连 kubernetes.default.svc.cluster.local 也不行
```

所以**给 orchestrator 的任何地址都不能用 `*.svc.cluster.local`**。
Vector 因此必须是 hostNetwork DaemonSet + hostPort,让 orchestrator 走
`http://localhost:30006`(和生产 Nomad 的做法一致)。

控制面(api / client-proxy)是普通 pod,集群 DNS 正常,那边用 Service 名没问题。

**⚠️ 修正:缺的只是 DNS,路由是通的。** 上面这个标题容易被读成"宿主机 netns 到不了
集群网络"(我自己误解过)。实测从宿主机 netns 出发:

```
10.84.209.61:8123/9000      可连   ← Service CIDR 的 ClusterIP
192.168.129.134:8123/9000   可连   ← Pod IP
registry-1.docker.io:443    可连   ← 出网
```

所以给 orchestrator 配集群内地址有三种写法:`*.svc.cluster.local` ❌ 唯一不可行;
**ClusterIP** ⚠️ 可行但重建 Service 会变(可给 Service 写死 `clusterIP` 规避);
**hostPort** ✅ 最稳但要求对端是 DaemonSet。详见 08 文档第七节。

测连通性别在 `sh -c` 里用 `/dev/tcp` —— 那是 bash 特性,dash 不支持,
会把"语法不支持"报成"连不上"(假阴性,我被坑过)。用脚本文件 + 显式 bash,或 `nc -z`。

**三个必须对齐的配置:**

| 项 | 值 | 为什么 |
|---|---|---|
| 两个 label selector 指向同一组 pod | `e2b.dev/role=orchestrator` | 生产是合并角色,一个 label key 不能有两个值,默认值用不了 |
| `ORCHESTRATOR_PORT` | `9090` | 必须和 orchestrator 的 `GRPC_PORT` 一致。默认 5008,不设 api 会连错端口 |
| 持久卷类型两边都改 | orchestrator 的 `PERSISTENT_VOLUME_MOUNTS` + api 的默认类型 | api 默认是 `vepfs`,只改 orchestrator 不够 |

**容易配错的 env 名**(前两组来自文档/上游变更,后一组是我自己写错过的):

```
S3_USE_PATH_STYLE                      ✅ 代码读这个
AWS_S3_FORCE_PATH_STYLE                ❌ 部署文档里写的,代码不读

DOCKERHUB_REMOTE_REPOSITORY_PROVIDER   ✅ 当前上游
ARTIFACTS_REGISTRY_PROVIDER            ❌ 包已被删除

API_INTERNAL_GRPC_PORT                 ✅ 真名(默认 5009)
API_GRPC_PORT                          ❌ 不存在
OTEL_TRACING_PRINT                     ❌ 不存在,无替代
LOCAL_CLUSTER_ENDPOINT / _TOKEN /
  _SANDBOX_PROXY_DOMAIN                ❌ 三个都不存在
api 的 TEMPLATE_STORAGE_URL + AWS_*    ❌ api 不读,模板读写全在 orchestrator 侧
```

核对方法(可复用):

```bash
# 列出二进制里所有 env tag
strings -n 6 orchestrator | grep -oE 'env:"[A-Z][A-Z_0-9]*"'

# 查某个名字在不在 —— 必须【子串】搜索。
# Go 把字符串字面量连成一片存放,strings 会把相邻的粘在一起
# (LOG_LEVEL 会显示成 LOG_LEVELN),精确匹配会大量误报
python3 -c 'print(open("api","rb").read().count(b"API_GRPC_PORT"))'
```

**feature flag:** `LAUNCH_DARKLY_API_KEY` 留空 → 走离线默认值。决定模式的是 key 空不空,
**不是** `LAUNCH_DARKLY_ENABLE`(那个变量找不到读它的 Go 实现)。另外 `ENVIRONMENT`
在离线模式下还影响 NFS/template/snapshot 的默认 flag,生产用的是 `dev`,这里保持一致。

## ⚠️ 三个会让服务起不来的配置坑(都是实测撞出来的)

这三个都是"不配就 FATAL",而且**从文档和 struct tag 都看不出来**。

### ① ClickHouse 不是可选的

我原来在这份 README 和 02 文档里写"ClickHouse 可选,第一轮不需要"。**错的。**
api 有一条二选一的运行时校验:

```
FATAL  no log store configured
  error: neither LOKI_URL nor CLICKHOUSE_CONNECTION_STRING is set
```

实现在 `packages/api/internal/handlers/logstore.go`。所以**不部署 Loki 就必须配 ClickHouse**。
详见 01 文档 D4(我在这条上来回错了两次)。

### ② `VOLUME_TOKEN_ENABLED` 默认 `true`,但另外四个参数没有默认值

```
FATAL  Error parsing config
  error: VOLUME_TOKEN_ENABLED is set but the following are missing:
         VOLUME_TOKEN_ISSUER, VOLUME_TOKEN_SIGNING_METHOD,
         VOLUME_TOKEN_SIGNING_KEY, VOLUME_TOKEN_SIGNING_KEY_NAME
```

设 `false` 是上游设计的用法。**代价:** `POST /volumes` 和 `GET /volumes/:id` 返回
501 —— 持久卷后端配好了但 API 创建不了。sandbox 核心链路不受影响。详见 01 文档 A10。

### ③ api 的 Deployment 漏了 `imagePullSecrets`

表现是 initContainer 拉不到镜像、报 `invalid_token: authorization failed`。
**这不是 401** —— 因为根本没带凭据,仓库发了个匿名 token 再拒掉,**极易误判成凭据过期**。

排查这个要注意:`imagePullPolicy` 默认是 `IfNotPresent`,命中节点缓存时看不出凭据好坏。
我用 `imagePullPolicy: Always` 做 2×2 测试(两个镜像 × 两个节点)才定位到。

## ⚠️ Vector 在大核机器上会 OOMKilled

`VECTOR_THREADS` 必须设。Vector 默认 `--threads = 可用核数`,sandbox 节点 384 核就是
384 个处理线程,1Gi 限制下**启动即 exit 137**。

```
控制面节点  8 核    → 正常
EBM 节点    384 核  → OOMKilled,日志里只有一条无关的 WARN,看不出原因
```

这是个"只在大机器上出现"的故障 —— 在控制面节点测不出来。现在设的是 `VECTOR_THREADS=4`。

## ⚠️ 资源 request 不能从生产 Nomad 换算

**Nomad 的 `resources.cpu` 单位是 MHz,不是毫核。** `cpu = cpu_count * 1000` 是
1000 MHz,在 2.4GHz 的核上约 0.42 核。我差点把它当 k8s 的 `request` 直接抄过来。

现在的值按本集群实测定(orchestrator 空载 17m):

```
api           200m   (不设 cpu limit,峰值可突发)
client-proxy  100m
db-migrator   100m   ← initContainer 的 request 参与调度,给大了会抬高整个 pod 的门槛
                        有效请求 = max(单个 init 请求, 主容器请求之和)
```

**接真实流量前要按压测重定。**

### 控制面节点的 request 虚高问题

VKE 自带组件把 8 核机器的 request 占掉 96%,实际只用 1%:

```
coredns ×2        各请求 2000m,实际各用 1m / 2m
prometheus-agent    请求 2000m,实际用 27m
整个节点            请求 7610m (96%),实际用 91m (1%)
```

当前做法是扩了一台控制面节点(`DesiredReplicas` 1 → 2)。
另一条路是调小 kube-system 那几个组件的 request,但它们是托管组件
(`coredns` 由 Helm 管、`prometheus-agent` 由 `VMO11yAgent` CR 管),改了可能被 operator 还原。

## 两个原以为是前置条件、实际不是的

**① 不需要往 `clusters` 表插行。** 本地 cluster 是代码里注入的 `uuid.Nil`
(`clusters_sync.go` 的 `localClusterConfig()`),不是 DB 行。每个取 cluster 的调用点
都先判 `team.ClusterID != nil`,所以 `teams.cluster_id` **留 NULL 就是"用本地 cluster"**。
`clusters` 表是给远端 cluster 用的。DB bootstrap 真正要做的只剩生成 api-key。

**② 不需要通配符域名和证书。** client-proxy 的 `parseHost` 只读 Host 头**第一个点之前**
的 `{port}-{sandboxID}`,域名部分不校验;Host 是 IP 或 localhost 时走路由头
`E2b-Sandbox-Id` / `E2b-Sandbox-Port`。所以冒烟可以直接:

```bash
curl -H 'E2b-Sandbox-Id: <id>' -H 'E2b-Sandbox-Port: 8080' http://<节点IP>:3002/
```

`clusters.sandbox_proxy_domain` 只影响 api 回给 SDK 的 `domain` 字段,本地 cluster 本来是空。
→ 域名和证书是"给 SDK 用户好用的 URL"时才需要,不是起环境的前置条件。

## 核心能力:已验过了

上一版这里写着"Firecracker / hugepages / NBD / 快照恢复一个都没验过"。
现在全链路在 6.14 上跑通了(2026-11-10):

```
[x] 模板构建      ubuntu:22.04 → rootfs,强制重建 force=true 走完整构建 VM
                  ⚠️ 不传 force 会命中 TOS 层缓存 2 秒返回 CACHED,
                     等于什么都没验 —— 秒级完成就是全缓存命中
[x] 不需要自建基础镜像  dockerhub 官方镜像直接可用。
                  DOCKERHUB_REMOTE_REPOSITORY_PROVIDER 留空 → noop repository
                  → 直接从 tag 所在 registry 拉。宿主机 netns 能连
                  registry-1.docker.io:443
[x] 起沙箱 + VM 内执行   guest 内核 6.1.158 / 2 核 / 985MB / Ubuntu 22.04.5
[x] 快照恢复      pause 204 → resume 201 → state=running
                  (pause 会派生一个带 base_env_id 的私有快照模板)
[x] hugepages     capacity = allocatable = 928604Mi,沙箱正常分配
```

### 在 VM 里执行命令要注意 Connect 协议

`process.Process/Start` 是**服务端流式**,不是 unary:

```
unary        Content-Type: application/json
server-stream Content-Type: application/connect+json
              body 要加 5 字节信封:1 字节 flags(0) + 4 字节大端长度 + JSON
```

用 `application/json` 发会得到 **415**;信封长度写成 0 会得到
`unary request has zero messages`。

## 还没包含的

| 缺的 | 什么时候需要 |
|---|---|
| **OTel collector** | 补 `sandbox_metrics_gauge` / `team_metrics_gauge` / `team_metrics_sum` 三张表(见上面三条链路的 ③)。要带 clickhouse exporter,且必须 hostNetwork+hostPort 或填 ClusterIP |
| **自定义机器镜像** | 固化 6.14 内核。现在那台是手工升的,**重弹节点就退回 6.8**。见 08 文档 |
| Ingress + 通配符证书 | 要给 SDK 用户一个 `{port}-{id}.{domain}` 形式的 URL 时。冒烟不需要,见下面 ② |
| 官方 clickhouse-migrator | relay 里**没有**这个镜像(核对过 `:2026.30.hugepage` 和 `:main`)。现在用 `70-clickhouse.yaml` 里自带版本表的 Job 代替 |
| 扩缩容脚本 | 见 04 文档 |

## 清理

```bash
kubectl delete namespace e2b-experiment
```

namespace 删掉就全没了。节点上 host-setup 和 install-artifacts 写的文件要手工清,
或者直接重建节点(节点池脚本已经把所有配置都覆盖了,重弹一台 3.5 分钟就好)。
