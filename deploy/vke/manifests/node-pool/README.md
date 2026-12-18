<!-- AI-generated -->
# 节点池脚本

> 🤖 AI 生成(2026-11-10)
>
> 这些脚本**不由 kubectl 管**,是通过 VKE OpenAPI 写进节点池配置的。
> 改了之后只对**新扩容的节点**生效,存量节点不受影响。

## ⚠️ 两个字段在 `NodeConfig` 下,不在 `KubernetesConfig` 下

这是踩过的坑(06 文档坑 3b),放在最前面:

```
NodePool.NodeConfig.PreScript          ✅ 真实位置
NodePool.NodeConfig.InitializeScript   ✅ 真实位置

NodePool.KubernetesConfig.PreScript    ❌ 不存在。写了【返回 200 但静默忽略】
```

发到错误的块上不会报错,`Result: {}`,然后什么都没发生。
我因此白扩了一台 384 核 EBM。

## 哪个文件是活的

| 文件 | 用途 | 状态 |
|---|---|---|
| `pre-script.min.sh` | **PreScript**(kubelet 启动前) | ✅ **线上在用** |
| `init-script-kernel.min.sh` | **InitializeScript**(kubelet 之后),含内核升级 | ✅ **线上在用**(2026-11-10 起) |
| `init-script.min.sh` | 上一版 InitializeScript,无内核升级 | 已被替换,留作回退 |
| `initialize-script.sh` / `.min.sh` | 更早的版本 | 历史,勿用 |
| `user-data.sh` / `.min.sh` | 生产 Nomad 的 user-data(参考用) | 不是 VKE 的 |

核对线上实际在跑的是哪个版本(**脚本正文能从 API 读回来**):

```bash
cd <LOCAL_SECRETS_DIR>/volc
python3 volc_api.py ListNodePools 2022-05-12 \
  '{"Filter":{"ClusterIds":["<VKE_CLUSTER_ID>"]}}' \
| python3 -c '
import sys, json, base64, hashlib
d = json.load(sys.stdin)
for p in (d.get("Result") or {}).get("Items") or []:
    if p.get("Name") != "Sandbox": continue
    nc = p["NodeConfig"]
    for k in ("PreScript", "InitializeScript"):
        raw = base64.b64decode(nc[k])
        print(k, len(raw), hashlib.sha256(raw).hexdigest()[:16])
'
```

当前期望值:

```
PreScript         3113 字节  sha256 5eac0e1bc5fefab2
InitializeScript  2490 字节  sha256 0dc076e3cf5a2264
```

也可以从节点上验(`/usr/local/vke/userscripts/pre-run.sh` / `post-run.sh`),
两边 sha256 应该一致。

## 为什么是 `.min.sh`

**base64 后两个脚本合计不能超过 8KB**,超了报 `LimitExceeded.ScriptLength`。
当前用量:

```
PreScript         base64 4152
InitializeScript  base64 3320
合计              7472 / 8192      余 720
```

余量很小。`init-script-kernel.min.sh` 里为了挤进预算做了两件事:
去掉注释、去掉原计划内嵌的"重启后验证"systemd 单元(hugepages / nbd / 挂载
都是持久状态,重启后直接用 nsenter 读即可,不需要在节点上留一个单元)。

**要加东西先量体积。** 真要放不下,就改成 TOS 引导模式:
`InitializeScript` 里只放下载 + sha256 校验 + exec,真正的脚本放 TOS。
⚠️ 校验和必须钉在 `InitializeScript` 里,否则谁能写那个 TOS 对象,
谁就能 root 掉每一台新节点。

## 两个脚本的分工

关键是执行阶段(字段名和直觉相反,见 06 文档第二节):

```
PreScript —— kubelet 启动【之前】
  ✅ hugepages 预留    ← 必须在这,kubelet 只在启动那刻读一次容量
  ✅ /data1 格式化挂载(用 UUID 写 fstab,设备名跨重启会漂移)
  ✅ sysctl / udev / 写 /etc/modprobe.d(只写配置不加载)
  ❌ 创建大量块设备    ← 会把 VKE 自己的 install.sh 拖死(坑 1)
  ❌ 任何网络操作      ← 此阶段 NAT 路由可能未就绪

InitializeScript —— kubelet 启动【之后】
  ✅ modprobe nbd nbds_max=4096
  ✅ apt 装包、装内核
  ✅ 自检
```

## 内核升级那段怎么写的

`init-script-kernel.min.sh` 里的内核段有三个设计点:

**① 幂等**:`uname -r | grep -q '^6\.14'` 不匹配才动手。已经是 6.14 就跳过。

