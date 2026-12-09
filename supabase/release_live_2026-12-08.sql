-- LIVE SITE release: run once in Supabase SQL Editor of the live project (sqbwkbiskjgkmywuxewe).

-- Admin roles, admin invitations, editable module links, and an activity log.
-- Safe to run on a project that already has public.profiles + handle_new_user.

-- ---------------------------------------------------------------- tables
create table if not exists public.admin_roles (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  email      text not null,
  granted_by uuid references auth.users(id) on delete set null,
  granted_at timestamptz not null default now()
);

create table if not exists public.admin_invites (
  email       text primary key check (email = lower(email) and email like '%@%'),
  invited_by  uuid references auth.users(id) on delete set null,
  invited_at  timestamptz not null default now(),
  accepted_at timestamptz
);

create table if not exists public.modules (
  slug         text primary key,                 -- page name, e.g. cme-3 -> pages/cme-3.html
  title        text not null,
  video_url    text check (video_url    is null or video_url    ~ '^https://'),
  pretest_url  text check (pretest_url  is null or pretest_url  ~ '^https://'),
  posttest_url text check (posttest_url is null or posttest_url ~ '^https://'),
  status       text not null default 'published' check (status in ('draft','published','hidden')),
  sort_order   int  not null default 0,
  updated_at   timestamptz not null default now(),
  updated_by   uuid references auth.users(id) on delete set null
);

create table if not exists public.activity_log (
  id          bigint generated always as identity primary key,
  actor       uuid,
  actor_email text,
  action      text not null,
  target      text,
  details     jsonb,
  at          timestamptz not null default now()
);

-- ---------------------------------------------------------------- helpers
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.admin_roles where user_id = (select auth.uid())); $$;

create or replace function public.log_activity(p_action text, p_target text, p_details jsonb default null)
returns void language sql security definer set search_path = ''
as $$
  insert into public.activity_log (actor, actor_email, action, target, details)
  values ((select auth.uid()), (select auth.jwt() ->> 'email'), p_action, p_target, p_details);
$$;
revoke execute on function public.log_activity(text, text, jsonb) from public, anon, authenticated;

-- ---------------------------------------------------------------- admin management
-- Give admin access by email. If the person already has a confirmed account they
-- become admin now; otherwise the email is invited and becomes admin the moment
-- that person signs up and confirms their email.
create or replace function public.grant_admin(p_email text)
returns text language plpgsql security definer set search_path = ''
as $$
declare v_email text := lower(trim(p_email)); v_user uuid;
begin
  if not public.is_admin() then raise exception 'Only admins can do this' using errcode = '42501'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Enter a valid email address'; end if;

  select id into v_user from auth.users
   where lower(email) = v_email and email_confirmed_at is not null limit 1;

  if v_user is not null then
    insert into public.admin_roles (user_id, email, granted_by) values (v_user, v_email, auth.uid())
      on conflict (user_id) do nothing;
    delete from public.admin_invites where email = v_email;
    perform public.log_activity('admin.granted', v_email, null);
    return 'granted';
  end if;

  insert into public.admin_invites (email, invited_by) values (v_email, auth.uid())
    on conflict (email) do update set invited_by = excluded.invited_by, invited_at = now(), accepted_at = null;
  perform public.log_activity('admin.invited', v_email, null);
  return 'invited';
end $$;

create or replace function public.revoke_admin(p_email text)
returns text language plpgsql security definer set search_path = ''
as $$
declare v_email text := lower(trim(p_email)); v_removed int;
begin
  if not public.is_admin() then raise exception 'Only admins can do this' using errcode = '42501'; end if;
  if exists (select 1 from public.admin_roles where lower(email) = v_email)
     and (select count(*) from public.admin_roles) <= 1 then
    raise exception 'You cannot remove the last admin';
  end if;
  delete from public.admin_roles where lower(email) = v_email;
  get diagnostics v_removed = row_count;
  delete from public.admin_invites where email = v_email;
  perform public.log_activity('admin.removed', v_email, null);
  return case when v_removed > 0 then 'removed' else 'invite cancelled' end;
