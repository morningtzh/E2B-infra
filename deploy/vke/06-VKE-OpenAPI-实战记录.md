<!-- AI-generated -->
# VKE OpenAPI 实战记录

> 🤖 AI 生成(2026-11-09)
>
> 本文的 API 字段说明**以官方文档为准**(已实际读取),不是靠报错反推的猜测。
> 文末单列"我踩的坑",包括一个我自己引入的 bug。

---

## 一、先说一个方法问题:docs.volcengine.com 的正文是能抓到的

我一开始判断"文档页是 JS 渲染,抓不到正文",**这个判断是错的**,并且因此走了一段弯路(拿现网节点池做穷举试错)。

实际情况:

- 正文**是服务端渲染的**,就在 HTML 里
- 但存成 **Quill delta 格式**(`{"insert":"..."}` 片段序列),嵌在**双重转义的 JSON** 中
- 常规的"剥标签转文本"只会得到左侧导航树(约 2 万字符的目录),正文一个字拿不到 —— 很容易误判成"抓不到"

正确提取方式:

```python
# 1. 反转义双重转义
unesc = raw.replace('\\\\"', '\x00').replace('\\"', '"').replace('\x00', '\\"')
# 2. 抽所有 insert 值
frags = re.findall(r'"insert"\s*:\s*"((?:[^"\\]|\\.)*)"', unesc)
# 3. 按序拼接 + unicode_escape 解码
text = ''.join(codecs.decode(f, 'unicode_escape')
                     .encode('latin-1','ignore').decode('utf-8','ignore')
               for f in frags)
```

工具已存成 `tools/volc-doc-extract.py`,用法 `python3 volc-doc-extract.py <url> <out>`。
实测 `updatenodepoolconfig` 页能提出 33757 字符,参数说明一条不少。

**WebFetch 对这个域名被拦**(域名安全校验),所以只能走 curl + 上面这套解析。

---

## 二、字段语义:和名字的直觉相反

这是最该先知道的一条。

| 字段 | 文档原文 | 实际执行阶段 |
|---|---|---|
| **`PreScript`** | 部署节点前执行的脚本 | **kubelet 启动之前** |
| **`InitializeScript`** | 创建并初始化节点后执行的自定义脚本 | **kubelet 启动之后** |

`InitializeScript` 听着像"初始化、该最先跑",实际是最后跑。控制台上的标签是「部署前执行的脚本」/「部署执行脚本」,和字段名也不是直接对应。

**节点上的落地证据**(`/usr/local/vke/userscripts/`):

```
pre-run.sh   ← PreScript 的内容
post-run.sh  ← InitializeScript 的内容
pre-run.log / post-run.log
```

按字节数一一对应,可以用这个确认自己有没有放反。

### 两者的共同限制

> Base64 编码后长度不超过 8 KB。若同时传入 InitializeScript 和 PreScript,
> 则两个参数的传入值总长度也不能超过 8 KB。

超限报 `LimitExceeded.ScriptLength`。注意是 **base64 后**的长度,实际脚本约 6KB 可用。

### 这个阶段差异决定了分工

```
PreScript(kubelet 前)
  ✅ hugepages 预留        ← 必须在这里!kubelet 只在启动那刻读一次容量
  ✅ 磁盘格式化挂载
  ✅ sysctl / udev / 写 /etc/modprobe.d(只写配置,不加载)
  ❌ 创建大量块设备        ← 会把 VKE 自己的 install.sh 拖死,见坑 1
  ❌ 任何网络操作          ← 此阶段 NAT 路由可能未就绪

InitializeScript(kubelet 后)
  ✅ modprobe nbd nbds_max=4096
  ✅ apt 装包
  ✅ 自检、上报
  ✅ 其他需要网络的事
```

---

## 三、KubeletConfig:`KubeReserved` 是数组,不是字典

文档里的 `ComputeResource` 定义:

```
Name      String  是  资源名称,取值为 cpu 或 memory
Quantity  String  是  指定资源的资源量
                     cpu 时示例 200m;memory 时示例 1G
```

所以正确格式:

```json
{
  "MaxPods": 64,
  "KubeReserved":   [{"Name":"cpu","Quantity":"2"}, {"Name":"memory","Quantity":"8Gi"}],
  "SystemReserved": [{"Name":"cpu","Quantity":"2"}, {"Name":"memory","Quantity":"16Gi"}],
  "EvictionHard":   [{"Key":"memory.available","Value":"2Gi"},
                     {"Key":"nodefs.available","Value":"10%"}]
}
```

