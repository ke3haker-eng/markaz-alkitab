-- =====================================================================
-- 12_v264_student_transfer_and_perms.sql
-- إصلاح صلاحيات المعلم عند تعديل بيانات دخول طالب منقول من حلقة سابقة
-- آمن تماماً ولا يحذف أي سجلات تسميع أو حضور سابقة
-- =====================================================================

-- 1) تحديث دالة التحقق من الصلاحيات _app_can_manage:
-- يسمح للمعلم بإدارة حساب الطالب طالما الطالب مسجل في حلقته الحالية،
-- حتى لو كان للطالب سجل تاريخي قديم في حلقة سابقة.
create or replace function public._app_can_manage(c public.users, t public.users) returns boolean
language plpgsql stable set search_path = public, extensions, pg_temp as $$
begin
  if c.id = t.id then return true; end if;
  if c.role::text = 'masool' then return t.role::text <> 'masool'; end if;
  if c.center_id::text is distinct from t.center_id::text then return false; end if;
  if c.role::text = 'supervisor' then return t.role::text in ('teacher','student','employee'); end if;
  if c.role::text = 'employee' then
    return (t.role::text = 'teacher' and public._app_can(c, 'halaqat'))
        or (t.role::text = 'student' and public._app_can(c, 'students'));
  end if;
  if c.role::text = 'teacher' then
    -- المعلم يدير حساب أي طالب مرتبط بحلقته الحالية (أو حساب طالب جديد لم يُربط بأي صف بعد)
    return t.role::text = 'student' and c.halaqa_id is not null
       and (
         exists (
           select 1 from public.students s
            where s.user_id::text = t.id::text
              and s.halaqa_id::text = c.halaqa_id::text
         )
         or not exists (
           select 1 from public.students s
            where s.user_id::text = t.id::text
         )
       );
  end if;
  return false;
end $$;

-- 2) استعلام تشخيصي (قراءة فقط): لمعرفة أي طلاب لديهم أكثر من صف بنفس user_id أو username_cache
select s.user_id,
       count(*) as rows_count,
       array_agg(s.id order by s.created_at desc) as student_ids,
       array_agg(s.halaqa_id order by s.created_at desc) as halaqa_ids,
       array_agg(s.name order by s.created_at desc) as names
from public.students s
where s.user_id is not null
group by s.user_id
having count(*) > 1;

-- 3) (اختياري) لفك ارتباط user_id عن الصفوف القديمة وإبقائه مرتبطاً بأحدث حلقة فقط
--    دون حذف أي سجلات تسميع أو حضور تاريخية:
/*
with ranked as (
  select id,
         row_number() over (partition by user_id order by created_at desc) as rn
  from public.students
  where user_id is not null
)
update public.students s
set user_id = null
from ranked r
where s.id = r.id
  and r.rn > 1;
*/
