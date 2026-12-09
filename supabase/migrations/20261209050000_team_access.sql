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
