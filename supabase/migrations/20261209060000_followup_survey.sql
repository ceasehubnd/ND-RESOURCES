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
