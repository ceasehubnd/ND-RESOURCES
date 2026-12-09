-- Live follow-up 2026-12-09: Suggest a Topic, team access (Tester/Admin), follow-up survey, AAP ACT video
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

-- Team access: Admin or Tester, each with an Active switch.
-- Testers see draft modules and can reset their own progress; only active admins can manage anything.
alter table public.admin_roles   add column if not exists role   text not null default 'admin' check (role in ('admin','tester'));
alter table public.admin_roles   add column if not exists active boolean not null default true;
alter table public.admin_invites add column if not exists role   text not null default 'admin' check (role in ('admin','tester'));

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.admin_roles where user_id = (select auth.uid()) and role = 'admin' and active); $$;

create or replace function public.is_team()
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.admin_roles where user_id = (select auth.uid()) and active); $$;

-- 'admin', 'tester' or null (no active access) for the signed-in person.
create or replace function public.my_role()
returns text language sql stable security definer set search_path = ''
as $$ select role from public.admin_roles where user_id = (select auth.uid()) and active; $$;

create or replace function public.active_admin_count()
returns int language sql stable security definer set search_path = ''
as $$ select count(*)::int from public.admin_roles where role = 'admin' and active; $$;

-- Give access by email (role 'admin' or 'tester'). Confirmed account -> now; otherwise on sign-up.
create or replace function public.grant_access(p_email text, p_role text)
returns text language plpgsql security definer set search_path = ''
as $$
declare v_email text := lower(trim(p_email)); v_user uuid;
begin
  if not public.is_admin() then raise exception 'Only admins can do this' using errcode = '42501'; end if;
  if p_role not in ('admin','tester') then raise exception 'Role must be admin or tester'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Enter a valid email address'; end if;
  select id into v_user from auth.users where lower(email) = v_email and email_confirmed_at is not null limit 1;
  if v_user is not null then
    if exists (select 1 from public.admin_roles where user_id = v_user and role = 'admin' and active)
       and p_role <> 'admin' and public.active_admin_count() <= 1 then
      raise exception 'You cannot remove the last admin';
    end if;
    insert into public.admin_roles (user_id, email, granted_by, role, active) values (v_user, v_email, auth.uid(), p_role, true)
      on conflict (user_id) do update set role = excluded.role, active = true;
    delete from public.admin_invites where email = v_email;
    perform public.log_activity('access.granted', v_email, jsonb_build_object('role', p_role));
    return 'granted';
  end if;
  insert into public.admin_invites (email, invited_by, role) values (v_email, auth.uid(), p_role)
    on conflict (email) do update set invited_by = excluded.invited_by, invited_at = now(), accepted_at = null, role = excluded.role;
  perform public.log_activity('access.invited', v_email, jsonb_build_object('role', p_role));
  return 'invited';
end $$;

create or replace function public.grant_admin(p_email text)
returns text language sql security definer set search_path = ''
as $$ select public.grant_access(p_email, 'admin'); $$;

-- Change someone's role and/or turn their access on or off.
create or replace function public.set_access(p_email text, p_role text, p_active boolean)
returns text language plpgsql security definer set search_path = ''
as $$
declare v_email text := lower(trim(p_email)); r public.admin_roles;
begin
  if not public.is_admin() then raise exception 'Only admins can do this' using errcode = '42501'; end if;
  if p_role not in ('admin','tester') then raise exception 'Role must be admin or tester'; end if;
  select * into r from public.admin_roles where lower(email) = v_email;
  if not found then
    update public.admin_invites set role = p_role where email = v_email and accepted_at is null;
    if not found then raise exception 'No one with that email has access'; end if;
    perform public.log_activity('access.changed', v_email, jsonb_build_object('role', p_role));
    return 'updated invite';
  end if;
  if r.role = 'admin' and r.active and (p_role <> 'admin' or not p_active) and public.active_admin_count() <= 1 then
    raise exception 'You cannot remove the last admin';
  end if;
  update public.admin_roles set role = p_role, active = p_active where user_id = r.user_id;
  perform public.log_activity('access.changed', v_email, jsonb_build_object('role', p_role, 'active', p_active));
  return case when p_active then 'on' else 'off' end;
end $$;

