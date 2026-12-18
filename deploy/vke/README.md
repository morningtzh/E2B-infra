<!-- AI-generated -->
# E2B 迁移到火山 VKE —— 文档索引

> 🤖 AI 生成(2026-11-10)
>
> 这个目录记的是把自建 E2B(Nomad + Consul)迁到火山 VKE 的全过程。
> **新来的从这里开始**,按下面的顺序看。

---

## 先看哪个

| 你的处境 | 看这个 |
|---|---|
| **接手当前环境** | [10-接手说明](10-接手说明-2026-11-11早.md) —— 现在是什么状态、怎么恢复 |
| 想知道这套东西能跑多少 | [09-压测报告](09-两台节点压测报告.md) |
| **要复跑任何测试** | [11-测试流程与脚本](11-测试流程与脚本.md) + `test-scripts/` |
| **要部署一套新的** | [manifests/README](manifests/README.md) —— 部署顺序和所有配置坑 |
| 改节点池脚本 | [manifests/node-pool/README](manifests/node-pool/README.md) |
| 调火山 OpenAPI | [06-VKE-OpenAPI-实战记录](06-VKE-OpenAPI-实战记录.md) |

---

## 文档清单

### 调研与差异(迁移前做的功课)

| 文档 | 内容 |
|---|---|
| [00-生产现状实测基线](00-生产现状实测基线.md) | 现有 Nomad 生产环境的只读探测:27 节点、规格、各服务配置 |
| [01-现有部署与开源的差异](01-现有部署与开源的差异.md) | fork 和上游的差异(A1~A11、D1~D5),**含我写错又改对的那几条** |
| [02-迁移到-k8s-要做的事](02-迁移到-k8s-要做的事.md) | 迁移清单与未知项 |

### 基础设施

| 文档 | 内容 |
|---|---|
| [04-节点池与扩缩容](04-节点池与扩缩容.md) | EBM 节点池的规划、扩缩容策略 |
| [05-集群出网-NAT网关](05-集群出网-NAT网关.md) | 节点零出网的根因(新子网没加 SNAT 规则) |
| [06-VKE-OpenAPI-实战记录](06-VKE-OpenAPI-实战记录.md) | 火山 API 的字段语义、4 个坑、时间参考 |
| [07-共享-RDS-实例的迁移冲突](07-共享-RDS-实例的迁移冲突.md) | 两个迁移冲突及规避(含我自己的误诊) |
| [08-内核升级到-6.14-与指标链路](08-内核升级到-6.14-与指标链路.md) | 为什么必须 6.14、kernel-gate 闸门、ClickHouse 三条链路 |

### 测试与交接

| 文档 | 内容 |
|---|---|
| [09-两台节点压测报告](09-两台节点压测报告.md) | 容量 800 / 吞吐 25-s-台 / E2E / 缩容流程,**可截图** |
| [10-接手说明](10-接手说明-2026-11-11早.md) | 当前状态 + 恢复步骤 + 待办 |
| [11-测试流程与脚本](11-测试流程与脚本.md) | 每个脚本怎么用、结果怎么判读 |
| [03-TODO](03-TODO.md) | 渐进明晰的待办,**含凭据与安全待办** |

---

## 目录结构

