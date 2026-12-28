-- v2.6.0 (اختياري): إضافة نقاط المسابقة تلقائياً عند تسليم الطالب للواجب
-- متوافق 100% مع جدول public.competition_scores الفعلي في قاعدة البيانات

create or replace function public.trg_asg_sub_auto_points()
returns trigger
language plpgsql
security definer
set search_path = public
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

  -- معرّف فريد داخل السبب لمنع صرف النقاط مرتين لنفس الطالب والواجب
  v_tag := '[asg:' || new.assignment_id::text || ']';
  if exists (
    select 1 from public.competition_scores s
    where s.student_id = new.student_id
      and not s.voided
      and s.reason like ('%' || v_tag || '%')
  ) then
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

  -- اختيار أحدث مسابقة نشطة يشارك فيها الطالب
  select c.id, c.start_date
  into v_comp_id, v_start
  from public.competitions c
  where c.status = 'active'
    and current_date between c.start_date and c.end_date
    and exists (
      select 1 from public.competition_participants p
      where p.competition_id = c.id
        and p.student_id = new.student_id
        and p.status = 'active'
    )
  order by c.start_date desc
  limit 1;

  if v_comp_id is null then
    return new;
  end if;

  -- اختيار مجال المكافآت الإضافية أولاً، أو أول مجال فعّال
  select g.id into v_cat_id
  from public.competition_categories g
  where g.competition_id = v_comp_id and g.is_active = true
  order by (case when g.kind = 'bonus' then 0 else 1 end), g.sort_order
  limit 1;

  if v_cat_id is null then
    return new;
  end if;

  v_week := greatest(1, floor((current_date - v_start) / 7.0)::int + 1);

  insert into public.competition_scores (
    competition_id, student_id, category_id, points, entry_type,
    week_number, evaluation_date, reason, created_by_name
  ) values (
    v_comp_id, new.student_id, v_cat_id, v_pts, 'bonus',
    v_week, current_date,
    'نقاط واجب تلقائية: ' || coalesce(v_asg.title, '') || ' ' || v_tag,
    'تلقائي (الواجب)'
  );

  return new;
exception when others then
  return new;
end;
$$;

drop trigger if exists asg_sub_auto_points_trg on public.assignment_submissions;
create trigger asg_sub_auto_points_trg
after insert or update of score on public.assignment_submissions
for each row execute function public.trg_asg_sub_auto_points();
