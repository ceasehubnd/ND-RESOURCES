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

-- ---------------------------------------------------------------- seed
insert into public.modules (slug, title, video_url, sort_order) values
  ('cme-1',                   '1. The Landscape — ND youth tobacco & nicotine use', null, 1),
  ('cme-health-effects',      '2. Health Reasons to Quit — Vape & Novel Product Effects', null, 2),
  ('cme-2',                   '3. Screening & Brief Intervention', null, 3),
  ('cme-penn-state',          '4. NRT Dosing via the Penn State Dependence Index ⭐', null, 4),
  ('cme-3',                   '5. NDSU Nursing — Off-Label Nicotine Replacement Therapy in Adolescents',
                              'https://share.synthesia.io/embeds/videos/10064300-3b1e-496f-a34e-71598ace8c7d', 5),
  ('cme-4',                   '6. Vape & Pouch Dosing', null, 6),
  ('cme-adolescent-friendly', '7. Adolescent-Friendly Services', null, 7),
  ('cme-ehr-integration',     '8. Systems Change & EHR Integration', null, 8),
  ('cme-5',                   '9. Counseling Referral & Follow-up', null, 9),
  ('cme-6',                   'Algorithm Walkthrough — UpToDate-style credit', null, 10)
on conflict (slug) do nothing;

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