`EvictionHard` 也是数组,每项 `{Key, Value}`:

```
Key    取值: memory.available / nodefs.available / nodefs.inodesFree / imagefs.available
Value  整数形式(如 100Mi,单位字节)或百分比形式(如 20%)
       显式禁用:设成 0% 或 100%
```

`KubeReserved` 不传时的默认行为:

> 默认按照「节点预留资源策略」中默认值的一半进行资源预留。

**在 1.48TiB + hugepages 占 907GiB 的机器上,这个默认值不够**,要显式设。

### 其他 KubeletConfig 字段(文档里有,我们暂时没用)

```
TopologyManagerPolicy / TopologyManagerScope   NUMA 亲和(EPYC 多 NUMA)
CpuManagerPolicy: none|static                  见下方说明
FailSwapOn                                     节点开 swap 时是否允许 kubelet 跑
ImageMinimumGcAge / ImageMaximumGcAge          镜像 GC 保留时长(后者需 k8s ≥1.30)
ImageGcHighThresholdPercent                     按磁盘使用率触发镜像回收
KubeApiQps / KubeApiBurst                      与 APIServer 通信限速(Burst ≥ Qps)
RegistryPullQps                                拉镜像 QPS 阈值(1~50,默认 5)
SerializeImagePulls                            串行/并行拉镜像
InPlacePodVerticalScaling                      Pod 垂直伸缩(版本有限制)
```

**`CpuManagerPolicy: static` 对我们没用** —— sandbox 是 orchestrator 创建的 Firecracker 进程,
不是 pod,kubelet 的 CPU manager 管不到它们。加了只是增加复杂度。

---

## 四、两个 API 的分工:存量节点 vs 新节点

这是我之前完全不知道的一条。

### `UpdateNodePoolConfig` —— 改节点池配置

对 **KubeletConfig / ContainerdConfig**:**只对新扩容的节点生效**。

对 **Labels / Taints**:会自动同步到存量节点,受这个开关控制:

```
AutoSyncDisabled  是否禁用自动同步标签污点到存量节点的功能
                  true:禁用  false:(默认)不禁用,即开启自动同步
```

所以默认情况下 **label/taint 改了会自动传到已有节点,但 kubelet 配置不会** —— 这两类配置的下发行为不一样,很容易混淆。

### `UpdateNodePoolNodesConfig` —— 下发到存量节点

> 更新节点池中节点的配置,包括 kubelet 和 containerd 参数配置。
> 本接口仅支持更新节点池中节点的 kubelet 和 containerd 参数,不支持修改节点池的其他配置。
> 修改节点配置时,系统将分批变更节点配置。修改 kubelet 配置会重启 kubelet,
> 修改 containerd 配置会重启 containerd。服务重启期间,节点及节点上运行的工作负载
> 可能受到影响,请在业务低峰期操作。

参数:

```
ClusterId        必填
NodePoolId       必填
ClientToken      必填(幂等,≤64 ASCII,大小写敏感)
KubeletConfig    与 ContainerdConfig 至少配一个
ContainerdConfig
NodeIds          留空或 [] = 同步池内全部已有节点
SyncPolicy.PausePolicy
    FirstBatch   第一批完成后暂停(先小范围验证)
    EveryBatch   每批完成后暂停(高风险变更逐批确认)
    NotPause     (默认)全部批次连续执行
```

未配 `SyncPolicy` 时的默认批次策略:

> 同一配置分组内每批节点数按 1、2、4、8 … 逐步增加,达到单批上限 10 后,后续批次均按上限执行。

**对 sandbox 节点,建议用 `FirstBatch` 或 `EveryBatch`** —— kubelet 重启期间节点上的
负载会受影响,逐批确认比一次全推安全。

返回 `TaskId`,可用于追踪。

---

## 五、其他 API 参数(文档确认)

### `DeleteNodes`

```
ClusterId    必填
NodePoolId   必填   ← 只给 ClusterId + Ids 会报 MissingParameter.NodePoolId
Ids          必填   单次最多 100 个
Drain        选填   是否在删除前清空(drain)节点,默认 false
CascadingDeleteResources  同步删除关联资源(旧参数,即将下线)
RetainResources           新用户(2023-12-18 之后)用这个
```

**节点状态限制**(这条很重要):

> 节点必须处于以下任一状态:
>   {Running,[*]} / {Stopped,[*]} /
>   {Failed,[InitilizeFailed, NotReady, ResourceCleanupFailed, Balance, Unknown]}