**② 先摘 DKMS**:`elkeid-driver` 在 6.14 上编译不过 → 内核包 postinst 失败
→ 半安装状态(`iF`),没有 initramfs、没更新 GRUB。必须先
`dkms remove <m> --all`(注意 `--all`:同一模块可能为多个内核各注册一份,
实测有两个版本)。

**③ 延迟重启 + 脚本正常退出**:

```bash
[ -n "$B" ] && echo "FATAL dpkg:$B" || { echo "reboot scheduled +1min"; shutdown -r +1; }
# 后面还有自检,照常跑完,exit 0
```

不直接 `reboot` 的原因:cloud-init 只跑一次,`reboot` 之后的代码永不执行,
而且脚本被重启打断可能让 VKE 记成初始化失败。排一个延迟重启再正常退出,
cloud-init 看到的是成功,重启发生在它之后 —— 重启后不需要再跑任何代码。

**fail-closed**:`dpkg -C` 非空(有半安装的包)就**不重启**,节点留在 6.8。
比带着坏内核重启安全。

## 已知代价

```
节点就绪时间   3.5 分钟 → 10 分 01 秒(实测)
               扩容提前量要按 10 分钟重算
⚠️ 94 秒窗口   节点 Ready=True 之后、重启之前,内核还是 6.8 且【完全可调度】
               这期间建的沙箱会被重启杀掉。实验环境没流量所以没踩到,生产会
```

**→ 这个窗口已经堵住了**(2026-11-10):`30-orchestrator-daemonset.yaml` 里加了
`kernel-gate` initContainer,宿主机内核不到 `KG_MIN_KERNEL`(默认 6.14)就
`exit 1`,pod 停在 `Pending`,api 的服务发现看不到这台节点,不会往上派沙箱。
重启后内核对了,闸自动放行。

⚠️ 必须是 initContainer —— api 的发现侧**不看 Ready**,readinessProbe 失败的 pod
照样会被派沙箱(已实测,见 01 文档 D3)。

所以现在这条路线是安全的:**要么内核对、要么不服务**,不存在"内核错还在服务"的
中间态。自定义镜像仍然值得做,但理由只剩扩容时间(10 分钟 vs 3.5 分钟),
不再是正确性问题。详见 08 文档第三节。

⚠️ 反过来也要注意:**内核装失败的节点会一直 `Init:Error`,不自愈也不告警**。
脚本里 `dpkg -C` 非空就不重启,节点留在 6.8,然后被闸门拦住 —— 对 E2B 来说
这台节点只是"不存在"。查:

```bash
kubectl -n e2b-experiment get pods -l app.kubernetes.io/name=orchestrator
kubectl -n e2b-experiment logs <pod> -c kernel-gate
cat /var/log/e2b-post.log   # 节点上,看内核是不是装失败了
```

## 改脚本的完整流程

```bash
# 1. 改本地文件,量体积
base64 -w0 pre-script.min.sh | wc -c
base64 -w0 init-script-kernel.min.sh | wc -c    # 两者相加 ≤ 8192
bash -n init-script-kernel.min.sh               # 语法检查

# 2. 读回当前 NodeConfig
cd <LOCAL_SECRETS_DIR>/volc
python3 volc_api.py ListNodePools 2022-05-12 \
  '{"Filter":{"ClusterIds":["<VKE_CLUSTER_ID>"]}}' > /tmp/np.json

# 3. 构造请求:NodeConfig 原样回传,剔掉 17 个 PostPaid 不可改字段,
#    只替换 InitializeScript。那 17 个字段不传【不会】被清空(已实测)
#    要剔的:Period AutoRenewPeriod AutoRenew InstanceChargeType SpotStrategy
#           InstancesDistribution PublicAccessConfig PublicAccessEnabled
#           ProjectName CpuMaxFrequency DeploymentSetGroupNumber DeploymentSetId
#           AffinityGroupConfig GpuDriverVersion NetworkTrafficMode Hostname InstanceName

# 4. 写入
python3 volc_api.py UpdateNodePoolConfig 2022-05-12 "$(cat update.json)" vke --i-know-this-writes

# 5. 【必须】回读验证 sha256 —— 写入返回 200 不代表生效
#    比对数组字段时要递归规范化,VKE 返回数组顺序不稳定,否则一堆假阳性

# 6. 要让新脚本生效:删掉旧节点 + ScaleNodePool 扩一台
#    (改配置不影响存量节点)
```

**第 5 步不能省。** 这个 API 对不存在的字段返回 200 且静默忽略,
只看 HTTP 状态码会得到"改成功了"的错觉。
