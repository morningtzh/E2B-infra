\pset pager off
\set ON_ERROR_STOP on

\echo '=== 0. project_limits 的主键/唯一约束(决定能不能 ON CONFLICT)==='
SELECT c.conname, c.contype,
       (SELECT string_agg(a.attname, ',' ORDER BY k.ord)
        FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
        JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum) AS cols
FROM pg_constraint c
WHERE c.conrelid = 'public.project_limits'::regclass AND c.contype IN ('p','u');

\echo ''
\echo '=== 1. 写入前:认证路径读到的值 ==='
SELECT COALESCE(pl.concurrent_sandboxes, d.concurrent_sandboxes) AS auth_path_value
FROM public.teams t
CROSS JOIN public.default_limits d
LEFT JOIN public.project_limits pl ON pl.team_id = t.id
WHERE t.id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

BEGIN;

-- 从 default_limits 整行复制,只覆盖 concurrent_sandboxes。
-- 这样其余限额与"没有这行"时完全一致,不会被静默改掉。
-- max_free_disk_size_mb 在 default_limits 里不存在、在 project_limits 里可空,
-- 而认证 SQL 读的是 COALESCE(pl.max_disk_size_mb, ...) AS max_free_disk_size_mb,
-- 根本不读 pl.max_free_disk_size_mb,所以留 NULL。
INSERT INTO public.project_limits (
    team_id,
    max_length_hours,
    concurrent_sandboxes,
    concurrent_template_builds,
    max_vcpu,
    max_ram_mb,
    disk_mb,
    events_ttl_days,
    default_free_disk_size_mb,
    max_disk_size_mb,
    api_team_rps_list,
    api_team_rps_delete,
    max_secrets
)
SELECT
    '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'::uuid,
    d.max_length_hours,
    20000,                               -- ← 唯一被改的值(原 20)
    d.concurrent_template_builds,
    d.max_vcpu,
    d.max_ram_mb,
    d.disk_mb,
    d.events_ttl_days,
    d.default_free_disk_size_mb,
    d.max_disk_size_mb,
    d.api_team_rps_list,
    d.api_team_rps_delete,
    d.max_secrets
FROM public.default_limits d;

\echo ''
\echo '=== 2. 事务内:逐列和 default_limits 比对(只有并发数该不同)==='
SELECT
    'max_length_hours'           AS col, pl.max_length_hours::text           AS project_limits, d.max_length_hours::text           AS default_limits, (pl.max_length_hours           = d.max_length_hours)           AS same FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'concurrent_sandboxes',       pl.concurrent_sandboxes::text,       d.concurrent_sandboxes::text,       (pl.concurrent_sandboxes       = d.concurrent_sandboxes)       FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'concurrent_template_builds', pl.concurrent_template_builds::text, d.concurrent_template_builds::text, (pl.concurrent_template_builds = d.concurrent_template_builds) FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'max_vcpu',                   pl.max_vcpu::text,                   d.max_vcpu::text,                   (pl.max_vcpu                   = d.max_vcpu)                   FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'max_ram_mb',                 pl.max_ram_mb::text,                 d.max_ram_mb::text,                 (pl.max_ram_mb                 = d.max_ram_mb)                 FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'disk_mb',                    pl.disk_mb::text,                    d.disk_mb::text,                    (pl.disk_mb                    = d.disk_mb)                    FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'events_ttl_days',            pl.events_ttl_days::text,            d.events_ttl_days::text,            (pl.events_ttl_days            = d.events_ttl_days)            FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'default_free_disk_size_mb',  pl.default_free_disk_size_mb::text,  d.default_free_disk_size_mb::text,  (pl.default_free_disk_size_mb  = d.default_free_disk_size_mb)  FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'max_disk_size_mb',           pl.max_disk_size_mb::text,           d.max_disk_size_mb::text,           (pl.max_disk_size_mb           = d.max_disk_size_mb)           FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'api_team_rps_list',          pl.api_team_rps_list::text,          d.api_team_rps_list::text,          (pl.api_team_rps_list          = d.api_team_rps_list)          FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'api_team_rps_delete',        pl.api_team_rps_delete::text,        d.api_team_rps_delete::text,        (pl.api_team_rps_delete        = d.api_team_rps_delete)        FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974'
UNION ALL SELECT 'max_secrets',                pl.max_secrets::text,                d.max_secrets::text,                (pl.max_secrets                = d.max_secrets)                FROM public.project_limits pl CROSS JOIN public.default_limits d WHERE pl.team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

COMMIT;

\echo ''
\echo '=== 3. 提交后:认证路径读到的值(这才是 api 会看到的)==='
SELECT t.name,
       COALESCE(pl.concurrent_sandboxes, d.concurrent_sandboxes) AS auth_path_value,
       pl.concurrent_sandboxes AS from_project_limits
FROM public.teams t
CROSS JOIN public.default_limits d
LEFT JOIN public.project_limits pl ON pl.team_id = t.id
WHERE t.id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

\echo ''
\echo '=== 4. 另一个 team 没被波及(它没有 project_limits 行,仍回退 default)==='
SELECT t.name,
       COALESCE(pl.concurrent_sandboxes, d.concurrent_sandboxes) AS auth_path_value,
       (pl.team_id IS NOT NULL) AS has_project_limits_row
FROM public.teams t
CROSS JOIN public.default_limits d
LEFT JOIN public.project_limits pl ON pl.team_id = t.id
ORDER BY t.name;

\echo ''
\echo '=== 5. 确认 base_v1 和 default_limits 都没被改 ==='
SELECT 'tiers.base_v1' AS src, concurrent_instances AS val FROM public.tiers WHERE id='base_v1'
UNION ALL
SELECT 'default_limits', concurrent_sandboxes FROM public.default_limits;
