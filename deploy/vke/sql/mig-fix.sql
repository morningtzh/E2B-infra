-- 20231220094836_create_triggers_and_policies 的 Up 段,手工执行版
--
-- 为什么要手工执行:这条迁移里有一句
--     GRANT trigger_user TO postgres;
-- 在共享 RDS 实例上会报 ERROR: no possible grantors (SQLSTATE XX000)。
--
-- 原因:trigger_user 是【实例级】对象,已被同实例的 <生产库B> 库建过,
-- 对它有 ADMIN OPTION 的只有 e2b-maintainer。E2B-Cluster 不是 superuser、
-- 对 trigger_user 也没有 admin option,所以无权转授。
--
-- 为什么剔掉它是安全的:实测 postgres 【已经是】 trigger_user 的成员
--     select exists(... pg_auth_members ... r.rolname='trigger_user'
--                   and u.rolname='postgres')  →  t
-- 这句想达成的状态本来就在。PostgreSQL 拒绝它只是因为找不到合法的 grantor。
--
-- 其余语句全部保留,已在回滚事务里验证可成功执行(含三条
-- ALTER FUNCTION ... OWNER TO trigger_user —— 它们依赖本文件前面那句
-- GRANT CREATE,USAGE ON SCHEMA public TO trigger_user,顺序对了就能过)。
--
-- 包在一个事务里,和 goose 的 StatementBegin/StatementEnd 语义一致。
-- 末尾插 _migrations 记录,让 db-migrator 继续跑后面的迁移。

BEGIN;

-- Add base tier
INSERT INTO public.tiers (id, name, vcpu, ram_mb, disk_mb, concurrent_instances) VALUES ('base_v1', 'Base tier', 2, 512, 512, 20);

-- Create user for triggers. Roles are server-wide: another database on the
-- same server may have created it already.
DO $role$
BEGIN
    CREATE USER trigger_user;
EXCEPTION WHEN duplicate_object THEN
    NULL;
END
$role$;
-- [已剔除,见文件头说明] GRANT trigger_user TO postgres;

GRANT CREATE, USAGE ON SCHEMA public TO trigger_user;
GRANT USAGE ON SCHEMA extensions TO trigger_user;
GRANT USAGE ON SCHEMA auth TO trigger_user;

GRANT SELECT, INSERT, TRIGGER ON public.teams TO trigger_user;
GRANT INSERT ON public.users_teams TO trigger_user;
GRANT INSERT ON public.team_api_keys TO trigger_user;
GRANT INSERT ON public.access_tokens TO trigger_user;

--
CREATE OR REPLACE FUNCTION public.generate_default_team_trigger()
    RETURNS TRIGGER
    LANGUAGE plpgsql
    AS $create_default_team$
DECLARE
    team_id                 uuid;
BEGIN
    RAISE NOTICE 'Creating default team for user %', NEW.id;
    INSERT INTO public.teams(name, is_default, tier, email) VALUES (NEW.email, true, 'base_v1', NEW.email) RETURNING id INTO team_id;
    INSERT INTO public.users_teams(user_id, team_id) VALUES (NEW.id, team_id);
    RAISE NOTICE 'Created default team for user % and team %', NEW.id, team_id;
    RETURN NEW;
END
$create_default_team$ SECURITY DEFINER SET search_path = public;

ALTER FUNCTION public.generate_default_team_trigger() OWNER TO trigger_user;

CREATE OR REPLACE TRIGGER create_default_team
    AFTER INSERT ON auth.users
    FOR EACH ROW EXECUTE FUNCTION generate_default_team_trigger();


CREATE OR REPLACE FUNCTION public.generate_teams_api_keys_trigger() RETURNS TRIGGER
    LANGUAGE plpgsql
AS $generate_teams_api_keys$
DECLARE
    key_prefix TEXT := 'e2b_';
    generated_key TEXT;
BEGIN
    -- Generate a random 20 byte string and encode it as hex, so it's 40 characters
    generated_key := encode(extensions.gen_random_bytes(20), 'hex');
    INSERT INTO public.team_api_keys (team_id, api_key)
    VALUES (NEW.id, key_prefix || generated_key);
    RETURN NEW;
END
$generate_teams_api_keys$ SECURITY DEFINER SET search_path = public;

ALTER FUNCTION public.generate_teams_api_keys_trigger() OWNER TO trigger_user;

CREATE OR REPLACE TRIGGER team_api_keys_trigger
    AFTER INSERT ON public.teams
    FOR EACH ROW EXECUTE FUNCTION generate_teams_api_keys_trigger();



CREATE OR REPLACE FUNCTION public.generate_access_token_trigger() RETURNS TRIGGER
    LANGUAGE plpgsql
    AS $generate_access_token$
DECLARE
    key_prefix TEXT := 'sk_e2b_';
    generated_key TEXT;
BEGIN
    -- Generate a random 20 byte string and encode it as hex, so it's 40 characters
    generated_key := encode(extensions.gen_random_bytes(20), 'hex');
    INSERT INTO public.access_tokens (user_id, access_token)
    VALUES (NEW.id, key_prefix || generated_key);
    RETURN NEW;
END;
$generate_access_token$ SECURITY DEFINER SET search_path = public;

ALTER FUNCTION public.generate_access_token_trigger() OWNER TO trigger_user;


CREATE OR REPLACE TRIGGER create_access_token
    AFTER INSERT ON auth.users
    FOR EACH ROW EXECUTE FUNCTION generate_access_token_trigger();

-- 记录版本,等效于 goose 成功应用这条迁移
INSERT INTO public._migrations (version_id, is_applied) VALUES (20231220094836, true);

COMMIT;