end $$;

revoke execute on function public.grant_admin(text), public.revoke_admin(text) from public, anon;
grant  execute on function public.grant_admin(text), public.revoke_admin(text), public.is_admin() to authenticated;

-- Invited email confirms its account (or signs in with a pre-verified provider) -> admin.
create or replace function public.accept_admin_invite()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  if new.email_confirmed_at is not null
     and exists (select 1 from public.admin_invites
                  where email = lower(new.email) and accepted_at is null) then
    insert into public.admin_roles (user_id, email, granted_by)
      select new.id, lower(new.email), i.invited_by from public.admin_invites i where i.email = lower(new.email)
      on conflict (user_id) do nothing;
    update public.admin_invites set accepted_at = now() where email = lower(new.email);
    insert into public.activity_log (actor, actor_email, action, target)
      values (new.id, lower(new.email), 'admin.invite_accepted', lower(new.email));
  end if;
  return new;
end $$;

drop trigger if exists on_auth_user_confirmed_admin on auth.users;
create trigger on_auth_user_confirmed_admin
  after insert or update of email_confirmed_at on auth.users
  for each row execute function public.accept_admin_invite();

-- ---------------------------------------------------------------- module edits
create or replace function public.modules_before_update()
returns trigger language plpgsql set search_path = ''
as $$ begin new.updated_at := now(); new.updated_by := auth.uid(); return new; end $$;

create or replace function public.modules_after_change()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.activity_log (actor, actor_email, action, target, details)
  values (auth.uid(), auth.jwt() ->> 'email', 'module.' || lower(tg_op), coalesce(new.slug, old.slug),
          case when tg_op = 'UPDATE' then jsonb_build_object(
            'before', jsonb_build_object('title', old.title, 'video_url', old.video_url, 'pretest_url', old.pretest_url,
                                         'posttest_url', old.posttest_url, 'status', old.status),
            'after',  jsonb_build_object('title', new.title, 'video_url', new.video_url, 'pretest_url', new.pretest_url,
                                         'posttest_url', new.posttest_url, 'status', new.status))
          else null end);
  return coalesce(new, old);
end $$;

drop trigger if exists modules_set_updated on public.modules;
create trigger modules_set_updated before update on public.modules
  for each row execute function public.modules_before_update();
drop trigger if exists modules_log on public.modules;
create trigger modules_log after insert or update or delete on public.modules
  for each row execute function public.modules_after_change();

-- ---------------------------------------------------------------- row-level security
alter table public.admin_roles   enable row level security;
alter table public.admin_invites enable row level security;
alter table public.modules       enable row level security;
alter table public.activity_log  enable row level security;

-- admin_roles / admin_invites: readable by admins; changed only through grant/revoke functions.
create policy "Admins see admins" on public.admin_roles
  for select to authenticated using ((select public.is_admin()) or user_id = (select auth.uid()));
create policy "Admins see invites" on public.admin_invites
  for select to authenticated using ((select public.is_admin()));

-- modules: signed-in users read published modules; admins read and edit all.
create policy "Signed-in users read published modules" on public.modules
  for select to authenticated using (status = 'published' or (select public.is_admin()));
create policy "Admins add modules" on public.modules
  for insert to authenticated with check ((select public.is_admin()));
create policy "Admins edit modules" on public.modules
  for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()));
create policy "Admins delete modules" on public.modules
  for delete to authenticated using ((select public.is_admin()));

-- activity_log: admins read; rows are written only by the functions/triggers above.
create policy "Admins read activity" on public.activity_log
  for select to authenticated using ((select public.is_admin()));

-- First admin: ceasehub@gmail.com (admin now if the account exists and is confirmed,
-- otherwise as soon as it signs up and confirms).
insert into public.admin_invites (email) values ('ceasehub@gmail.com') on conflict (email) do nothing;
insert into public.admin_roles (user_id, email)
  select id, lower(email) from auth.users
   where lower(email) = 'ceasehub@gmail.com' and email_confirmed_at is not null
  on conflict (user_id) do nothing;
