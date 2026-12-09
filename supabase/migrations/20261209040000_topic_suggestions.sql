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
