-- Past competitions from OpenIPF, for the calendar's Past section.
-- APPLY. Run the preview first and check it. Safe to run again: a second run changes nothing.
--
-- Adds the meets that are not on the calendar as past competitions (published, with the OpenIPF results link and no venue), and adds the results link to a
-- competition already on the same date when it has none. Nothing else is changed or deleted. Franchise meets are marked as franchise, university meets as
-- university. Each one gets its web address made for it, like "2019-yorkshire-north-east-open".

do $$
declare r record; added integer := 0; linked integer := 0; skipped integer := 0;
begin
  for r in
  with meets(meet_id, meet_date, name, category, url) as (values
      (1509, '2015-02-14'::date, 'YNE Masters & Seniors', 'yne_named', 'https://www.openipf.org/m/epa/1509'),
      (1517, '2015-04-25'::date, 'YNE Push and Pull', 'yne_named', 'https://www.openipf.org/m/epa/1517'),
      (1649, '2016-01-30'::date, 'Yorkshire Counties', 'counties', 'https://www.openipf.org/m/epa/1649'),
      (1622, '2016-02-06'::date, 'North East Counties', 'counties', 'https://www.openipf.org/m/epa/1622'),
      (1642, '2016-04-02'::date, 'YNE Classic Bench & Push Pull', 'yne_named', 'https://www.openipf.org/m/epa/1642'),
      (1648, '2016-05-28'::date, 'YNE Senior Classic', 'yne_named', 'https://www.openipf.org/m/epa/1648'),
      (1645, '2016-07-03'::date, 'YNE Juniors & Masters Classic', 'yne_named', 'https://www.openipf.org/m/epa/1645'),
      (1644, '2016-09-04'::date, 'YNE Equipped Bench', 'yne_named', 'https://www.openipf.org/m/epa/1644'),
      (1647, '2016-11-05'::date, 'YNE Open', 'yne_named', 'https://www.openipf.org/m/epa/1647'),
      (1643, '2016-11-15'::date, 'YNE Equipped', 'yne_named', 'https://www.openipf.org/m/epa/1643'),
      (1713, '2017-01-26'::date, 'YNE Winter Open', 'yne_named', 'https://www.openipf.org/m/epa/1713'),
      (1731, '2017-03-05'::date, 'YNE Spring Open', 'yne_named', 'https://www.openipf.org/m/epa/1731'),
      (1714, '2017-08-19'::date, 'YNE Summer Open', 'yne_named', 'https://www.openipf.org/m/epa/1714'),
      (1735, '2017-08-27'::date, 'YNE Bench Press Championships', 'yne_named', 'https://www.openipf.org/m/epa/1735'),
      (1734, '2017-09-17'::date, 'YNE Masters', 'yne_named', 'https://www.openipf.org/m/epa/1734'),
      (1732, '2017-11-04'::date, 'YNE Open', 'yne_named', 'https://www.openipf.org/m/epa/1732'),
      (1733, '2017-11-11'::date, 'YNE Novice', 'yne_named', 'https://www.openipf.org/m/epa/1733'),
      (1803, '2018-01-27'::date, 'YNE Winter Open', 'yne_named', 'https://www.openipf.org/m/epa/1803'),
      (1807, '2018-03-10'::date, 'YNE Spring Open', 'yne_named', 'https://www.openipf.org/m/epa/1807'),
      (1823, '2018-06-09'::date, 'Yorkshire North East Juniors & Masters Powerlifting Championships', 'yne_named', 'https://www.openipf.org/m/epa/1823'),
      (1826, '2018-07-07'::date, 'YNE Classic', 'yne_named', 'https://www.openipf.org/m/epa/1826'),
      (1839, '2018-08-26'::date, 'Yorkshire North East Bench Press Championships', 'yne_named', 'https://www.openipf.org/m/epa/1839'),
      (1851, '2018-11-10'::date, 'Yorkshire North East Overspill', 'yne_named', 'https://www.openipf.org/m/epa/1851'),
      (1854, '2018-11-17'::date, 'Yorkshire North East Open', 'yne_named', 'https://www.openipf.org/m/epa/1854'),
      (1902, '2019-01-26'::date, 'YNE Winter Open', 'yne_named', 'https://www.openipf.org/m/epa/1902'),
      (1910, '2019-03-16'::date, 'Yorkshire North East Spring Open', 'yne_named', 'https://www.openipf.org/m/epa/1910'),
      (1935, '2019-06-15'::date, 'Yorkshire North East Juniors', 'yne_named', 'https://www.openipf.org/m/epa/1935'),
      (1927, '2019-07-06'::date, 'Yorkshire & North East Seniors', 'yne_named', 'https://www.openipf.org/m/epa/1927'),
      (1936, '2019-07-28'::date, 'Yorkshire North East Masters', 'yne_named', 'https://www.openipf.org/m/epa/1936'),
      (1942, '2019-08-11'::date, 'YNE Bench Press Championships', 'yne_named', 'https://www.openipf.org/m/epa/1942'),
      (1950, '2019-10-12'::date, 'YNE Novice', 'yne_named', 'https://www.openipf.org/m/epa/1950'),
      (1956, '2019-11-16'::date, 'Yorkshire North East Open', 'yne_named', 'https://www.openipf.org/m/epa/1956'),
      (2001, '2020-01-11'::date, 'Yorkshire North East Winter Open', 'yne_named', 'https://www.openipf.org/m/epa/2001'),
      (2007, '2020-02-08'::date, 'Northern Universities', 'university', 'https://www.openipf.org/m/epa/2007'),
      (2105, '2021-06-19'::date, 'YNEPF June Competition', 'yne_named', 'https://www.openipf.org/m/epa/2105'),
      (2111, '2021-07-18'::date, 'YNE July Competition', 'yne_named', 'https://www.openipf.org/m/epa/2111'),
      (2120, '2021-08-21'::date, 'YNE August Comp', 'yne_named', 'https://www.openipf.org/m/epa/2120'),
      (2142, '2021-11-27'::date, 'YNE Winter Open', 'yne_named', 'https://www.openipf.org/m/epa/2142'),
      (2204, '2022-01-29'::date, 'YNE Winter Open', 'yne_named', 'https://www.openipf.org/m/epa/2204'),
      (2212, '2022-02-26'::date, 'YNE Open', 'yne_named', 'https://www.openipf.org/m/epa/2212'),
      (2229, '2022-06-25'::date, 'YNE Sub Junior and Junior Championships', 'yne_named', 'https://www.openipf.org/m/epa/2229'),
      (2236, '2022-07-23'::date, 'YNE Masters and Bench Championships', 'yne_named', 'https://www.openipf.org/m/epa/2236'),
      (2242, '2022-08-20'::date, 'YNE Novice Competition', 'yne_named', 'https://www.openipf.org/m/epa/2242'),
      (2255, '2022-11-05'::date, 'YNE November Open', 'yne_named', 'https://www.openipf.org/m/epa/2255'),
      (2307, '2023-01-28'::date, 'YNE Winter Open', 'yne_named', 'https://www.openipf.org/m/epa/2307'),
      (2305, '2023-01-29'::date, 'Northern University Championships', 'university', 'https://www.openipf.org/m/epa/2305'),
      (2322, '2023-03-11'::date, 'YNE March Open', 'yne_named', 'https://www.openipf.org/m/epa/2322'),
      (2333, '2023-05-27'::date, 'YNE Junior and Sub Junior Championships', 'yne_named', 'https://www.openipf.org/m/epa/2333'),
      (2337, '2023-06-24'::date, 'YNE Masters and Bench', 'yne_named', 'https://www.openipf.org/m/epa/2337'),
      (2351, '2023-08-05'::date, 'YNEPF Novice', 'yne_named', 'https://www.openipf.org/m/epa/2351'),
      (2369, '2023-10-14'::date, 'October Open', 'yne_open_inferred', 'https://www.openipf.org/m/epa/2369'),
      (2372, '2023-11-04'::date, 'November Open', 'yne_open_inferred', 'https://www.openipf.org/m/epa/2372'),
      (2404, '2024-01-13'::date, 'AFK x YNE Quiet Series', 'yne_named', 'https://www.openipf.org/m/epa/2404'),
      (2406, '2024-01-20'::date, 'Northern University Championships', 'university', 'https://www.openipf.org/m/epa/2406'),
      (2408, '2024-01-27'::date, 'January Open', 'yne_open_inferred', 'https://www.openipf.org/m/epa/2408'),
      (2418, '2024-02-10'::date, 'February Open', 'yne_open_inferred', 'https://www.openipf.org/m/epa/2418'),
      (2445, '2024-04-27'::date, 'NESC Open', 'franchise', 'https://www.openipf.org/m/epa/2445'),
      (2449, '2024-05-25'::date, 'YNEPF Juniors/sub juniors', 'yne_named', 'https://www.openipf.org/m/epa/2449'),
      (2459, '2024-06-09'::date, 'Implexus Open', 'franchise', 'https://www.openipf.org/m/epa/2459'),
      (2462, '2024-08-03'::date, 'YNE Novice Competition', 'yne_named', 'https://www.openipf.org/m/epa/2462'),
      (2472, '2024-09-21'::date, 'YNE Masters', 'yne_named', 'https://www.openipf.org/m/epa/2472'),
      (2473, '2024-09-21'::date, 'YNE Bench Press Championships', 'yne_named', 'https://www.openipf.org/m/epa/2473'),
      (2487, '2024-11-02'::date, 'YNE Worlds', 'yne_named', 'https://www.openipf.org/m/epa/2487'),
      (2497, '2024-11-30'::date, 'YNE Overspill', 'yne_named', 'https://www.openipf.org/m/epa/2497'),
      (2505, '2025-02-01'::date, 'Parkhead February Open', 'franchise', 'https://www.openipf.org/m/epa/2505'),
      (2511, '2025-02-08'::date, 'Northern University Championships', 'university', 'https://www.openipf.org/m/epa/2511'),
      (2521, '2025-03-01'::date, 'March Open', 'yne_open_inferred', 'https://www.openipf.org/m/epa/2521'),
      (2535, '2025-04-12'::date, 'NESC Open', 'franchise', 'https://www.openipf.org/m/epa/2535'),
      (2546, '2025-06-07'::date, 'YNE Worlds', 'yne_named', 'https://www.openipf.org/m/epa/2546'),
      (2558, '2025-06-27'::date, 'Implexus Open', 'franchise', 'https://www.openipf.org/m/epa/2558'),
      (2560, '2025-08-09'::date, 'YNE Novice', 'yne_named', 'https://www.openipf.org/m/epa/2560'),
      (2564, '2025-09-13'::date, 'YNE Juniors Masters and Bench Only', 'yne_named', 'https://www.openipf.org/m/epa/2564'),
      (2573, '2025-10-25'::date, 'Parkhead Open', 'franchise', 'https://www.openipf.org/m/epa/2573'),
      (2582, '2025-11-15'::date, 'November Open', 'yne_open_inferred', 'https://www.openipf.org/m/epa/2582'),
      (2606, '2026-01-25'::date, 'Northern University Championships', 'university', 'https://www.openipf.org/m/epa/2606'),
      (2617, '2026-03-07'::date, 'March Open', 'yne_open_inferred', 'https://www.openipf.org/m/epa/2617'),
      (2628, '2026-04-11'::date, 'NESC Open', 'franchise', 'https://www.openipf.org/m/epa/2628'),
      (2642, '2026-06-27'::date, 'YNE Novice', 'yne_named', 'https://www.openipf.org/m/epa/2642'),
      (2651, '2026-07-25'::date, 'Implexus Open', 'franchise', 'https://www.openipf.org/m/epa/2651'),
      (2662, '2026-09-12'::date, 'YNE Masters Juniors Bench Only', 'yne_named', 'https://www.openipf.org/m/epa/2662'),
      (2671, '2026-10-24'::date, 'Parkhead Open', 'franchise', 'https://www.openipf.org/m/epa/2671'),
      (2686, '2026-11-07'::date, 'YNE Worlds', 'yne_named', 'https://www.openipf.org/m/epa/2686')
    ),
    m as (select meets.*, count(*) over (partition by meet_date) as same_day from meets),
    plan as (
      select m.*,
        (select count(*) from public.competitions c where c.kind = 'competition' and m.meet_date between c.start_date and coalesce(c.end_date, c.start_date)) as n_existing,
        (select c.id from public.competitions c where c.kind = 'competition' and m.meet_date between c.start_date and coalesce(c.end_date, c.start_date) order by c.created_at limit 1) as existing_id,
        (select c.name from public.competitions c where c.kind = 'competition' and m.meet_date between c.start_date and coalesce(c.end_date, c.start_date) order by c.created_at limit 1) as existing_name,
        (select c.openipf_url from public.competitions c where c.kind = 'competition' and m.meet_date between c.start_date and coalesce(c.end_date, c.start_date) order by c.created_at limit 1) as existing_url
      from m
    ),
    decided as (
      select plan.*,
        case
          when exists (select 1 from public.competitions c where c.openipf_url = plan.url) then 'done'
          when n_existing = 0 then 'add'
          when n_existing = 1 and same_day = 1 and coalesce(existing_url, '') = '' then 'link'
          when n_existing = 1 and same_day = 1 then 'other_link'
          else 'check'
        end as action
      from plan
    )
  select * from decided order by meet_date, meet_id
  loop
    if r.action = 'add' then
      insert into public.competitions (name, start_date, openipf_url, kind, published, is_franchise, is_university)
        values (r.name, r.meet_date, r.url, 'competition', true, r.category = 'franchise', r.category = 'university');
      added := added + 1;
    elsif r.action = 'link' then
      update public.competitions set openipf_url = r.url where id = r.existing_id and openipf_url = '';
      linked := linked + 1;
    else
      skipped := skipped + 1;
    end if;
  end loop;
  raise notice 'Added %, linked %, left alone %', added, linked, skipped;
end $$;

-- How it went: how many of the 82 meets are now on the calendar with their results link.
select count(*) as "meets with a results link on the calendar", 82 as "meets in the list"
from public.competitions
where openipf_url in (select 'https://www.openipf.org/m/epa/' || x from unnest(array[1509,1517,1649,1622,1642,1648,1645,1644,1647,1643,1713,1731,1714,1735,1734,1732,1733,1803,1807,1823,1826,1839,1851,1854,1902,1910,1935,1927,1936,1942,1950,1956,2001,2007,2105,2111,2120,2142,2204,2212,2229,2236,2242,2255,2307,2305,2322,2333,2337,2351,2369,2372,2404,2406,2408,2418,2445,2449,2459,2462,2472,2473,2487,2497,2505,2511,2521,2535,2546,2558,2560,2564,2573,2582,2606,2617,2628,2642,2651,2662,2671,2686]) as x);