create or replace function public.revoke_admin(p_email text)
returns text language plpgsql security definer set search_path = ''
as $$
declare v_email text := lower(trim(p_email));
begin
  if not public.is_admin() then raise exception 'Only admins can do this' using errcode = '42501'; end if;
  if exists (select 1 from public.admin_roles where lower(email) = v_email and role = 'admin' and active)
     and public.active_admin_count() <= 1 then
    raise exception 'You cannot remove the last admin';
  end if;
  delete from public.admin_roles where lower(email) = v_email;
  delete from public.admin_invites where email = v_email;
  perform public.log_activity('access.removed', v_email, null);
  return 'removed';
end $$;

-- Invite accepted on sign-up: keep the invited role.
create or replace function public.accept_admin_invite()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  if new.email_confirmed_at is not null
     and exists (select 1 from public.admin_invites where email = lower(new.email) and accepted_at is null) then
    insert into public.admin_roles (user_id, email, granted_by, role)
      select new.id, lower(new.email), i.invited_by, i.role from public.admin_invites i where i.email = lower(new.email)
      on conflict (user_id) do nothing;
    update public.admin_invites set accepted_at = now() where email = lower(new.email);
    insert into public.activity_log (actor, actor_email, action, target)
      values (new.id, lower(new.email), 'access.invite_accepted', lower(new.email));
  end if;
  return new;
end $$;