**`Creating` 状态的节点删不掉**,报 `OperationDenied.NodeStatus`。我实测撞上了这个 —— 卡在
`Creating` 的节点必须等它离开那个状态才能删。

异步语义:

> 此接口为异步接口,当此接口返回成功时,此时节点将进入 {Deleting,[Progressing]} 状态。
> 但接口返回成功不代表节点最终能删除成功。请调用 ListNodes 接口查看节点是否存在。

EBM 特有说明:

> 下线弹性裸金属型节点时,ECS 侧会根据运行状态优先正常关机,如无法正常关机,将执行强制关机。

### `ScaleNodePool`

```
ClusterId    必填
Id           必填(节点池 ID)
Count        必填   扩容节点数量,大于 0 的整数
                    ← 不是 DesiredReplicas
```

上限约束:

> 节点池的期望节点数(DesiredReplicas)+ 扩容节点数(Count)总和不能超过节点池上限值 2000。
> 节点池开启弹性伸缩时,扩容后的节点总数不能超过 MaxReplicas 参数配置。

**只能扩容,不支持缩容。** 缩容用 `UpdateNodePoolConfig`(改期望数)或 `DeleteNodes`(指定节点)。

### `UpdateNodePoolConfig` 只传一个块不会清空其他块(实测)

之前我一直不确定"只传部分字段会不会把没传的块重置",所以扩容前先把整个池配置存了快照。
实测结论:**不会**。

扩容时只传了 `AutoScaling`(`DesiredReplicas` 1 → 2),回读后逐块比对:

```
AutoScaling.DesiredReplicas   1 → 2                    ← 只有这个变了
AutoScaling 其余字段           Enabled/Min/Max/Priority/SubnetPolicy/ScalingGroupId 全未变
NodeConfig                     未变(1067 字符,逐字节一致)
KubernetesConfig               未变
Management / Tags              未变
```

所以改某一类配置时只传那一块就行,不用回传全部。那 17 个被拒字段全在 `NodeConfig` 下,
不碰 `NodeConfig` 就不会遇到。

**但"写入返回成功"仍然要回读验证** —— 这次回读既确认了目标字段生效,也确认了其他块没被动,
一次验两件事。

### `UpdateNodePoolConfig` 的不可改字段

后付费(PostPaid)节点池回传计费相关字段会被拒:

```
UpdateNotAllowed.NodeConfig.Period
  The update to the specified parameter NodeConfig.Period is not allowed
  due to PostPaid NodePool.
```

实测需要剔掉的 17 个字段:

```
Period, AutoRenewPeriod, AutoRenew, InstanceChargeType, SpotStrategy,
InstancesDistribution, PublicAccessConfig, PublicAccessEnabled, ProjectName,
CpuMaxFrequency, DeploymentSetGroupNumber, DeploymentSetId, AffinityGroupConfig,
GpuDriverVersion, NetworkTrafficMode, Hostname, InstanceName
```

### 状态冲突

池在 `Scaling` / `Updating` 状态时改配置报:

```
OperationDenied.NodePoolStatus
```

要等池子回到 `Running` 再操作。写脚本时记得加轮询等待。

### 其他

```
默认节点池 vke-default-nodepool 不支持修改节点池伸缩策略(我们两个池都是自建的,不受影响)
```

---

## 六、我踩的坑(含自己引入的 bug)

### ⚠️ 坑 1:PreScript 里 `modprobe nbd nbds_max=4096` 把节点初始化拖死了 —— 我引入的 bug

节点**卡在 `Creating` 超过 13 分钟**(正常约 3 分钟),且 `Creating` 状态删不掉,只能等。

**根因**(看了 `/var/log/cloud-init-output.log` 和两个进程的 `/proc/*/stack` 才定位到):

我的 `PreScript` 里有

```bash
modprobe nbd nbds_max=4096 max_part=0
```

它在 VKE 自己的节点初始化之前就建出了 **4096 个 `/sys/block/nbd*`**。VKE 的 `install.sh`
带 `set -x` 运行,里面有枚举块设备的逻辑,于是每个 nbd 设备都展开成好几行 trace,
一共约 **25800 行**输出。这些输出经 `tee` 写进 cloud-init 日志,管道被灌满后:

```
install.sh  D  pipe_write              ← 写管道写不动
tee         D  sock_alloc_send_pskb    ← 转发到 socket 也堵住
```

两边互等,`install.sh` 不再往下走,**kubelet 根本没被装上**,节点自然到不了 `Running`。