update public.admin_invites set accepted_at = now()
 where email = 'ceasehub@gmail.com'
   and exists (select 1 from public.admin_roles where email = 'ceasehub@gmail.com');

-- Gated learning flow: pre-test (Qualtrics) -> video -> post-test (Qualtrics).
-- Requires 20261208180000_admin_roles_and_modules.sql.

-- ---------------------------------------------------------------- modules: extra settings
alter table public.modules
  add column if not exists video_seconds      int  check (video_seconds is null or video_seconds between 10 and 14400),
  add column if not exists pretest_survey_id  text,
  add column if not exists posttest_survey_id text;

-- ---------------------------------------------------------------- participant IDs
-- Random, permanent, pseudonymous ID per clinician, e.g. CE-7K3Q9M. Used in Qualtrics
-- instead of the email address.
create or replace function public.new_participant_id()
returns text language plpgsql volatile set search_path = ''
as $$
declare alphabet text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; v text;
begin
  loop
    v := 'CE-' || (select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
                     from generate_series(1, 6));
    exit when not exists (select 1 from public.profiles where participant_id = v);
  end loop;
  return v;
end $$;

alter table public.profiles add column if not exists participant_id text unique;
update public.profiles set participant_id = public.new_participant_id() where participant_id is null;
alter table public.profiles alter column participant_id set default public.new_participant_id();
alter table public.profiles alter column participant_id set not null;

-- Returns the caller's participant ID, creating their profile if it is missing.
create or replace function public.my_participant_id()
returns text language plpgsql volatile security definer set search_path = ''
as $$
declare v text;
begin
  if auth.uid() is null then raise exception 'Not signed in' using errcode = '42501'; end if;
  insert into public.profiles (id, email) values (auth.uid(), auth.jwt() ->> 'email') on conflict (id) do nothing;
  select participant_id into v from public.profiles where id = auth.uid();
  return v;
end $$;

-- ---------------------------------------------------------------- attempts, responses, progress
create table if not exists public.assessment_attempts (
  id             uuid primary key default gen_random_uuid(),   -- the "aid" passed to Qualtrics
  user_id        uuid not null references auth.users(id) on delete cascade,
  participant_id text not null,
  module_slug    text not null references public.modules(slug) on update cascade,
  kind           text not null check (kind in ('pre', 'post')),
  survey_url     text not null,
  pre_attempt_id uuid references public.assessment_attempts(id),
  status         text not null default 'launched' check (status in ('launched', 'completed')),
  launched_at    timestamptz not null default now(),
  expires_at     timestamptz not null default now() + interval '7 days',
  completed_at   timestamptz,
  response_id    text unique
);
create index if not exists assessment_attempts_user_module on public.assessment_attempts (user_id, module_slug, kind);

create table if not exists public.qualtrics_responses (
  response_id    text primary key,                 -- Qualtrics ResponseID: one row per response, ever
  survey_id      text,
  attempt_id     uuid references public.assessment_attempts(id),
  participant_id text,
  module_slug    text,
  kind           text,
  finished       boolean not null,
  recorded_at    timestamptz,
  received_at    timestamptz not null default now(),
  match_status   text not null check (match_status in ('matched', 'unmatched', 'not_finished')),
  note           text
);

create table if not exists public.module_progress (
  user_id               uuid not null references auth.users(id) on delete cascade,
  module_slug           text not null references public.modules(slug) on update cascade,
  participant_id        text not null,
  pre_attempt_id        uuid references public.assessment_attempts(id),
  pretest_completed_at  timestamptz,
  video_started_at      timestamptz,
  video_completed_at    timestamptz,
  post_attempt_id       uuid references public.assessment_attempts(id),
  posttest_completed_at timestamptz,
  completed_at          timestamptz,
  updated_at            timestamptz not null default now(),
  primary key (user_id, module_slug)
);

alter table public.assessment_attempts enable row level security;
alter table public.qualtrics_responses enable row level security;
alter table public.module_progress     enable row level security;

