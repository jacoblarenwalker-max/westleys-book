-- Westley's Book: week-by-week guide. Per-parent preferences + a weekly push on his birth weekday at 9 AM Denver.
-- Free: one pg_cron tick twice a day (15:00 and 16:00 UTC cover 9 AM in both MST and MDT), one Edge Function call a week.
-- Additive only. The guide content itself is a static file in the app (guide.js); week titles are copied below for the push text.

-- 1) one row per parent: weekly push on/off (default on) and the last guide week they opened (for the "New" dot)
create table if not exists public.wb_parent_prefs (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  weekly_push boolean not null default true,
  guide_seen_week integer check (guide_seen_week is null or guide_seen_week between 0 and 60),
  updated_at timestamptz not null default now()
);
alter table public.wb_parent_prefs enable row level security;
revoke all on public.wb_parent_prefs from anon, authenticated;
grant select, insert, update on public.wb_parent_prefs to authenticated;
drop policy if exists wb_parent_prefs_select on public.wb_parent_prefs;
create policy wb_parent_prefs_select on public.wb_parent_prefs for select to authenticated
  using (user_id = (select auth.uid()) and (select private.wb_is_parent()));
drop policy if exists wb_parent_prefs_insert on public.wb_parent_prefs;
create policy wb_parent_prefs_insert on public.wb_parent_prefs for insert to authenticated
  with check (user_id = (select auth.uid()) and (select private.wb_is_parent()));
drop policy if exists wb_parent_prefs_update on public.wb_parent_prefs;
create policy wb_parent_prefs_update on public.wb_parent_prefs for update to authenticated
  using (user_id = (select auth.uid()) and (select private.wb_is_parent()))
  with check (user_id = (select auth.uid()) and (select private.wb_is_parent()));

-- 2) one row per week sent (de-duplication + small log); no client access
create table if not exists public.wb_weekly_updates (
  week integer primary key check (week between 1 and 52),
  title text not null,
  body text not null,
  dry_run boolean not null default false,
  request_id bigint,
  created_at timestamptz not null default now()
);
alter table public.wb_weekly_updates enable row level security;
revoke all on public.wb_weekly_updates from anon, authenticated;

-- 3) the weekly nudge: only at 9 AM America/Denver, only on the weekday he was born, weeks 1-52.
--    p_mode: 'send' (default) | 'plan' (returns what it would send, writes nothing) | 'dry_run' (whole path; the Edge
--    Function only counts devices). p_force skips the day/hour check (for testing with plan/dry_run).
create or replace function private.wb_send_weekly_update(p_now timestamptz default now(), p_mode text default 'send', p_force boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  f public.wb_family;
  v_local timestamp := p_now at time zone 'America/Denver';
  v_days int;
  v_week int;
  v_titles text[] := array['Welcome to the world',
    'Getting to know each other',
    'The fussy hours',
    'Stronger every day',
    'One month old',
    'Coos and gurgles',
    'Real smiles',
    'Day and night',
    'Two months old',
    'Discovering his hands',
    'Little conversations',
    'Batting and kicking',
    'Almost three months',
    'First chuckles',
    'Getting ready to roll',
    'Reach and grab',
    'Sleep changes',
    'Four months old',
    'Little scientist',
    'Babble begins',
    'Rolling around',
    'Getting ready for food',
    'Sitting up (with help)',
    'Who’s that baby?',
    'Teething, maybe',
    'Babyproofing time',
    'Six months old',
    'First tastes',
    'Sitting tall',
    'Busy hands',
    'New faces, big feelings',
    'On the move',
    'Finger foods',
    'Peekaboo brain',
    'Missing you',
    'Pulling up',
    'Mama, dada, baba',
    'Waves and gestures',
    'Little climber',
    'Nine months old',
    'Cruising',
    'Pincer grasp',
    'He understands you',
    'Water safety',
    'Family meals',
    'Naps and routines',
    'Little copycat',
    'Big feelings',
    'First steps?',
    'Getting ready for one',
    'Almost a year',
    'A year of you',
    'Happy first birthday!'];
  v_title text;
  v_body text;
  v_secret text;
  v_req bigint;
begin
  if p_mode not in ('send', 'plan', 'dry_run') then raise exception 'bad mode %', p_mode; end if;
  select * into f from public.wb_family where id = 1;
  if not found or f.birth_date is null then return jsonb_build_object('skipped', 'no birthday'); end if;
  v_days := v_local::date - f.birth_date;
  v_week := v_days / 7;
  if not p_force and (extract(hour from v_local) <> 9 or v_days % 7 <> 0) then
    return jsonb_build_object('skipped', 'not 9 AM on his weekday', 'local', v_local, 'week', v_week);
  end if;
  if v_week < 1 or v_week > 52 then return jsonb_build_object('skipped', 'outside weeks 1-52', 'week', v_week); end if;
  v_title := coalesce(nullif(f.baby_name, ''), 'Baby') || ' is ' || v_week || ' week' || case when v_week = 1 then '' else 's' end || ' old 💙';
  v_body := 'Week ' || v_week || ': ' || coalesce(v_titles[v_week + 1], 'new this week') || '. See what to expect this week.';
  if p_mode = 'plan' then
    return jsonb_build_object('would_send', true, 'week', v_week, 'title', v_title, 'body', v_body);
  end if;
  if not exists (
    select 1 from public.wb_push_subscriptions s join public.wb_parents p on p.user_id = s.user_id
    left join public.wb_parent_prefs pr on pr.user_id = s.user_id where coalesce(pr.weekly_push, true)
  ) then
    return jsonb_build_object('skipped', 'no devices with weekly updates on', 'week', v_week);
  end if;
  select ds.decrypted_secret into v_secret from vault.decrypted_secrets ds where ds.name = 'wb_push_webhook_secret' limit 1;
  if v_secret is null then return jsonb_build_object('skipped', 'wb_push_webhook_secret missing'); end if;
  -- claim first so an overlapping run can't send twice
  insert into public.wb_weekly_updates (week, title, body, dry_run) values (v_week, v_title, v_body, p_mode = 'dry_run')
  on conflict do nothing;
  if not found then return jsonb_build_object('skipped', 'already sent', 'week', v_week); end if;
  select net.http_post(
    url := 'https://voydoxmxdnjnewxlwzse.supabase.co/functions/v1/wb-push',
    body := jsonb_build_object('action', 'weekly_update', 'week', v_week),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-wb-secret', v_secret),
    timeout_milliseconds := 10000) into v_req;
  update public.wb_weekly_updates set request_id = v_req where week = v_week;
  return jsonb_build_object('sent', true, 'week', v_week, 'request_id', v_req, 'dry_run', p_mode = 'dry_run');
end;
$$;
revoke all on function private.wb_send_weekly_update(timestamptz, text, boolean) from public, anon, authenticated;

-- 4) twice a day at :00 of 15 and 16 UTC (= 9 AM Denver in winter / summer); the function does nothing otherwise
create extension if not exists pg_cron;
select cron.unschedule(jobid) from cron.job where jobname = 'wb-weekly-update';
select cron.schedule('wb-weekly-update', '0 15,16 * * *', $cron$select private.wb_send_weekly_update();$cron$);