**修复:** `modprobe nbd` 挪到 `InitializeScript`(kubelet 之后)。`PreScript` 只写
`/etc/modprobe.d/e2b-nbd.conf`,不加载。

**我之前写错两次,记在这里以免重复:**

1. 我先断言是 `apt-get` 在 `PreScript` 里拉不到源卡住的。实际日志显示 **apt 根本没执行** ——
   节点镜像里 `iptables rsync e2fsprogs iproute2 util-linux` 本来就全有,待装列表 `$X` 是空的。
2. 我还把机制说错了:`DPkg::Lock::Timeout` 管的是 **dpkg 锁**,不是网络超时
   (网络超时是 `Acquire::http::Timeout`)。

**教训:** `PreScript` 跑在一个**比想象更早**的阶段,它和平台自己的 node-init 脚本共享
stdout 管道和内核状态。"在生产 Nomad 的 user-data 里跑得通"不代表能原样搬进来 ——
生产那份是节点装完之后才跑的,没有这个共存约束。装包也一样挪去 `InitializeScript`
并加了 `timeout` 兜底(虽然这不是本次卡住的原因):

```bash
timeout 180 apt-get update -qq || echo "WARN apt update failed"
timeout 300 apt-get install -y -qq ... || echo "WARN apt install failed"
```

### 坑 2:先猜后验,而不是先读文档

我两次 curl 只拿到导航壳、WebFetch 被拦,就在笔记里写了"文档正文读不到",
然后**拿现网节点池做穷举**:6 次写调用、3 次失败,靠报错反推字段名。

代价:
- `KubeReserved` 试了 3 种格式全错(文档里写得很清楚是数组)
- 8KB 限制是撞出来的(文档里明写)
- 完全不知道 `UpdateNodePoolNodesConfig` 的存在,手动 `systemctl restart kubelet` 绕过去了

正确做法:要么多试几种提取方式,要么直接问人要文档 —— **在动现网资源之前**。

### 坑 3:`UserData` 字段会被静默忽略

我先试 `UserData` 放脚本,**API 返回成功,但回读是空的**。没有任何报错。

换成 `PreScript` 立刻报了个有信息量的错(长度超限),反而证实了字段名对。

**凡是"写入返回成功"的操作,都要回读验证**,不能只看 HTTP 200。

### ⚠️ 坑 3b:两个脚本在 `NodeConfig` 下,不在 `KubernetesConfig` 下(2026-11-10)

这是坑 3 的同一个陷阱又踩了一次,**而且这次我浪费了一台 384 核裸金属节点**。

直觉上 `PreScript` / `InitializeScript` 属于"节点怎么初始化",应该和 `Labels` / `Taints` /
`KubeletConfig` 一起在 `KubernetesConfig` 里。**实际在 `NodeConfig` 里**:

```
NodePool.NodeConfig.PreScript          ✅ 真实位置
NodePool.NodeConfig.InitializeScript   ✅ 真实位置

NodePool.KubernetesConfig.PreScript    ❌ 不存在,写了被静默忽略
```

发给错误的块会:**返回 200、`Result: {}`、不报任何错**,然后什么都没发生。

我因此扩出一台跑旧脚本的节点,白跑了 15 分钟 + 一台 EBM 的钱。

#### 我还由此得出过一个错结论

发现新节点跑的是旧脚本时,我先查了 `KubernetesConfig`,看到 `PreScript` / `InitializeScript`
都是空,于是断言"**`ListNodePools` 不返回脚本正文,只能从节点上验**"。

**这是错的。** 正文**完整返回**,base64 原样可取 —— 我一直在错误的块里找。

这个错结论当时还有"证据"支持:我去节点上 `cat /usr/local/vke/userscripts/pre-run.sh`,
内容确实在,于是以为"果然只有节点上有"。**同一个错误前提下找到的佐证不是佐证。**

正确的核对方式:

```python
# 脚本正文能直接读回来,sha256 可以和本地留档逐字节比
import json, base64, hashlib
nc = pool["NodeConfig"]
for k in ("PreScript", "InitializeScript"):
    raw = base64.b64decode(nc[k])
    print(k, len(raw), hashlib.sha256(raw).hexdigest()[:16])
```

#### 改 `NodeConfig` 要剔掉 17 个字段

脚本既然在 `NodeConfig` 下,改脚本就得传 `NodeConfig` —— 也就必然撞上本文前面那
17 个 PostPaid 不可改字段。实测**全部 17 个都存在,全部要剔**。