-- Clinicians see only their own rows; admins see all. All writes go through the functions below.
create policy "Own attempts or admin" on public.assessment_attempts
  for select to authenticated using (user_id = (select auth.uid()) or (select public.is_admin()));
create policy "Own progress or admin" on public.module_progress
  for select to authenticated using (user_id = (select auth.uid()) or (select public.is_admin()));
create policy "Admins read responses" on public.qualtrics_responses
  for select to authenticated using ((select public.is_admin()));

-- ---------------------------------------------------------------- clinician-facing functions
create or replace function public.module_state(p_module text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare m public.modules; p public.module_progress; v_pid text;
begin
  v_pid := public.my_participant_id();
  select * into m from public.modules where slug = p_module and (status = 'published' or public.is_admin());
  if not found then return null; end if;
  select * into p from public.module_progress where user_id = auth.uid() and module_slug = p_module;
  return jsonb_build_object(
    'module', jsonb_build_object('slug', m.slug, 'title', m.title, 'status', m.status,
                                 'video_url', m.video_url, 'video_seconds', m.video_seconds,
                                 'has_pretest', m.pretest_url is not null, 'has_posttest', m.posttest_url is not null),
    'participant_id',        v_pid,
    'pretest_completed_at',  p.pretest_completed_at,
    'video_started_at',      p.video_started_at,
    'video_completed_at',    p.video_completed_at,
    'posttest_completed_at', p.posttest_completed_at,
    'completed_at',          p.completed_at,
    'server_now',            now());
end $$;

-- Opens (or reuses) a survey attempt and returns the Qualtrics link with the IDs attached.
create or replace function public.start_assessment(p_module text, p_kind text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare m public.modules; p public.module_progress; a public.assessment_attempts; v_pid text; v_base text; v_url text;
begin
  if p_kind not in ('pre', 'post') then raise exception 'Unknown test type'; end if;
  v_pid := public.my_participant_id();
  select * into m from public.modules where slug = p_module and (status = 'published' or public.is_admin());
  if not found then raise exception 'Module not found'; end if;

  insert into public.module_progress (user_id, module_slug, participant_id)
    values (auth.uid(), p_module, v_pid) on conflict do nothing;
  select * into p from public.module_progress where user_id = auth.uid() and module_slug = p_module;

  if p_kind = 'pre' then
    v_base := m.pretest_url;
    if v_base is null then raise exception 'The pre-test for this module is not set up yet'; end if;
    if p.pretest_completed_at is not null then return jsonb_build_object('status', 'completed'); end if;
  else
    v_base := m.posttest_url;
    if v_base is null then raise exception 'The post-test for this module is not set up yet'; end if;
    if p.video_completed_at is null then raise exception 'Finish the video before the post-test'; end if;
    if p.posttest_completed_at is not null then return jsonb_build_object('status', 'completed'); end if;
  end if;

  select * into a from public.assessment_attempts
   where user_id = auth.uid() and module_slug = p_module and kind = p_kind
     and status = 'launched' and expires_at > now() and survey_url = v_base
   order by launched_at desc limit 1;
  if not found then
    insert into public.assessment_attempts (user_id, participant_id, module_slug, kind, survey_url, pre_attempt_id)
      values (auth.uid(), v_pid, p_module, p_kind, v_base, case when p_kind = 'post' then p.pre_attempt_id end)
      returning * into a;
    perform public.log_activity('assessment.launched', a.id::text,
      jsonb_build_object('module', p_module, 'kind', p_kind, 'participant_id', v_pid));
  end if;

  v_url := v_base || case when position('?' in v_base) > 0 then '&' else '?' end
        || 'pid=' || v_pid || '&mid=' || p_module || '&type=' || p_kind || '&aid=' || a.id
        || case when p_kind = 'post' and p.pre_attempt_id is not null then '&pre_aid=' || p.pre_attempt_id else '' end;
  return jsonb_build_object('status', 'launched', 'attempt_id', a.id, 'url', v_url);
end $$;

create or replace function public.start_video(p_module text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform public.my_participant_id();
  update public.module_progress set video_started_at = coalesce(video_started_at, now()), updated_at = now()
   where user_id = auth.uid() and module_slug = p_module and pretest_completed_at is not null;
  if not found then raise exception 'Complete the pre-test first'; end if;
  return public.module_state(p_module);
end $$;

-- The server also checks that at least 90% of the video length has passed since the video was opened.
create or replace function public.complete_video(p_module text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare p public.module_progress; v_secs int;
begin
  perform public.my_participant_id();
  select * into p from public.module_progress where user_id = auth.uid() and module_slug = p_module;
  if not found or p.pretest_completed_at is null then raise exception 'Complete the pre-test first'; end if;
  if p.video_started_at is null then raise exception 'Start the video first'; end if;
  select video_seconds into v_secs from public.modules where slug = p_module;
  if v_secs is not null and now() - p.video_started_at < make_interval(secs => v_secs * 0.9) then
    raise exception 'Please watch the whole video before continuing';
  end if;
  update public.module_progress set video_completed_at = coalesce(video_completed_at, now()), updated_at = now()
   where user_id = auth.uid() and module_slug = p_module;
  perform public.log_activity('video.completed', p_module, null);
  return public.module_state(p_module);
end $$;

revoke execute on function public.module_state(text), public.start_assessment(text, text),
  public.start_video(text), public.complete_video(text), public.my_participant_id() from public, anon;
grant execute on function public.module_state(text), public.start_assessment(text, text),
  public.start_video(text), public.complete_video(text), public.my_participant_id() to authenticated;

-- ---------------------------------------------------------------- Qualtrics confirmation (Edge Function only)
-- Called by the qualtrics-hook Edge Function with what Qualtrics sends when a response is recorded.
-- Matches on the attempt ID and checks participant, module and type; stores each response once.
create or replace function public.record_qualtrics_response(p jsonb)
returns text language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_rid text := nullif(trim(p ->> 'responseId'), '');
  v_aid uuid; a public.assessment_attempts; v_fin boolean; v_status text; v_note text; v_recorded timestamptz;
begin
  if v_rid is null then raise exception 'responseId is required'; end if;
  if exists (select 1 from public.qualtrics_responses where response_id = v_rid) then return 'duplicate'; end if;

  begin v_aid := (p ->> 'aid')::uuid; exception when others then v_aid := null; end;
  begin v_recorded := (p ->> 'recordedDate')::timestamptz; exception when others then v_recorded := null; end;
  v_fin := lower(coalesce(p ->> 'finished', '')) in ('1', 'true', 'yes');

  select * into a from public.assessment_attempts where id = v_aid;
  if not found then
    v_status := 'unmatched'; v_note := 'No attempt with this aid';
  elsif a.participant_id is distinct from (p ->> 'pid') or a.module_slug is distinct from (p ->> 'mid')
        or a.kind is distinct from (p ->> 'type') then
    v_status := 'unmatched'; v_note := 'pid, mid or type does not match the attempt';
  elsif not v_fin then
    v_status := 'not_finished';
  else
    v_status := 'matched';
  end if;

  insert into public.qualtrics_responses
    (response_id, survey_id, attempt_id, participant_id, module_slug, kind, finished, recorded_at, match_status, note)
  values (v_rid, p ->> 'surveyId', case when a.id is not null then a.id end, p ->> 'pid', p ->> 'mid', p ->> 'type',
          v_fin, v_recorded, v_status, v_note);

  if v_status = 'matched' then
    update public.assessment_attempts set status = 'completed', completed_at = now(), response_id = v_rid
     where id = a.id and response_id is null;
    if a.kind = 'pre' then
      update public.module_progress
         set pretest_completed_at = coalesce(pretest_completed_at, now()),
             pre_attempt_id = coalesce(pre_attempt_id, a.id), updated_at = now()
       where user_id = a.user_id and module_slug = a.module_slug;
    else
      update public.module_progress
         set posttest_completed_at = coalesce(posttest_completed_at, now()),
             post_attempt_id = coalesce(post_attempt_id, a.id),
             completed_at = case when pretest_completed_at is not null and video_completed_at is not null
                                 then coalesce(completed_at, now()) end,
             updated_at = now()
       where user_id = a.user_id and module_slug = a.module_slug;
    end if;
  end if;

  insert into public.activity_log (actor, action, target, details)
  values (a.user_id, 'qualtrics.' || v_status, v_rid,
          jsonb_build_object('aid', p ->> 'aid', 'pid', p ->> 'pid', 'mid', p ->> 'mid', 'type', p ->> 'type'));
  return v_status;
end $$;

revoke execute on function public.record_qualtrics_response(jsonb) from public, anon, authenticated;
grant  execute on function public.record_qualtrics_response(jsonb) to service_role;

-- ---------------------------------------------------------------- evaluation view (admins)
-- One row per clinician per module, pre and post responses side by side. No email.
create or replace view public.evaluation_pairs with (security_invoker = true) as
select mp.participant_id, mp.module_slug,
       pre.response_id  as pre_response_id,  mp.pretest_completed_at,
       mp.video_completed_at,
       post.response_id as post_response_id, mp.posttest_completed_at,
       mp.completed_at
  from public.module_progress mp
  left join public.assessment_attempts pre  on pre.id  = mp.pre_attempt_id
  left join public.assessment_attempts post on post.id = mp.post_attempt_id;

-- ================================================================ modules (as set on the demo)
insert into public.modules (slug, title, sort_order) values
  ('cme-1',                   '1. The Landscape — ND youth tobacco & nicotine use', 101),
  ('cme-health-effects',      '2. Health Reasons to Quit — Vape & Novel Product Effects', 102),
  ('cme-2',                   '3. Screening & Brief Intervention', 103),
  ('cme-penn-state',          '4. NRT Dosing via the Penn State Dependence Index ⭐', 104),
  ('cme-4',                   '6. Vape & Pouch Dosing', 107),
  ('cme-adolescent-friendly', '7. Adolescent-Friendly Services', 108),
  ('cme-ehr-integration',     '8. Systems Change & EHR Integration', 109),
  ('cme-5',                   '9. Counseling Referral & Follow-up', 110),
  ('cme-6',                   'Algorithm Walkthrough — UpToDate-style credit', 111)
on conflict (slug) do nothing;

insert into public.modules (slug, title, sort_order, video_url, pretest_url, posttest_url, pretest_survey_id, posttest_survey_id) values
  ('aap-act-model', 'AAP Recommendations and ACT Model', 1, null, null, null, null, null),
  ('cme-3-evidence', 'Evidence Behind AAP Off-Label Recommendations', 2, 'https://share.synthesia.io/f55569ae-96a9-4dfa-85b4-fc78e5de0ed4', null, null, null, null),
  ('cme-3', 'Off-Label Nicotine Replacement Therapy in Adolescents', 3, 'https://share.synthesia.io/embeds/videos/10064300-3b1e-496f-a34e-71598ace8c7d',
     'https://ndstate.co1.qualtrics.com/jfe/form/SV_ezaKFtMs5v4sOl8', 'https://ndstate.co1.qualtrics.com/jfe/form/SV_cS9SBe2JXuPfxZA', 'SV_ezaKFtMs5v4sOl8', 'SV_cS9SBe2JXuPfxZA'),
  ('ecig-knowns-unknowns', 'E-cigarettes: Knowns and Unknowns', 4, null, null, null, null, null),
  ('mental-health-nicotine', 'Mental Health and Nicotine', 5, null, null, null, null, null),
  ('nicotine-pouches-emerging', 'Nicotine Pouches and Emerging Products', 6, null, null, null, null, null),
  ('oral-cessation-medications', 'Oral cessation medications', 7, null, null, null, null, null),
  ('aarc-screening-tools', 'AAR/C and screening tools', 8, null, null, null, null, null),
  ('clinician-health-reasons', 'Clinician-focused health reasons to quit', 9, null, null, null, null, null),
  ('billing-coding-documentation', 'Billing, coding, and documentation', 10, null, null, null, null, null),
  ('clinical-workflow-ehr', 'Clinical workflow, EHR, and documentation', 11, null, null, null, null, null),
  ('systems-change-policy', 'Systems change, policy, and standing orders', 12, null, null, null, null, null),
  ('motivational-interviewing', 'Motivational interviewing', 13, null, null, null, null, null)
on conflict (slug) do update set title = excluded.title, sort_order = excluded.sort_order,
  video_url = excluded.video_url, pretest_url = excluded.pretest_url, posttest_url = excluded.posttest_url,
  pretest_survey_id = excluded.pretest_survey_id, posttest_survey_id = excluded.posttest_survey_id;

-- ================================================================ tiers, new modules, resources
-- Tiers, card text, admin-created modules, and per-module resources (links and PDFs).

alter table public.modules
  add column if not exists tier    int  check (tier is null or tier between 1 and 9),
  add column if not exists summary text;

update public.modules set tier = 1 where slug in
  ('aap-act-model','cme-3-evidence','cme-3','ecig-knowns-unknowns','mental-health-nicotine','nicotine-pouches-emerging') and tier is null;
update public.modules set tier = 2 where slug in
  ('oral-cessation-medications','aarc-screening-tools','clinician-health-reasons','billing-coding-documentation',
   'clinical-workflow-ehr','systems-change-policy','motivational-interviewing') and tier is null;

-- Links and files shown on a module's page under "Additional resources".
create table if not exists public.module_resources (
  id           uuid primary key default gen_random_uuid(),
  module_slug  text not null references public.modules(slug) on update cascade on delete cascade,
  kind         text not null check (kind in ('link', 'file')),
  label        text not null check (length(label) between 1 and 200),
  url          text check (url is null or url ~ '^https://'),
  storage_path text,
  sort_order   int not null default 0,
  created_at   timestamptz not null default now(),
  created_by   uuid references auth.users(id) on delete set null default auth.uid(),
  check ((kind = 'link' and url is not null) or (kind = 'file' and storage_path is not null))
);
create index if not exists module_resources_module on public.module_resources (module_slug, sort_order);
alter table public.module_resources enable row level security;

create policy "Signed-in users read resources" on public.module_resources
  for select to authenticated using (true);
create policy "Admins add resources" on public.module_resources
  for insert to authenticated with check ((select public.is_admin()));
create policy "Admins edit resources" on public.module_resources
  for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()));
create policy "Admins delete resources" on public.module_resources
  for delete to authenticated using ((select public.is_admin()));

create or replace function public.module_resources_log()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.activity_log (actor, actor_email, action, target, details)
  values (auth.uid(), auth.jwt() ->> 'email', 'resource.' || lower(tg_op), coalesce(new.module_slug, old.module_slug),
          jsonb_build_object('label', coalesce(new.label, old.label), 'kind', coalesce(new.kind, old.kind)));
  return coalesce(new, old);
end $$;
drop trigger if exists module_resources_log on public.module_resources;
create trigger module_resources_log after insert or update or delete on public.module_resources
  for each row execute function public.module_resources_log();

-- Private file storage for module PDFs: signed-in users can read, only admins can upload or delete.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('module-files', 'module-files', false, 26214400,
        array['application/pdf','application/vnd.openxmlformats-officedocument.wordprocessingml.document',
              'application/vnd.openxmlformats-officedocument.presentationml.presentation','image/png','image/jpeg'])
on conflict (id) do nothing;

create policy "Signed-in users read module files" on storage.objects
  for select to authenticated using (bucket_id = 'module-files');
create policy "Admins upload module files" on storage.objects
  for insert to authenticated with check (bucket_id = 'module-files' and (select public.is_admin()));
create policy "Admins delete module files" on storage.objects
  for delete to authenticated using (bucket_id = 'module-files' and (select public.is_admin()));

-- module_state also returns the tier, summary and resources so module pages can show them.
create or replace function public.module_state(p_module text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare m public.modules; p public.module_progress; v_pid text;
begin
  v_pid := public.my_participant_id();
  select * into m from public.modules where slug = p_module and (status = 'published' or public.is_admin());
  if not found then return null; end if;
  select * into p from public.module_progress where user_id = auth.uid() and module_slug = p_module;
  return jsonb_build_object(
    'module', jsonb_build_object('slug', m.slug, 'title', m.title, 'status', m.status, 'tier', m.tier,
                                 'summary', m.summary,
                                 'video_url', m.video_url, 'video_seconds', m.video_seconds,
                                 'has_pretest', m.pretest_url is not null, 'has_posttest', m.posttest_url is not null),
    'resources', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'kind', r.kind, 'label', r.label,
                                                                'url', r.url, 'storage_path', r.storage_path)
                                            order by r.sort_order, r.created_at)
                             from public.module_resources r where r.module_slug = m.slug), '[]'::jsonb),
    'participant_id',        v_pid,
    'pretest_completed_at',  p.pretest_completed_at,
    'video_started_at',      p.video_started_at,
    'video_completed_at',    p.video_completed_at,
    'posttest_completed_at', p.posttest_completed_at,
    'completed_at',          p.completed_at,
    'server_now',            now());