-- Testers (and admins) can start over on a module.
create or replace function public.reset_my_progress(p_module text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
begin
  if not public.is_team() then raise exception 'Only testers and admins can reset progress' using errcode = '42501'; end if;
  delete from public.module_progress where user_id = auth.uid() and module_slug = p_module;
  update public.assessment_attempts set expires_at = now()
   where user_id = auth.uid() and module_slug = p_module and status = 'launched';
  perform public.log_activity('progress.reset', p_module, null);
  return public.module_state(p_module);
end $$;

revoke execute on function public.is_team(), public.my_role(), public.active_admin_count(), public.grant_access(text, text),
  public.set_access(text, text, boolean), public.reset_my_progress(text) from public, anon;
grant execute on function public.is_team(), public.my_role(), public.grant_access(text, text),
  public.set_access(text, text, boolean), public.reset_my_progress(text) to authenticated;
revoke execute on function public.active_admin_count() from authenticated;

-- Testers see draft modules too.
drop policy if exists "Signed-in users read published modules" on public.modules;
create policy "Signed-in users read published modules" on public.modules
  for select to authenticated using (status = 'published' or (select public.is_team()));

create or replace function public.module_state(p_module text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare m public.modules; p public.module_progress; v_pid text;
begin
  v_pid := public.my_participant_id();
  select * into m from public.modules where slug = p_module and (status = 'published' or public.is_team());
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

create or replace function public.start_assessment(p_module text, p_kind text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare m public.modules; p public.module_progress; a public.assessment_attempts; v_pid text; v_base text; v_url text;
begin
  if p_kind not in ('pre', 'post') then raise exception 'Unknown test type'; end if;
  v_pid := public.my_participant_id();
  select * into m from public.modules where slug = p_module and (status = 'published' or public.is_team());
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

-- Progress view: mark rows from the team (testers/admins) so they can be left out of the evaluation.
drop view if exists public.evaluation_pairs;
create view public.evaluation_pairs with (security_invoker = true) as
select mp.participant_id, mp.module_slug,
       pre.response_id  as pre_response_id,  mp.pretest_completed_at,
       mp.video_completed_at,
       post.response_id as post_response_id, mp.posttest_completed_at,
       mp.completed_at,
       exists (select 1 from public.admin_roles ar where ar.user_id = mp.user_id) as team
  from public.module_progress mp
  left join public.assessment_attempts pre  on pre.id  = mp.pre_attempt_id
  left join public.assessment_attempts post on post.id = mp.post_attempt_id;

-- Follow-up survey (default 14 days after the post-test), linked to the same participant ID.
alter table public.modules add column if not exists followup_url text check (followup_url is null or followup_url ~ '^https://');
alter table public.modules add column if not exists followup_survey_id text;
alter table public.modules add column if not exists followup_days int not null default 14 check (followup_days between 0 and 365);

alter table public.assessment_attempts drop constraint if exists assessment_attempts_kind_check;
alter table public.assessment_attempts add constraint assessment_attempts_kind_check check (kind in ('pre', 'post', 'followup'));

alter table public.module_progress add column if not exists followup_attempt_id uuid references public.assessment_attempts(id);
alter table public.module_progress add column if not exists followup_completed_at timestamptz;

create or replace function public.start_assessment(p_module text, p_kind text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare m public.modules; p public.module_progress; a public.assessment_attempts; v_pid text; v_base text; v_url text;
begin
  if p_kind not in ('pre', 'post', 'followup') then raise exception 'Unknown test type'; end if;
  v_pid := public.my_participant_id();
  select * into m from public.modules where slug = p_module and (status = 'published' or public.is_team());
  if not found then raise exception 'Module not found'; end if;

  insert into public.module_progress (user_id, module_slug, participant_id)
    values (auth.uid(), p_module, v_pid) on conflict do nothing;
  select * into p from public.module_progress where user_id = auth.uid() and module_slug = p_module;

  if p_kind = 'pre' then
    v_base := m.pretest_url;
    if v_base is null then raise exception 'The pre-test for this module is not set up yet'; end if;
    if p.pretest_completed_at is not null then return jsonb_build_object('status', 'completed'); end if;
  elsif p_kind = 'post' then
    v_base := m.posttest_url;
    if v_base is null then raise exception 'The post-test for this module is not set up yet'; end if;
    if p.video_completed_at is null then raise exception 'Finish the video before the post-test'; end if;
    if p.posttest_completed_at is not null then return jsonb_build_object('status', 'completed'); end if;
  else
    v_base := m.followup_url;
    if v_base is null then raise exception 'The follow-up survey for this module is not set up yet'; end if;
    if p.posttest_completed_at is null then raise exception 'Finish the post-test before the follow-up'; end if;
    if p.followup_completed_at is not null then return jsonb_build_object('status', 'completed'); end if;
    if now() < p.posttest_completed_at + make_interval(days => m.followup_days) then
      raise exception 'The follow-up opens on %', to_char(p.posttest_completed_at + make_interval(days => m.followup_days), 'Mon DD, YYYY');
    end if;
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

create or replace function public.module_state(p_module text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare m public.modules; p public.module_progress; v_pid text;
begin
  v_pid := public.my_participant_id();
  select * into m from public.modules where slug = p_module and (status = 'published' or public.is_team());
  if not found then return null; end if;
  select * into p from public.module_progress where user_id = auth.uid() and module_slug = p_module;
  return jsonb_build_object(
    'module', jsonb_build_object('slug', m.slug, 'title', m.title, 'status', m.status, 'tier', m.tier,
                                 'summary', m.summary,
                                 'video_url', m.video_url, 'video_seconds', m.video_seconds,
                                 'has_pretest', m.pretest_url is not null, 'has_posttest', m.posttest_url is not null,
                                 'has_followup', m.followup_url is not null, 'followup_days', m.followup_days),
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
    'followup_due_at',       p.posttest_completed_at + make_interval(days => m.followup_days),
    'followup_completed_at', p.followup_completed_at,
    'server_now',            now());
end $$;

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
    elsif a.kind = 'post' then
      update public.module_progress
         set posttest_completed_at = coalesce(posttest_completed_at, now()),
             post_attempt_id = coalesce(post_attempt_id, a.id),
             completed_at = case when pretest_completed_at is not null and video_completed_at is not null
                                 then coalesce(completed_at, now()) end,
             updated_at = now()
       where user_id = a.user_id and module_slug = a.module_slug;
    else
      update public.module_progress
         set followup_completed_at = coalesce(followup_completed_at, now()),
             followup_attempt_id = coalesce(followup_attempt_id, a.id), updated_at = now()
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

drop view if exists public.evaluation_pairs;
create view public.evaluation_pairs with (security_invoker = true) as
select mp.participant_id, mp.module_slug,
       pre.response_id  as pre_response_id,  mp.pretest_completed_at,
       mp.video_completed_at,
       post.response_id as post_response_id, mp.posttest_completed_at,
       mp.completed_at,
       exists (select 1 from public.admin_roles ar where ar.user_id = mp.user_id) as team,
       fu.response_id   as followup_response_id, mp.followup_completed_at
  from public.module_progress mp
  left join public.assessment_attempts pre  on pre.id  = mp.pre_attempt_id
  left join public.assessment_attempts post on post.id = mp.post_attempt_id
  left join public.assessment_attempts fu   on fu.id   = mp.followup_attempt_id;

update public.modules set video_url = 'https://share.synthesia.io/d5ded8e1-1d20-4ec0-bc06-36eca78d64a3' where slug = 'aap-act-model';
