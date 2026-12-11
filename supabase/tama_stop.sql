-- ちかく全体を一時的に止める・再開するスイッチ（2026-12-11 あおの依頼「サービス停止中みたいに止めたい」）
--
-- 使い方（このファイルを SQL Editor で1回実行したあと）：
--   止める　　　　　：select public.tama_stop();
--   お知らせを足す　：select public.tama_stop('1月10日ごろに再開する予定です。');
--   再開する　　　　：select public.tama_start();
--   いまの状態　　　：select stopped, since, message, paused_jobs from public.tama_service;
-- このファイルを実行しただけでは止まらない。
--
-- 止めている間にすること：
--   1. アプリと Web からの読み書きを、入口（PostgREST の db_pre_request）で全部断る。もう配ったアプリ（1.0）にも効く
--      通すもの：停止中かの確認・閉じている間の位置の受け取り（受け取って捨てる）・閉じている間のすれ違いをやめる・プロフィールと時間割の読みこみ
--      読みこみを通すのは、断ると 1.0 で登録済みの人に「ようこそ」の画面や空の時間割が出て、
--      入れ直した内容で、再開の後に元のデータを上書きしてしまう恐れがあるため（書くのは断る）
--   2. 位置を記録しない（tama_locs に入れない。いまある最新の位置も消す）。すれ違い・「学内に来た」の通知も止まる
--   3. 授業・昼・ちかくタイムなどの、時間で送る通知を止める（再開すると、止めた分だけ戻す）
-- 止めないもの：
--   ・古いトークや位置を自動で消す仕組み（プライバシーポリシーの約束なので、そのまま動かす）
--   ・アカウントの削除（Edge Function の tama-delete-account。強い鍵で動くので、停止中も消せる）
--   ・審査用アカウント（tama_stop_allow の人）。Apple の審査の人が停止中でも試せるように

-- ---------------------------------------------------------------------------
-- 1. 状態と、停止中も使える人
-- ---------------------------------------------------------------------------
create table if not exists public.tama_service (
  id          int primary key default 1 check (id = 1),
  stopped     boolean not null default false,
  message     text,                                  -- 停止画面に足すお知らせ（空でもよい）
  since       timestamptz,
  paused_jobs text[] not null default '{}'           -- 止めた定期の通知（再開の時に、これだけ戻す）
);
insert into public.tama_service (id) values (1) on conflict (id) do nothing;

create table if not exists public.tama_stop_allow (
  user_id uuid primary key,
  note    text
);
insert into public.tama_stop_allow (user_id, note)
  select id, '審査用アカウント' from auth.users
   where lower(email) in ('chikaku.hosei+review1@gmail.com', 'chikaku.hosei+review2@gmail.com')
  on conflict (user_id) do nothing;

-- ポリシーを作らない＝アプリからは読めない・書けない（関数の中からだけ使う）
alter table public.tama_service    enable row level security;
alter table public.tama_stop_allow enable row level security;
revoke all on public.tama_service, public.tama_stop_allow from anon, authenticated;

-- ---------------------------------------------------------------------------
-- 2. 画面から確かめる。返り値 {stopped, message}
-- ---------------------------------------------------------------------------
create or replace function public.tama_service_status()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'stopped', s.stopped and not exists (select 1 from public.tama_stop_allow a where a.user_id = auth.uid()),
    'message', case when s.stopped then s.message end)
  from public.tama_service s where s.id = 1
$$;
revoke all on function public.tama_service_status() from public;
grant execute on function public.tama_service_status() to anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. 入口で断る（止めている間だけ、tama_stop が取り付ける）
-- ---------------------------------------------------------------------------
create or replace function public.tama_stop_gate()
returns void language plpgsql stable security definer set search_path = public as $$
declare
  r text := coalesce(current_setting('role', true), '');
  p text := coalesce(current_setting('request.path', true), '');
  m text := coalesce(current_setting('request.method', true), '');
