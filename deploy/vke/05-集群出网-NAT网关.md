<!-- AI-generated -->
# 集群出网:NAT 网关配置

> 🤖 AI 生成(2026-11-06)
>
> 记录出网问题的定位过程、官方操作步骤、以及验证方法。

---

## ✅ 已解决(2026-11-06 18:0x)

**根因:新建的子网没加入 SNAT 规则。**

NAT 网关本身是有的,但 SNAT 规则是按子网粒度配的 —— 新建子网(EBM 节点池用的那个)不在规则里,所以那个子网的节点和 pod 都没有公网出口。加进去之后立刻通了。

### 验证结果

```
Pulling image "debian:12-slim"
Successfully pulled image in 4.876s (28255107 bytes)
→ Succeeded after ~10s
```

五个必需域全部可达:

| 域 | HTTP | 说明 |
|---|---|---|
| `registry-1.docker.io` | 404 | 根路径本来就是 404,**能连通即可** |
| `us-docker.pkg.dev` | 302 | 重定向,正常 |
| `storage.googleapis.com` | 400 | 根路径缺 bucket 参数,正常 |
| `github.com` | 200 | |
| `raw.githubusercontent.com` | 301 | |

关键是**没有一个是 TIMEOUT** —— 之前全部超时。状态码 404/400/302 都是服务端正常响应,说明 TCP + TLS 握手都成功了。

实际要下载的 artifact 也验了(HEAD 请求):

```
envd          200
vmlinux.bin   200
```

所以 `fetch-artifacts.sh` 那条链路是通的,不需要改 `BUCKET` 指向自建桶。

### 这个坑值得记

**NAT 网关存在 ≠ 所有子网都能出网。** SNAT 规则按子网粒度配的时候,每新建一个子网都要手动加进规则,否则那个子网静默失去出网能力。

表现是"同一个集群里,老节点能拉镜像、新节点不能" —— 但如果新节点上只跑 DaemonSet 而镜像都是内网 registry 的,这个问题会潜伏很久才暴露。

> 之前我判断"不是安全组,是 VPC 缺公网出口"——方向对了,但粒度说错了:不是整个 VPC 没出口,是**那个新子网没进 SNAT 规则**。

---

## 定位过程(留档)

出网不通时的现象和排除思路:

```
Pulling image "debian:12-slim"
→ Failed to pull: DeadlineExceeded
   Head "https://registry-1.docker.io/v2/..."
   dial tcp 98.94.168.235:443: i/o timeout
```

- **排除 DNS**:域名已解析出 IP(`98.94.168.235`),卡在 TCP 连接阶段
- **排除安全组**:默认出方向全放通,节点默认路由正常(`default dev eth0`)
- **排除节点本身**:火山内网 registry(VKE 系统镜像)和 `mirrors.ivolces.com` 都能通,说明内网路由正常

两个节点都一样 → 当时判断是 VPC/子网级别的出口问题。实际是子网级别。

### 影响范围(为什么这是 Step 0)

| 拉什么 | 来源 | 现状 |
|---|---|---|
| 4 个 store 镜像(postgres / redis / clickhouse / vector) | Docker Hub | ❌ |
| 6 个 E2B 服务镜像 | `us-docker.pkg.dev` | ❌ |
| 5 个宿主机二进制(orchestrator / envd / vmlinux / firecracker / busybox) | `storage.googleapis.com` | ❌ |
| VKE 系统组件镜像 | 火山内网 registry | ✅ |
| apt 装内核等 | 火山内网源 `mirrors.ivolces.com` | ✅ |

embed 的 README 明确要求:

> Outbound HTTPS to Docker Hub, `us-docker.pkg.dev`, `storage.googleapis.com`, `github.com` and `raw.githubusercontent.com`. No account and no token: every image and binary the stack pulls is public.

---

## 官方操作步骤

