<!-- AI-generated -->
# 共享 RDS 实例上跑 E2B 迁移:两个角色冲突与规避

> 🤖 AI 生成(2026-11-10)。实测记录,含两次我自己的误判。

## 背景:这个实例不是独占的

实验库 `<实验库>` 和生产库在**同一个 RDS 实例**上:

```
<实验库>       ← 实验(我们的)
<生产库A>    ← 生产
SandboxGatewayStage
<生产库B>              ← 生产
postgres
```

这件事决定了后面所有问题的形状。**PostgreSQL 里 schema 和表是库级的,role 是实例级的** ——
E2B 的迁移脚本假设"一个部署一个实例"(Supabase 下成立),于是每次碰到 role 就会和
同实例的其他部署撞车。

## 冲突一:`CREATE ROLE authenticated` 已存在

第一条阻塞。db-migrator 在版本 0 就挂:

```
Starting migrations...
Current DB version: 0
Creating auth.users table...
failed to ensure auth.users table: failed to create role:
  ERROR: role "authenticated" already exists (SQLSTATE 42710)
```

代码在 `packages/db/scripts/migrator.go`:

```go
rows, _ := sqlDB.QueryContext(ctx, `SELECT EXISTS (SELECT 1 FROM information_schema.tables
                                    WHERE table_schema='auth' AND table_name='users')`)
if !exists {
    CREATE SCHEMA IF NOT EXISTS auth;
    CREATE ROLE authenticated;        // ← 这里炸
    CREATE TABLE IF NOT EXISTS auth.users (...);
    CREATE FUNCTION auth.uid() ...
    GRANT EXECUTE ON FUNCTION auth.uid() TO postgres;
}
```

**根因:判据是库级的(`auth.users` 表),要建的却是实例级的 role。**
`authenticated` 已被同实例的 `<生产库B>` 建过;而本库的 `auth.users` 确实不存在,
所以 `exists=false`,进入这段,然后在第二句撞车。

实测当时的库状态:

```
auth.users 表        不存在   → exists=false,进入分支
auth schema          已存在   → owner=E2B-Cluster(上次跑到这步成功了)
role authenticated   已存在   → CREATE ROLE 失败
public 里 1 张表      _migrations(跟踪表)
```

### 规避

把这段会建的东西手工建好(**跳过 `CREATE ROLE`**),让下次 `exists` 为真、整段被跳过:

```sql
CREATE TABLE IF NOT EXISTS auth.users (
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  email text NOT NULL,
  PRIMARY KEY (id)
);
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid AS $func$
BEGIN RETURN gen_random_uuid(); END;
$func$ LANGUAGE plpgsql;
GRANT EXECUTE ON FUNCTION auth.uid() TO postgres;
```

效果:版本从 0 推进到 `20231124185944`,建出 8 张表。

## 冲突二:`GRANT trigger_user TO postgres` 无合法 grantor

第二条阻塞,同一个病根:

```
failed to apply migrations: partial migration error
  (version:20231220094836): ERROR: no possible grantors (SQLSTATE XX000)
```

```
E2B-Cluster     rolsuper=f,  是 pg_rds_superuser 成员但 admin=false
trigger_user    已存在(同实例别的库建的)
trigger_user 的成员:  postgres(admin=false),  e2b-maintainer(admin=true)
```

只有 `e2b-maintainer` 对 `trigger_user` 有 ADMIN OPTION,所以 `E2B-Cluster` 无权转授。

值得注意的是**上游预料到了 role 共享**,给 `CREATE USER` 套了兜底:

```sql
DO $role$
BEGIN
    CREATE USER trigger_user;
EXCEPTION WHEN duplicate_object THEN
    NULL;
END
$role$;
GRANT trigger_user TO postgres;   -- ← 但这句没有防护
```

注释原文:`-- Create user for triggers. Roles are server-wide: another database on the same server may have created it already.`
**防住了创建,没防住紧随其后的授予。**

### 我在这里误判了一次

我最初判断"这条迁移需要的权限超出 `E2B-Cluster` 范围",依据是那三条
`ALTER FUNCTION ... OWNER TO trigger_user` 也会失败。

**错了。** 我的探测方式有缺陷:每条语句放在各自的回滚事务里单独测,于是
`ALTER FUNCTION` 跑的时候,它依赖的前置语句
`GRANT CREATE, USAGE ON SCHEMA public TO trigger_user` 并不在效。
报错是 `permission denied for schema public`——**是 schema 权限,不是 role 成员身份**,
我没看清错误类型就归因了。