begin
  if r not in ('anon', 'authenticated') then return; end if;          -- Edge Function（強い鍵）は通す
  if not exists (select 1 from public.tama_service s where s.stopped) then return; end if;
  if exists (select 1 from public.tama_stop_allow a where a.user_id = auth.uid()) then return; end if;
  if p ~ '/rpc/(tama_service_status|tama_bg_ingest|tama_bg_revoke)$' then return; end if;
  if m in ('GET', 'HEAD') and p ~ '/tama_(profiles|timetable)$' then return; end if;
  raise sqlstate 'PT403' using message = 'service_stopped', hint = 'ただいまサービスを停止しています';
end $$;
revoke all on function public.tama_stop_gate() from public;
grant execute on function public.tama_stop_gate() to anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 4. 位置を記録しない（アプリが閉じていても位置は届くので、断らずに受け取って捨てる。
--    断ると、iPhone の中に位置がたまって送り直し続けるため）
-- ---------------------------------------------------------------------------
create or replace function public.tama_stop_locs()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.tama_service s where s.stopped)
     and not exists (select 1 from public.tama_stop_allow a where a.user_id::text = new.id::text) then
    return null;
  end if;
  return new;
end $$;
revoke all on function public.tama_stop_locs() from public, anon, authenticated;
drop trigger if exists tama_stop_locs on public.tama_locs;
create trigger tama_stop_locs before insert or update on public.tama_locs
  for each row execute function public.tama_stop_locs();

-- ---------------------------------------------------------------------------
-- 5. 止める・再開する（SQL Editor からだけ）
-- ---------------------------------------------------------------------------
create or replace function public.tama_stop(p_message text default null)
returns text language plpgsql volatile set search_path = public as $$
declare
  j   record;
  cur text;
begin
  -- ほかの仕組みが同じ入口を使っていたら、上書きせずにやめる
  select c into cur from pg_roles, unnest(rolconfig) c
   where rolname = 'authenticator' and c like 'pgrst.db_pre_request=%' limit 1;
  if cur is not null and cur not in ('pgrst.db_pre_request=public.tama_stop_gate', 'pgrst.db_pre_request=') then
    raise exception '入口に別の仕組みが付いています: %', cur;
  end if;

  update public.tama_service
     set stopped = true, message = nullif(trim(left(p_message, 300)), ''), since = case when stopped then since else now() end
   where id = 1;
  delete from public.tama_locs l
   where not exists (select 1 from public.tama_stop_allow a where a.user_id::text = l.id::text);

  -- 時間で送る通知を止める（tama-ct-plan は予定を作るだけなので止めない）
  if to_regclass('cron.job') is not null then
    for j in select jobid, jobname from cron.job
              where active and jobname ~ '^tama-(remind|ct|fes)-' and jobname <> 'tama-ct-plan' loop
      perform cron.alter_job(j.jobid, active := false);
      update public.tama_service set paused_jobs = array_append(array_remove(paused_jobs, j.jobname::text), j.jobname::text) where id = 1;
    end loop;
  end if;

  execute 'alter role authenticator set pgrst.db_pre_request = ''public.tama_stop_gate''';
  notify pgrst, 'reload config';
  return '止めました';
end $$;

create or replace function public.tama_start()
returns text language plpgsql volatile set search_path = public as $$
declare j record;
begin
  if to_regclass('cron.job') is not null then
    for j in select c.jobid from cron.job c, public.tama_service s where s.id = 1 and c.jobname::text = any (s.paused_jobs) loop
      perform cron.alter_job(j.jobid, active := true);
    end loop;
  end if;
  update public.tama_service set stopped = false, message = null, since = null, paused_jobs = '{}' where id = 1;
  if exists (select 1 from pg_roles, unnest(rolconfig) c
              where rolname = 'authenticator' and c = 'pgrst.db_pre_request=public.tama_stop_gate') then
    execute 'alter role authenticator reset pgrst.db_pre_request';
    notify pgrst, 'reload config';
  end if;
  return '再開しました';
end $$;
revoke all on function public.tama_stop(text), public.tama_start() from public, anon, authenticated;

notify pgrst, 'reload schema';

-- 確認：「停止中」が false（まだ止まっていない）、「審査用アカウント」が 2 なら準備OK
select stopped as 停止中, (select count(*) from public.tama_stop_allow) as 審査用アカウント from public.tama_service;
