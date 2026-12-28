-- =====================================================================
-- 10_fix_comp_sync_parts.sql — إصلاح خطأ student_not_found عند تعديل المسابقة
-- آمن تماماً ولا يحذف أي نقاط أو بيانات تاريخية
-- =====================================================================

create or replace function public._comp_sync_parts(k public.competitions, parts jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  it jsonb;
  sid text;
  s public.students;
  lv text;
  keep text[] := '{}';
begin
  if jsonb_typeof(parts) <> 'array' then
    return jsonb_build_object('ok', false, 'error', 'bad_participants');
  end if;

  for it in select * from jsonb_array_elements(parts) loop
    sid := it ->> 'student_id';
    select * into s from public.students st
     where st.id::text = sid and st.halaqa_id::text = any (k.halaqa_ids);

    -- إذا حُذف الطالب من الحلقة أو لم يعد موجوداً، لا نُوقف حفظ تعديلات المسابقة
    if s.id is null then
      continue;
    end if;

    lv := case when it ->> 'level' in ('مبتدئ','متوسط','متقدم') then it ->> 'level' else 'متوسط' end;
    insert into public.competition_participants (competition_id, student_id, halaqa_id, level, target_note, status)
    values (k.id, s.id::text, s.halaqa_id::text, lv, nullif(left(btrim(coalesce(it ->> 'target_note', '')), 200), ''), 'active')
    on conflict (competition_id, student_id) do update
       set level = excluded.level,
           target_note = excluded.target_note,
           halaqa_id = excluded.halaqa_id,
           status = 'active';
    keep := keep || s.id::text;
  end loop;

  -- حذف المشاركين غير الموجودين إذا لم تكن لهم نقاط سابقة
  delete from public.competition_participants p
   where p.competition_id = k.id
     and p.student_id <> all (keep)
     and not exists (
       select 1 from public.competition_scores sc
        where sc.competition_id = k.id and sc.student_id = p.student_id
     );

  -- إبقاء من لهم نقاط سابقة بحالة removed حتى لا تضيع درجاتهم التاريخية
  update public.competition_participants p
     set status = 'removed'
   where p.competition_id = k.id
     and p.student_id <> all (keep);

  return null;
end $$;

notify pgrst, 'reload schema';
select 'تم إصلاح مزامنة المشاركين في المسابقة بنجاح ✅' as status;
