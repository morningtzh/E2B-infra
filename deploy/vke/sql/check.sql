\pset pager off
\echo '=== 0. 我连的是哪个库(确认不是生产库)==='
SELECT current_database() AS db, current_user AS usr, inet_server_addr() AS host;

\echo ''
\echo '=== 1. team 存在吗、什么 tier ==='
SELECT id, name, tier, cluster_id
FROM public.teams
WHERE id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

\echo ''
\echo '=== 2. 这个库里一共几个 team(确认只有 smoke-test)==='
SELECT count(*) AS team_count FROM public.teams;

\echo ''
\echo '=== 3. added_by 的 FK 目标:系统用户在不在 ==='
SELECT id, email FROM auth.users
WHERE id = '00000000-0000-0000-0000-000000000000';

\echo '--- auth.users 一共几行 ---'
SELECT count(*) AS user_count FROM auth.users;

\echo ''
\echo '=== 4. 已有的 addons 行 ==='
SELECT id, team_id, name, extra_concurrent_sandboxes, valid_from, valid_to
FROM public.addons
WHERE team_id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

\echo ''
\echo '=== 5. project_limits 有没有行(有就会 COALESCE 压掉 addon)==='
SELECT * FROM public.project_limits
WHERE team_id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

\echo ''
\echo '=== 6. 当前生效的限额(team_limits 视图)==='
SELECT * FROM public.team_limits
WHERE id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

\echo ''
\echo '=== 7. 线上视图定义是哪一版(有没有 COALESCE pl.*)==='
SELECT pg_get_viewdef('public.team_limits'::regclass, true) AS viewdef;

\echo ''
\echo '=== 8. tiers.base_v1 当前值(只读,不改)==='
SELECT id, name, concurrent_instances, max_vcpu, max_ram_mb
FROM public.tiers WHERE id = 'base_v1';
