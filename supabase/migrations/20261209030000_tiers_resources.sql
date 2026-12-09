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