```
manifests/              k8s 清单(部署用)
  README.md             部署顺序 + 所有配置坑 ← 部署必读
  10-namespace-rbac.yaml
  20-host-setup-configmap.yaml     4 个宿主机脚本(含 kernel-gate)
  30-orchestrator-daemonset.yaml   orchestrator(合并角色)+ 内核闸门
  40-control-plane.yaml            api + client-proxy
  50-secrets.example.yaml          Secret 模板
  60-vector.yaml                   日志采集(hostNetwork)
  70/71-clickhouse*.yaml           ClickHouse + 30 条迁移
  node-pool/            节点池脚本(走 OpenAPI 下发,不由 kubectl 管)
    README.md           哪个文件是活的、8KB 预算、改脚本流程
    pre-script.min.sh           线上在用(kubelet 前)
    init-script-kernel.min.sh   线上在用(kubelet 后,含内核升级)
  orchestrator-image/   orchestrator 镜像构建上下文

test-scripts/           测试脚本 ← 用法见 11 文档
  loadgen.py            批量创建/清理/看状态
  tput.py               吞吐曲线 + 瓶颈定位
  drain.py              缩容流程(设不可用 → 排空)
  verify800.py          满载时的功能验证
  verify614.sh          全链路冒烟
  snap.sh / cpu2.sh     节点侧资源快照 / CPU 去向
  ipt-bench.sh          iptables 成本微基准
  e2e-multi.sh          上游集成测试

sql/                    改库脚本 ← 说明见 11 文档第四节
  check.sql             只读诊断
  plimits.sql           抬并发配额(api 真正读的那条路)
  diag.sql              两条限额路径的差异
  tierdef.sql           teams.tier 的 DEFAULT 与触发器
  addon.sql             ⚠️ 失效的(认证路径不读 addons),留作记录
  mig-fix.sql           手工跑迁移 20231220094836 的 67/68 条

tools/
  volc-doc-extract.py   抓 docs.volcengine.com 的正文(Quill delta 格式)
```

---

## 当前状态速览(2026-11-10 23:40)

```
集群          <VKE_CLUSTER_ID>  (cn-hongkong-b)
Sandbox 池    0 台      ← 昨晚缩掉了,EBM 计费已停
Normal 池     2 台      控制面在线(api / clickhouse / client-proxy / vector)
沙箱容量      0         起沙箱返回 503
```

**要恢复沙箱能力见 10 文档第二节**(一条 `ScaleNodePool`,约 10 分钟)。

---

## 已验证 / 未验证

**验过的:**

```
[x] 控制面全链路(认证 / DB / 服务发现 / 日志 / 指标)
[x] 核心沙箱能力(建模板 / 起沙箱 / VM 内执行 / pause+resume)
[x] 并发容量 800 个(两台),单沙箱开销实测
[x] 创建吞吐 ~25/s/台,瓶颈定位(排除 6 个候选)
[x] 内核 6.14 进节点池脚本 + kernel-gate 闸门(双向实测)
[x] 缩容流程(draining → 排空 → DeleteNodes),两次都走通
[x] 上游 E2E 接通,orchestrator 包 11/12 过
```

**没验的(按优先级):**

```
[ ] 沙箱访问外网 / VPC 隔离边界     ← 安全项,最高优先
[ ] 每节点那 40ms 串行化点在哪      ← 需要 trace 或 profiler
[ ] 完整 E2E 验收                   ← 需对齐库版本 + 测试搬进集群内
[ ] 自定义机器镜像                  ← 扩容能从 10 分钟压回 3.5 分钟
[ ] 带真实负载的排空 / 大规模 pause+resume / 长稳
```

⚠️ **凭据与安全待办见 [03-TODO](03-TODO.md) 的对应章节** —— PG 密码要轮换
(我泄露过,那个账号能连到同实例的两个生产库)、镜像仓凭据要换只读机器人账号。

---

## 读这些文档要注意的

**文档里标着"我写错了""已修正"的地方是刻意保留的。** 迁移过程中有十几处
先得出错误结论、后来被实测推翻的,原文和修正都留着 —— 因为错误的推理路径
本身有价值(比如"用 strings 查二进制 env tag"这个方法的盲区、
"查单个 team 的结果不能当整表结论")。

**worktree 的源码 ≠ 部署的制品。** 这是反复踩到的:`maxSandboxes` 源码 200
部署 400、`create-hugepage-admission` 源码有部署没有、`/nodes/{id}/sandboxes`
spec 里有部署返回 404、库比 worktree 旧 9 个迁移。**任何从源码得出的结论,
都要在部署的二进制或运行中的服务上复核。**
