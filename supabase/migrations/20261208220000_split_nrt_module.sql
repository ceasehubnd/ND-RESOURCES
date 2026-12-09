-- Split module 5 into two NRT modules with separate videos.
update public.modules set sort_order = sort_order + 1 where sort_order >= 5;
insert into public.modules (slug, title, sort_order)
values ('cme-3-evidence', '5A. Evidence Behind AAP Off-Label Recommendations', 5)
on conflict (slug) do update set title = excluded.title, sort_order = excluded.sort_order;
update public.modules set title = '5B. Off-Label Nicotine Replacement Therapy in Adolescents' where slug = 'cme-3';
