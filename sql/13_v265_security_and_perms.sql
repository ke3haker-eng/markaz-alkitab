-- =====================================================================
-- 13_v265_security_and_perms.sql
-- الدفعة الأولى: إصلاحات أمنية + صلاحيات + إصلاح تريجر النقاط التلقائية
-- ملاحظة: تم الإبقاء على الحد الأدنى لكلمة المرور (4 أحرف) كما طلب المستخدم.
-- =====================================================================

begin;

-- 1) إصلاح _app_can_manage:
--    - إعادة تقييد الموظف (employee) بنطاق حلقته الواحدة عندما c.halaqa_id is not null
--    - إزالة شرط (or not exists ...) من فرع المعلم حتى يدير فقط طلاب حلقته الفعلية
create or replace function public._app_can_manage(c public.users, t public.users) returns boolean
language plpgsql stable set search_path = public, extensions, pg_temp as $$
begin
  if c.id = t.id then return true; end if;
  if c.role::text = 'masool' then return t.role::text <> 'masool'; end if;
  if c.center_id::text is distinct from t.center_id::text then return false; end if;
  if c.role::text = 'supervisor' then return t.role::text in ('teacher','student','employee'); end if;
  if c.role::text = 'employee' then
    if c.halaqa_id is not null then
      return (t.role::text = 'student' and public._app_can(c, 'students')
              and exists (select 1 from public.students s
                           where s.user_id::text = t.id::text
                             and s.halaqa_id::text = c.halaqa_id::text))
          or (t.role::text = 'teacher' and public._app_can(c, 'halaqat')
              and t.halaqa_id::text = c.halaqa_id::text);
    end if;
    return (t.role::text = 'teacher' and public._app_can(c, 'halaqat'))
        or (t.role::text = 'student' and public._app_can(c, 'students'));
  end if;
  if c.role::text = 'teacher' then
    return t.role::text = 'student' and c.halaqa_id is not null
       and exists (select 1 from public.students s
                    where s.user_id::text = t.id::text
                      and s.halaqa_id::text = c.halaqa_id::text);
  end if;
  return false;
end $$;

-- 2) سحب صلاحية UPDATE المباشرة عن public.centers وإنشاء RPC محمية لقائمة المراكز
revoke update on table public.centers from anon, authenticated;

create or replace function public.app_masool_list_centers(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  c public.users;
  v_rows jsonb;
begin
  c := public._app_auth(p_token);
  if c.id is null or c.role::text <> 'masool' then
    return jsonb_build_object('ok', false, 'error', 'forbidden');
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', x.id,
    'name', x.name,
    'manager_name', x.manager_name,
    'status', x.status,
    'created_at', x.created_at
  ) order by x.created_at desc), '[]'::jsonb)
  into v_rows
  from public.centers x;
  return jsonb_build_object('ok', true, 'rows', v_rows);
end $$;

-- 3) منع الطلاب من الكتابة في سجل التدقيق app_audit_add
create or replace function public.app_audit_add(
  p_token text, p_action text, p_entity text, p_entity_id text,
  p_entity_name text, p_details jsonb default '{}'::jsonb
)
returns jsonb language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare c public.users; d jsonb := coalesce(p_details, '{}'::jsonb);
begin
  c := public._app_auth(p_token);
  if c.id is null or c.center_id is null then return jsonb_build_object('ok', false); end if;
  if c.role::text = 'student' then return jsonb_build_object('ok', false, 'error', 'forbidden'); end if;
  if length(d::text) > 4000 then d := jsonb_build_object('truncated', true); end if;
  insert into public.audit_log (center_id, actor_id, actor_name, actor_role, action, entity, entity_id, entity_name, details)
  values (c.center_id, c.id::text, coalesce(c.full_name, c.username), c.role::text,
          left(coalesce(p_action,''), 64), left(coalesce(p_entity,''), 64),
          left(coalesce(p_entity_id,''), 128), left(coalesce(p_entity_name,''), 160), d);
  return jsonb_build_object('ok', true);
end $$;

-- 4) نسخة موثّقة من app_fcm_unregister (تحذف فقط رمز المستخدم صاحب الجلسة)
create or replace function public.app_fcm_unregister(p_token text, p_fcm_token text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare c public.users;
begin
  c := public._app_auth(p_token);
  if c.id is null then return jsonb_build_object('ok', false, 'error', 'auth'); end if;
  delete from public.fcm_tokens
   where fcm_token = btrim(coalesce(p_fcm_token, ''))
     and user_id = c.id::text;
  return jsonb_build_object('ok', true);
end $$;

-- 5) إصلاح تريجر النقاط التلقائية للواجب:
--    - يضيف النقاط الثابتة (fixed) فوراً عند تسليم الطالب (AFTER INSERT)
--    - يضيف نقاط الدرجة (score) عند توفر درجة > 0 (INSERT أو UPDATE OF score)
--    - يستخدم توقيت Asia/Gaza بدلاً من current_date لتفادي فرق التوقيت UTC
--    - يمنع التكرار داخل نفس المسابقة (competition_id = v_comp_id)
--    - يسجّل سبب التخطي بـ raise warning بدلاً من ابتلاعه بصمت تام
create or replace function public.trg_asg_sub_auto_points()
returns trigger
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_asg record;
  v_pts numeric;
  v_comp_id uuid;
  v_cat_id uuid;
  v_mode text;
  v_fixed numeric;
  v_week int;
  v_start date;
  v_today date;
  v_tag text;