end $$;

-- ===== Suggest a Topic (20261209040000) =====
create table if not exists public.topic_suggestions (
  id         uuid primary key default gen_random_uuid(),
  text       text not null check (length(trim(text)) between 3 and 300),
  created_by uuid references auth.users(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  emailed_at timestamptz
);
create table if not exists public.topic_votes (
  suggestion_id uuid not null references public.topic_suggestions(id) on delete cascade,
  user_id       uuid not null references auth.users(id) on delete cascade default auth.uid(),
  created_at    timestamptz not null default now(),
  primary key (suggestion_id, user_id)
);
alter table public.topic_suggestions enable row level security;
alter table public.topic_votes enable row level security;
create policy "Signed-in users read suggestions" on public.topic_suggestions for select to authenticated using (true);
create policy "Admins remove suggestions" on public.topic_suggestions for delete to authenticated using ((select public.is_admin()));
create policy "Signed-in users read votes" on public.topic_votes for select to authenticated using (true);
create policy "Users vote once as themselves" on public.topic_votes for insert to authenticated with check (user_id = (select auth.uid()));
create policy "Users remove their own vote" on public.topic_votes for delete to authenticated using (user_id = (select auth.uid()));
create or replace view public.topic_suggestion_list with (security_invoker = true) as
select s.id, s.text, s.created_at,
       (select count(*) from public.topic_votes v where v.suggestion_id = s.id) as votes,
       exists (select 1 from public.topic_votes v where v.suggestion_id = s.id and v.user_id = (select auth.uid())) as voted
  from public.topic_suggestions s;
create or replace function public.add_topic_suggestion(p_text text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare v_id uuid; v_pid text; v_text text := trim(p_text);
begin
  if auth.uid() is null then raise exception 'Not signed in' using errcode = '42501'; end if;
  if length(v_text) < 3 or length(v_text) > 300 then raise exception 'Suggestions must be 3 to 300 characters'; end if;
  if (select count(*) from public.topic_suggestions where created_by = auth.uid() and created_at > now() - interval '1 day') >= 5 then
    raise exception 'You can suggest up to 5 topics a day';
  end if;
  v_pid := public.my_participant_id();
  insert into public.topic_suggestions (text) values (v_text) returning id into v_id;
  insert into public.topic_votes (suggestion_id) values (v_id);
  perform public.log_activity('topic.suggested', v_id::text, jsonb_build_object('text', v_text));
  return jsonb_build_object('id', v_id, 'text', v_text, 'participant_id', v_pid);
end $$;
revoke execute on function public.add_topic_suggestion(text) from public, anon;
grant execute on function public.add_topic_suggestion(text) to authenticated;
