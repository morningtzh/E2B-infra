\pset pager off
\echo '=== 1. teams.tier 有没有 DEFAULT ==='
SELECT column_name, data_type, is_nullable, column_default
FROM information_schema.columns
WHERE table_schema='public' AND table_name='teams' AND column_name IN ('tier','slug','email','name','is_blocked')
ORDER BY ordinal_position;

\echo ''
\echo '=== 2. 模拟测试里那条裸 INSERT(事务内回滚,不留痕迹)==='
BEGIN;
INSERT INTO teams (id, email, name, is_blocked, slug)
VALUES (gen_random_uuid(), 'probe@e2b.dev', 'probe', false, 'probe-xyz');
\echo '  (若上面没报错,说明 tier 有默认值)'
ROLLBACK;

\echo ''
\echo '=== 3. teams 表上的触发器(上游可能靠触发器补 tier)==='
SELECT tgname, pg_get_triggerdef(oid) AS def
FROM pg_trigger
WHERE tgrelid = 'public.teams'::regclass AND NOT tgisinternal;

\echo ''
\echo '=== 4. 这个库的迁移版本 ==='
SELECT version_id, is_applied, tstamp
FROM public._migrations
ORDER BY version_id DESC LIMIT 5;

\echo ''
\echo '=== 5. 现有 teams 的 tier 值 ==='
SELECT id, name, tier, slug FROM public.teams ORDER BY name;
