\pset pager off
\echo '=== 1. default_limits 表存在吗、什么值 ==='
SELECT * FROM public.default_limits;

\echo ''
\echo '=== 2. 跑认证路径的那条 SQL(和 api 完全一样)==='
SELECT t.id, t.name,
    COALESCE(pl.concurrent_sandboxes, d.concurrent_sandboxes) AS auth_path_concurrent_sandboxes,
    d.concurrent_sandboxes  AS from_default_limits,
    pl.concurrent_sandboxes AS from_project_limits
FROM public.teams t
CROSS JOIN public.default_limits d
LEFT JOIN public.project_limits pl ON pl.team_id = t.id
WHERE t.id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

\echo ''
\echo '=== 3. 对照:team_limits 视图(addon 生效的那条路)==='
SELECT id, concurrent_sandboxes FROM public.team_limits
WHERE id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

\echo ''
\echo '=== 4. 两条路差在哪 —— 一眼对比 ==='
SELECT
    (SELECT COALESCE(pl.concurrent_sandboxes, d.concurrent_sandboxes)
     FROM public.teams t
     CROSS JOIN public.default_limits d
     LEFT JOIN public.project_limits pl ON pl.team_id = t.id
     WHERE t.id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974')           AS auth_path,
    (SELECT concurrent_sandboxes FROM public.team_limits
     WHERE id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974')             AS team_limits_view,
    (SELECT concurrent_instances FROM public.tiers WHERE id='base_v1') AS tiers_base_v1,
    (SELECT COALESCE(SUM(extra_concurrent_sandboxes),0) FROM public.addons
     WHERE team_id='29e4c6eb-7e6f-48f1-bd2a-d69111f2a974')          AS addon_sum;

\echo ''
\echo '=== 5. default_limits 的列(看有没有 addon 相关)==='
SELECT column_name, data_type
FROM information_schema.columns
WHERE table_schema='public' AND table_name='default_limits'
ORDER BY ordinal_position;

\echo ''
\echo '=== 6. 谁引用了 addons 表(确认 addons 到底被谁用)==='
SELECT dependent_ns.nspname AS schema, dependent_view.relname AS view_name
FROM pg_depend
JOIN pg_rewrite      ON pg_depend.objid = pg_rewrite.oid
JOIN pg_class AS dependent_view ON pg_rewrite.ev_class = dependent_view.oid
JOIN pg_class AS source_table   ON pg_depend.refobjid = source_table.oid
JOIN pg_namespace dependent_ns  ON dependent_view.relnamespace = dependent_ns.oid
JOIN pg_namespace source_ns     ON source_table.relnamespace = source_ns.oid
WHERE source_ns.nspname = 'public' AND source_table.relname = 'addons'
GROUP BY 1,2;

\echo ''
\echo '=== 7. project_limits 的列(要改这里就得知道非空约束)==='
SELECT column_name, data_type, is_nullable, column_default
FROM information_schema.columns
WHERE table_schema='public' AND table_name='project_limits'
ORDER BY ordinal_position;
