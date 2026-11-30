-- Tidy the names already stored. Run AFTER tidy-names.sql, and after looking at the list its last query showed.
-- Only names typed all in lower case or all in capitals change (see tidy-names.sql). Safe to run again.

update public.entries      set full_name = public.tidy_name(full_name) where full_name is distinct from public.tidy_name(full_name);
update public.entries      set display_name = public.tidy_name(display_name) where display_name is distinct from public.tidy_name(display_name);
update public.waiting_list set full_name = public.tidy_name(full_name) where full_name is distinct from public.tidy_name(full_name);
update public.invites      set full_name = public.tidy_name(full_name) where full_name is distinct from public.tidy_name(full_name);
update public.vol_people   set full_name = public.tidy_name(full_name) where full_name is distinct from public.tidy_name(full_name);
update public.vol_signups  set full_name = public.tidy_name(full_name) where full_name is distinct from public.tidy_name(full_name);
update public.day_passes   set full_name = public.tidy_name(full_name) where full_name is distinct from public.tidy_name(full_name);
