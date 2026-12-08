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