begin
  select a.id, a.title, a.halaqa_id, a.settings
  into v_asg
  from public.assignments a
  where a.id = new.assignment_id;

  if not found then
    return new;
  end if;

  if coalesce((v_asg.settings->>'auto_pts')::boolean, false) is not true then
    return new;
  end if;

  v_mode := coalesce(v_asg.settings->>'auto_pts_mode', 'fixed');
  v_fixed := coalesce((v_asg.settings->>'auto_pts_fixed')::numeric, 5);
  if v_mode = 'score' then
    v_pts := coalesce(new.score, 0);
  else
    v_pts := greatest(0, v_fixed);
  end if;

  if v_pts <= 0 then
    return new;
  end if;

  -- حد أقصى أمان للعملية الواحدة
  v_pts := least(v_pts, 100);
  v_today := coalesce((now() at time zone 'Asia/Gaza')::date, current_date);

  -- اختيار أحدث مسابقة نشطة يشارك فيها الطالب
  select c.id, c.start_date
  into v_comp_id, v_start
  from public.competitions c
  where c.status = 'active'
    and v_today between c.start_date and c.end_date
    and exists (
      select 1 from public.competition_participants p
      where p.competition_id = c.id
        and p.student_id = new.student_id
        and p.status = 'active'
    )
  order by c.start_date desc
  limit 1;

  if v_comp_id is null then
    raise warning 'auto_pts skipped: no active competition for student % (date %)', new.student_id, v_today;
    return new;
  end if;

  -- معرّف فريد داخل نفس المسابقة لمنع صرف النقاط مرتين لنفس الطالب والواجب
  v_tag := '[asg:' || new.assignment_id::text || ']';
  if exists (
    select 1 from public.competition_scores s
    where s.competition_id = v_comp_id
      and s.student_id = new.student_id
      and not s.voided
      and s.reason like ('%' || v_tag || '%')
  ) then
    return new;
  end if;

  -- اختيار مجال المكافآت الإضافية أولاً، أو أول مجال فعّال
  select g.id into v_cat_id
  from public.competition_categories g
  where g.competition_id = v_comp_id and g.is_active = true
  order by (case when g.kind = 'bonus' then 0 else 1 end), g.sort_order
  limit 1;

  if v_cat_id is null then
    raise warning 'auto_pts skipped: no active category in competition %', v_comp_id;
    return new;
  end if;

  v_week := greatest(1, floor((v_today - v_start) / 7.0)::int + 1);

  insert into public.competition_scores (
    competition_id, student_id, category_id, points, entry_type,
    week_number, evaluation_date, reason, created_by_name
  ) values (
    v_comp_id, new.student_id, v_cat_id, round(v_pts, 2), 'bonus',
    v_week, v_today,
    'نقاط واجب تلقائية: ' || coalesce(v_asg.title, '') || ' ' || v_tag,
    'تلقائي (الواجب)'
  );

  return new;
exception when others then
  raise warning 'trg_asg_sub_auto_points error: %', sqlerrm;
  return new;
end;
$$;

drop trigger if exists asg_sub_auto_points_trg on public.assignment_submissions;
create trigger asg_sub_auto_points_trg
after insert or update of score, submitted_at on public.assignment_submissions
for each row execute function public.trg_asg_sub_auto_points();

-- 6) سحب صلاحية EXECUTE الافتراضية من PUBLIC عن الدوال الداخلية والترجرز
revoke execute on function public._app_can_manage(public.users, public.users) from public, anon, authenticated;
revoke execute on function public.trg_asg_sub_auto_points() from public, anon, authenticated;

-- منح EXECUTE لدوال الواجهة صراحةً لـ anon, authenticated فقط
revoke execute on function public.app_masool_list_centers(text) from public;
grant execute on function public.app_masool_list_centers(text) to anon, authenticated;

revoke execute on function public.app_fcm_unregister(text, text) from public;
grant execute on function public.app_fcm_unregister(text, text) to anon, authenticated;

notify pgrst, 'reload schema';

commit;

-- =====================================================================
-- خطوات تحقق اختيارية (معلّقة):
-- 1) بعد التأكد من نشر الواجهة الجديدة (v2.6.5) وعمل لوحة المسؤول عبر RPC:
--    revoke select on table public.centers from anon, authenticated;
-- 2) بعد تحديث تطبيق الأندرويد لإرسال p_token عند تسجيل الخروج:
--    revoke execute on function public.app_fcm_unregister(text) from public, anon, authenticated;
-- 3) للتحقق من وجود التريجر:
--    select tgname from pg_trigger where tgname = 'asg_sub_auto_points_trg';
-- =====================================================================
