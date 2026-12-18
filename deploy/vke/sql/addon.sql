\pset pager off
\set ON_ERROR_STOP on

\echo '=== 写入前 ==='
SELECT id, concurrent_sandboxes FROM public.team_limits
WHERE id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

BEGIN;

INSERT INTO public.addons (
    team_id,
    name,
    description,
    extra_concurrent_sandboxes,
    added_by
) VALUES (
    '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974',
    'capacity-test-20261110',
    'Temporary: raise concurrent sandbox quota for a capacity test on the VKE experiment cluster. Only affects team smoke-test. Delete this row when the test is done.',
    19980,
    '00000000-0000-0000-0000-000000000000'
);

\echo ''
\echo '=== 事务内回读 ==='
SELECT id, team_id, name, extra_concurrent_sandboxes, valid_from, valid_to
FROM public.addons
WHERE team_id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

SELECT id, concurrent_sandboxes FROM public.team_limits
WHERE id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

COMMIT;

\echo ''
\echo '=== 提交后回读(这才算生效)==='
SELECT id, concurrent_sandboxes, max_vcpu, max_ram_mb
FROM public.team_limits
WHERE id = '29e4c6eb-7e6f-48f1-bd2a-d69111f2a974';

\echo ''
\echo '=== 确认另一个 team 没被波及 ==='
SELECT t.id, t.name, l.concurrent_sandboxes
FROM public.teams t
JOIN public.team_limits l ON l.id = t.id
ORDER BY t.name;

\echo ''
\echo '=== 确认 base_v1 没被改 ==='
SELECT id, concurrent_instances FROM public.tiers WHERE id = 'base_v1';
