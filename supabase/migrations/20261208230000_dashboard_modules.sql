-- Every CME card on the dashboard gets a module row (editable on the Admin page).
-- Older module pages not on the dashboard are kept, listed after them.
update public.modules set sort_order = sort_order + 100 where sort_order < 100;
insert into public.modules (slug, title, sort_order) values
  ('aap-act-model', 'AAP Recommendations and ACT Model', 1),
  ('cme-3-evidence', 'Evidence Behind AAP Off-Label Recommendations', 2),
  ('cme-3', 'Off-Label Nicotine Replacement Therapy in Adolescents', 3),
  ('ecig-knowns-unknowns', 'E-cigarettes: Knowns and Unknowns', 4),
  ('mental-health-nicotine', 'Mental Health and Nicotine', 5),
  ('nicotine-pouches-emerging', 'Nicotine Pouches and Emerging Products', 6),
  ('oral-cessation-medications', 'Oral cessation medications', 7),
  ('aarc-screening-tools', 'AAR/C and screening tools', 8),
  ('clinician-health-reasons', 'Clinician-focused health reasons to quit', 9),
  ('billing-coding-documentation', 'Billing, coding, and documentation', 10),
  ('clinical-workflow-ehr', 'Clinical workflow, EHR, and documentation', 11),
  ('systems-change-policy', 'Systems change, policy, and standing orders', 12),
  ('motivational-interviewing', 'Motivational interviewing', 13)
on conflict (slug) do update set title = excluded.title, sort_order = excluded.sort_order;