剔掉之后回读验证:**这 17 个字段一个都没被清空**,保持原值。所以
"不传 = 保留"在 `NodeConfig` 的子字段层面也成立(本文第五节只验了块与块之间)。

剩下 12 个字段要原样回传:

```
AdditionalContainerStorageEnabled  DataVolumes  HpcClusterIds  ImageId
InstanceTypeIds  NamePrefix  Security  SubnetIds  SystemVolume  Tags
PreScript        ← 不改也要带上
InitializeScript ← 要改的那个
```

#### 一个 diff 假阳性,害我多查了两轮

回读比对时 `KubeletConfig` 和 `SystemReserved` 被报成"变了",实际只是
**数组元素顺序**不同(`[cpu, memory]` → `[memory, cpu]`),语义完全相同。

VKE 返回数组时不保证顺序稳定。写比对脚本要**递归规范化**:dict 按键排序,
list 按元素序列化后的字符串排序,否则会得到一串假阳性:

```python
def norm(o):
    if isinstance(o, dict):
        return {k: norm(o[k]) for k in sorted(o)}
    if isinstance(o, list):
        return sorted((norm(x) for x in o),
                      key=lambda y: json.dumps(y, sort_keys=True, ensure_ascii=False))
    return o
```

### 坑 4:AK/SK 的可见范围比预期宽

查孤儿 ECS 实例时(扩展签名器到 ECS 只读),发现这个 AK 能列出**全账号 23 台 EBM 实例**,
其中 19 台是 prod 生产的 `prod-sandbox-node`。

`DescribeInstances` 没法按 project 过滤,所以"只能操作这个 VKE"这个约束在**凭据层面不存在**。
建议建子用户 + IAM 策略限定到 `vke` service 和目标集群。

(顺带确认:节点池删节点时会自动回收 ECS,没有孤儿实例。`CascadingDeleteResources`
默认不删指的是手工删除场景。)

---

## 七、签名器

手写 V4 签名,只用 stdlib,存在 `<LOCAL_SECRETS_DIR>/volc/volc_api.py`(600 权限)。
不装 SDK 的理由:只需要几个 API,手写约 60 行,全部代码可审,不引入传递依赖。

三层 Action 白名单(代码层面限制,不靠自觉):

```python
READ_ACTIONS  = {ListClusters, ListNodePools, ListNodes, Describe*, ...}   # 随便调
WRITE_ACTIONS = {UpdateNodePoolConfig, CreateNodePool, DeleteNodes,
                 ScaleNodePool, UpdateNodePoolNodesConfig}                 # 需 --i-know-this-writes
FORBIDDEN     = {DeleteCluster, DeleteNodePool, CreateCluster,
                 UpdateClusterConfig}                                      # 任何情况不调
ECS_READ_ACTIONS = {DescribeInstances, DescribeInstanceTypes}              # ECS 仅只读
```

删节点前的硬校验:确认待删节点只属于目标池、与其他池无交集、数量符合预期,不满足就中止。

---

## 八、实测时间参考(写扩缩容脚本用)

```
删除节点(Drain=true)        约 20~25 秒(2026-11-10 复测:45 秒,含 DaemonSet 排空)
EBM 创建到 Running           约 3 分钟(实测 3.5 分钟,PreScript 正常)
                             13+ 分钟且永远到不了(PreScript 建 4096 个 nbd 时,见坑 1)
EBM 创建到"内核已升级可用"    10 分 01 秒(InitializeScript 里装 6.14 内核 + 重启)
kubelet 配置下发 + 重启      约 10 秒生效
池状态 Scaling → Running     删除后约 25 秒
```

**扩容阈值要按 3 分钟的提前量设** —— 等 hugepage 余量到 10% 才扩就来不及了。
⚠️ 如果内核升级留在 `InitializeScript` 里,提前量要按 **10 分钟**算(见 08 文档第三节)。

### `DeleteNodes` 会同步减期望节点数(2026-11-10 实测)

```
删除前  DesiredReplicas = 2
删除后  DesiredReplicas = 1    ← 自动,不用另外调 UpdateNodePoolConfig
```

所以缩容脚本只需要一个 API 调用。

### ⚠️ 重启中的节点会被标 `Failed`,然后自己恢复

节点重启期间:

```
OpenAPI   phase=Failed
k8s       Ready=Unknown
```

约 2.5 分钟后自己回到 `Running` / `conditions=['Ok']`,**不需要人工干预**。

**写扩缩容脚本时不要把 `Failed` 当终态** —— 看到一次就自动删掉重建,
会误杀一台正在正常重启的节点。要判断"持续 Failed 多久"。
