-- =====================================================================
--  نظام مركز الكتاب — تحديثات الإصدار 2.5.0
--  شغّله في Supabase -> SQL Editor لتفعيل:
--  1) حذف المسابقة بشكل كامل (من المعلم/المشرف) مع جميع نقاطها وبياناتها
--  2) أرشفة المسابقات المنتهية وإخفائها عن الطلاب
--  آمن ويمكن تكراره (CREATE OR REPLACE).
-- =====================================================================

create or replace function public._comp_clean_settings(p jsonb) returns jsonb
language plpgsql stable set search_path = public, extensions, pg_temp as $$
declare d jsonb := public._comp_default_settings(); o jsonb; items jsonb := '[]'::jsonb; it jsonb; tz text;
begin
  o := d;
  if p is null or jsonb_typeof(p) <> 'object' then return o; end if;
  if (p ->> 'show_ranking') in ('true','false') then o := o || jsonb_build_object('show_ranking', (p ->> 'show_ranking')::boolean); end if;
  if (p ->> 'show_scores')  in ('true','false') then o := o || jsonb_build_object('show_scores',  (p ->> 'show_scores')::boolean); end if;
  if (p ->> 'levels')       in ('true','false') then o := o || jsonb_build_object('levels',       (p ->> 'levels')::boolean); end if;
  if (p ->> 'archived')     in ('true','false') then o := o || jsonb_build_object('archived',     (p ->> 'archived')::boolean); end if;
  if (p ->> 'bonus_weekly_cap') ~ '^[0-9]+(\.[0-9]+)?$' then
    o := o || jsonb_build_object('bonus_weekly_cap', least((p ->> 'bonus_weekly_cap')::numeric, 100));
  end if;
  tz := nullif(p ->> 'tz', '');
  if tz is not null then
    begin perform now() at time zone tz; o := o || jsonb_build_object('tz', tz);
    exception when others then null; end;
  end if;
  if jsonb_typeof(p -> 'bonus_items') = 'array' then
    for it in select * from jsonb_array_elements(p -> 'bonus_items') loop
      if length(btrim(coalesce(it ->> 'name', ''))) > 0 and (it ->> 'points') ~ '^[0-9]+(\.[0-9]+)?$' then
        items := items || jsonb_build_object('name', left(btrim(it ->> 'name'), 60), 'points', least((it ->> 'points')::numeric, 20));
      end if;
    end loop;
    o := o || jsonb_build_object('bonus_items', items);
  end if;
  return o;
end $$;

create or replace function public.comp_list(p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare c public.users; st public.students; rows jsonb;
begin
  c := public._app_auth(p_token);
  if c.id is null then return jsonb_build_object('ok', false, 'error', 'auth'); end if;
  if c.role::text = 'student' then
    st := public._app_student_of(c);
    if st.id is null then return jsonb_build_object('ok', true, 'rows', '[]'::jsonb); end if;
    select coalesce(jsonb_agg(public._comp_row_json(k, c) order by
             case public._comp_state(k) when 'running' then 0 when 'upcoming' then 1 when 'paused' then 2 else 4 end, k.start_date desc), '[]'::jsonb)
      into rows from public.competitions k
     where k.status <> 'draft'
       and coalesce((k.settings ->> 'archived')::boolean, false) = false
       and exists (select 1 from public.competition_participants p
                    where p.competition_id = k.id and p.student_id = st.id::text and p.status = 'active');
    return jsonb_build_object('ok', true, 'rows', rows);
  end if;
  if not public._comp_staff_ok(c) then return jsonb_build_object('ok', false, 'error', 'forbidden'); end if;
  select coalesce(jsonb_agg(public._comp_row_json(k, c) order by
           case public._comp_state(k) when 'running' then 0 when 'upcoming' then 1 when 'paused' then 2 when 'draft' then 3 else 4 end, k.start_date desc), '[]'::jsonb)
    into rows from public.competitions k
   where public._comp_view_ok(c, k);
  return jsonb_build_object('ok', true, 'rows', rows);
end $$;

create or replace function public.comp_set_status(p_token text, p_id text, p_status text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare c public.users; k public.competitions; o public.competitions; v_state text;
begin
  c := public._app_auth(p_token);
  if c.id is null then return jsonb_build_object('ok', false, 'error', 'auth'); end if;
  select * into k from public.competitions where id::text = p_id;
  if k.id is null then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  if not public._comp_manage_ok(c, k) then return jsonb_build_object('ok', false, 'error', 'forbidden'); end if;
  v_state := public._comp_state(k);
  if p_status not in ('active', 'paused', 'ended', 'reopen', 'archive', 'unarchive') then return jsonb_build_object('ok', false, 'error', 'bad_status'); end if;
  if p_status in ('archive', 'unarchive') then
    if v_state <> 'ended' then return jsonb_build_object('ok', false, 'error', 'bad_status'); end if;
    update public.competitions
       set settings = jsonb_set(coalesce(settings, '{}'::jsonb), '{archived}', to_jsonb(p_status = 'archive'), true),
           updated_at = now()
     where id = k.id;
    return jsonb_build_object('ok', true);
  end if;
  if p_status = 'reopen' then
    if c.role::text = 'teacher' or v_state <> 'ended' then return jsonb_build_object('ok', false, 'error', 'forbidden'); end if;
    if k.end_date < public._comp_today(k.settings) then return jsonb_build_object('ok', false, 'error', 'past_end'); end if;
    update public.competitions set status = 'paused', ended_at = null, updated_at = now() where id = k.id;
    return jsonb_build_object('ok', true);
  end if;
  if v_state = 'ended' then return jsonb_build_object('ok', false, 'error', 'locked'); end if;
  if p_status = 'active' then
    if not exists (select 1 from public.competition_participants p where p.competition_id = k.id and p.status = 'active') then
      return jsonb_build_object('ok', false, 'error', 'no_participants');
    end if;
    select * into o from public.competitions x
     where x.id <> k.id and x.center_id = k.center_id and x.status in ('active', 'paused')
       and x.halaqa_ids && k.halaqa_ids and x.start_date <= k.end_date and x.end_date >= k.start_date
       and public._comp_state(x) <> 'ended' limit 1;
    if o.id is not null then return jsonb_build_object('ok', false, 'error', 'overlap', 'name', o.name); end if;
  end if;
  update public.competitions set status = p_status, updated_at = now(),
         ended_at = case when p_status = 'ended' then now() else ended_at end where id = k.id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.comp_delete(p_token text, p_id text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare c public.users; k public.competitions;
begin
  c := public._app_auth(p_token);
  if c.id is null then return jsonb_build_object('ok', false, 'error', 'auth'); end if;
  select * into k from public.competitions where id::text = p_id;
  if k.id is null then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  if not public._comp_manage_ok(c, k) then return jsonb_build_object('ok', false, 'error', 'forbidden'); end if;
  delete from public.competition_scores where competition_id = k.id;
  delete from public.competitions where id = k.id;
  return jsonb_build_object('ok', true);
end $$;

notify pgrst, 'reload schema';
select 'تم تحديث دوال 2.5.0 بنجاح ✅' as status;