来源:[如何手动开启集群的公网访问?](https://docs.volcengine.com/docs/vke/how-do-i-manually-enable-internet-facing-access-for-a-cluster?lang=zh)(文档更新时间 2026.08.03)

### 背景

VKE 集群通过 VPC 中的**公网 NAT 网关**访问公网,两种情况:

- **自动创建**:建集群时开启「公网访问」,系统自动在 VPC 里建 NAT 网关并配好 SNAT 策略
- **手工创建**:建集群时没开(**我们就是这种**),集群建完后手工建 NAT 网关 + 配 SNAT 规则

### 前提条件

```
[ ] 已创建集群,且创建时未开启「公网访问」或已手工关闭    ← 我们符合
[ ] 已申请公网 IP
```

### 步骤一:创建公网 NAT 网关

1. 登录**公网 NAT 网关控制台**
2. 点「创建公网 NAT 网关」:
   - **私有网络**:选容器服务集群所在的那个 VPC
   - **公网 IP、访问规则配置**:选**手动配置**
3. 「确认订单」完成

### 步骤二:配置公网 IP

1. 网关列表里选目标网关 → 操作栏「配置公网 IP」
2. 点「绑定公网 IP」,选一个公网 IP
3. 「确定」

### 步骤三:配置 SNAT 规则

1. 网关列表里选目标网关 → 操作栏「配置 SNAT 规则」
2. 点「创建 SNAT 规则」:
   - **粒度**:选「私有网络」或「子网」。选私有网络就是整个 VPC 都能出网;选子网就只放通指定子网
   - **公网 IP**:选刚才和网关绑定的那个
3. 「确定」

> **粒度建议**:我们的 pod 和节点共用同一个 `/24` 子网,所以按「子网」粒度配就够,不需要放通整个 VPC。按子网配的话,以后新增别的子网不会自动获得出网能力 —— 这个对实验环境反而是好事。

### 官方的验证方法

容器服务控制台 → 集群 → 节点管理 → 节点 → 目标节点右侧 `...` → **ECS Terminal** → 执行 `ping` 确认能访问公网。

---

## 我这边做不了,以及为什么

**创建 NAT 网关需要火山控制台或 OpenAPI 凭据,这个我手上没有。** 本机环境实测:

```
volc / vectl / volcengine / veops   全部未安装
~/.volc / ~/.volcengine / ~/.vcloud 全部不存在
terraform / tofu                    未安装
```

我只有 `<LOCAL_SECRETS_DIR>/E2B/E2B-Cluster-kube.conf`,那是 k8s API 的权限,不是云资源的权限。所以这三步要你在控制台做。

---

## 配好之后怎么验(不用登录节点)

官方给的是 ECS Terminal + ping,但那要走控制台。用 kubectl 更快,而且测的正好是"能不能拉镜像"这件实际需要的事:

```bash
export KUBECONFIG=<LOCAL_SECRETS_DIR>/E2B/E2B-Cluster-kube.conf

kubectl delete pod egress-test --ignore-not-found
cat <<'EOF' | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: egress-test
spec:
  restartPolicy: Never
  containers:
  - name: t
    image: debian:12-slim
    command: ["/bin/true"]
EOF

# 等 60s 内变 Succeeded 就是通了
kubectl get pod egress-test -w

# 失败时看原因
kubectl describe pod egress-test | sed -n '/Events:/,$p'

kubectl delete pod egress-test
```

`Succeeded` = 镜像拉下来了 = 出网通。`ErrImagePull` + `i/o timeout` = 还是不通。

### 更完整的验证(五个域一次测完)

出网通了之后,建议把 embed 要求的五个域都验一遍。因为 NAT 通了不代表每个域都可达(香港区访问 Google 域通常没问题,但值得确认):

```bash
kubectl delete pod egress-full --ignore-not-found
cat <<'EOF' | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: egress-full
spec:
  restartPolicy: Never
  containers:
  - name: t
    image: debian:12-slim
    command:
    - /bin/bash
    - -c
    - |
      apt-get update -qq && apt-get install -y -qq curl >/dev/null 2>&1
      for h in registry-1.docker.io us-docker.pkg.dev storage.googleapis.com \
               github.com raw.githubusercontent.com; do
        code=$(curl -s -o /dev/null -m 8 -w "%{http_code}" "https://$h/" || echo TIMEOUT)
        printf '%-32s %s\n' "$h" "$code"
      done
EOF

kubectl logs -f egress-full
kubectl delete pod egress-full
```

注意这个 pod 本身要先能拉到 `debian:12-slim`,所以它只能在出网通了之后跑。

---

## 一个备选方案(如果 NAT 不方便开)

如果出于成本或合规不想开公网出口,可以把依赖搬到内网:

| 依赖 | 搬法 |
|---|---|
| 10 个容器镜像 | 同步到火山 CR,`.env` 里把镜像地址指过去 |
| 5 个宿主机二进制 | 上传到 TOS,`fetch-artifacts.sh` 的 `BUCKET` 变量指过去 |

`fetch-artifacts.sh` 第一行就留了这个口子:

```bash
BUCKET="${BUCKET:-https://storage.googleapis.com/e2b-artifact-binaries}"
```

而且它会优先读桶里的 `.sha256` sidecar 做校验,所以自建桶也能保持完整性验证。

**但第一轮实验不建议走这条路** —— 镜像同步和 artifact 上传本身是一摊活,会把"验证 KVM 能不能跑"这件事往后推。先开 NAT 把链路跑通,确认整套能用之后,再决定要不要把依赖内网化。

---

## 下一步

```
[x] 建 NAT 网关 / 绑公网 IP / 配 SNAT 规则
[x] 新子网加入 SNAT 规则           ← 这一步是之前漏掉的根因
[x] kubectl 验证镜像拉取             (4.876s 拉完 debian:12-slim)
[x] 五域完整验证                      (全部可达,无超时)
[x] artifact HEAD 验证                (envd / vmlinux.bin 都 200)
[ ] 以后每新建子网,记得加进 SNAT 规则
```

出网这块完成了。下一步转到 EBM 节点那三项(打 taint、预留 hugepages 并重启、确认内核版本),然后 `preflight.sh` 验 `/dev/kvm`。