按真实顺序重测(一个事务里 GRANT → CREATE FUNCTION → ALTER OWNER):**全部成功**。

### 真正的阻塞只有一句,而且它是空操作

```sql
SELECT EXISTS (SELECT 1 FROM pg_auth_members m
               JOIN pg_roles r ON r.oid=m.roleid
               JOIN pg_roles u ON u.oid=m.member
               WHERE r.rolname='trigger_user' AND u.rolname='postgres');
→ t
```

**`postgres` 已经是 `trigger_user` 的成员。** 这句 GRANT 想达成的状态本来就在,
PostgreSQL 拒绝它只是因为找不到合法的 grantor。

### 规避

把这条迁移的 Up 段原样执行,只注释掉那一句,末尾补 `_migrations` 记录:

```sql
BEGIN;
  -- ...原样 67 条语句...
  -- [已剔除] GRANT trigger_user TO postgres;
  INSERT INTO public._migrations (version_id, is_applied) VALUES (20231220094836, true);
COMMIT;
```

剔除前先确认了三件事:

1. 被剔的那句是空操作(上面那个查询)
2. 其余语句在回滚事务里全部成功(68 条里保留 67 条)
3. 上次失败**没留残留** —— goose 的 `StatementBegin/End` 把整段包在事务里,
   六项检查全是 `false`,`public` 仍是 8 张表

**结果:剩下 148 条迁移一次跑完**,`db-migrator` 退出码 0,
版本到 `20261023112902`(= api 期望的 `expected_migration`)。

## 顺带确认:`extensions.gen_random_bytes` 缺失但无害

`extensions` schema 被迁移建了(`CREATE SCHEMA IF NOT EXISTS extensions`),
但 Volcengine RDS 没往里装 pgcrypto。两个触发器函数引用它:

```sql
generated_key := encode(extensions.gen_random_bytes(20), 'hex');
```

plpgsql 的函数体在 `CREATE` 时不校验,所以迁移能过,只有触发器真触发时才报错。

查下来**不构成问题**:

- 引用它的三个函数都在后续迁移里被 `DROP FUNCTION IF EXISTS` 删掉
- HEAD 状态下只剩 `public.generate_team_api_key` 引用它,而 `team_api_keys.api_key` 列
  已被后续迁移删掉(现在是 `api_key_hash`),**没有列引用这个函数,不会被触发**
- 另一处引用在 `20260823120000_drop_access_tokens.sql` 的 **`-- +goose Down`** 段,
  Up 路径不执行

## schema 漂移:别照旧版结构手工插行

148 条迁移改了不少表结构,按老文档/老迁移写 SQL 会直接报错:

```
tiers           没有 vcpu 列了。现在是 max_vcpu / max_ram_mb / max_disk_size_mb /
                api_team_rps_list / max_secrets 等 15 列
team_api_keys   没有 api_key 列了。现在是 api_key_hash + api_key_prefix +
                api_key_mask_prefix / _suffix + api_key_length
teams           slug 是 NOT NULL 无默认,但有 BEFORE INSERT 触发器
                (team_slug_trigger)自动填,插行时不用给
```

**建 api-key 别手工算 SHA-512 往表里插**,用 admin 接口:

```
POST /admin/teams/{teamID}/api-keys
  头: X-Admin-Token: <ADMIN_TOKEN>
      X-Team-ID: <teamID>        ← 列表/删除接口还需要这个头
  体: {"name":"..."}
→ 201,返回体里的 key 字段是明文(只此一次)
```

`GET /api-keys` **不吃 `X-API-KEY`**,它要 `AdminApiKeyAuth` + `AdminTeamAuth`
两个头一起(或用户级 bearer token)。我一开始只发 `X-API-KEY`,拿到 401。

## 给下一个人的建议

**这些规避是临时的。** 真正的解法是二者之一:

1. **给实验环境单开一个 RDS 实例。** 这两个冲突都源于共享实例,换实例全部消失。
   而且 `<生产库B>` 的 migrator 将来升级时,还会以别的形式再撞一次。
2. **用 `e2b-maintainer` 跑 migrator。** 它对 `trigger_user` 有 ADMIN OPTION,
   冲突二不会发生。冲突一仍会发生(`CREATE ROLE` 本身报重复),除非改代码加兜底。

另外**上游这两处值得提 issue**:`CREATE ROLE` 的兜底不完整(紧随的 GRANT 没防护),
以及 `setupAuthSchema` 的 exists 判据是库级、动作是实例级。
