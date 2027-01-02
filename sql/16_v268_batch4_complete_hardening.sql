-- =====================================================================
-- 16_v268_batch4_complete_hardening.sql
-- الدفعة الرابعة: استكمال سحب EXECUTE الافتراضي من PUBLIC
-- عن جميع الدوال الداخلية ودوال الواجهة المتبقية بأمان
-- =====================================================================

begin;

-- 1) سحب EXECUTE من PUBLIC/anon/authenticated عن الدوال الداخلية
do $$
begin
  revoke execute on function public._comp_clean_settings(jsonb) from public, anon, authenticated;
exception when undefined_function then null;
end $$;

-- 2) سحب EXECUTE من PUBLIC ومنحه صراحةً لـ anon, authenticated فقط لدوال الواجهة
do $$
declare
  v_sig text;
  v_rpcs text[] := array[
    'public.comp_list(text)',
    'public.comp_set_status(text, text, text)',
    'public.comp_delete(text, text)',
    'public.chat2_react(text, bigint, text)',
    'public.app_fcm_register(text, text, text)'
  ];
begin
  foreach v_sig in array v_rpcs loop
    begin
      execute 'revoke execute on function ' || v_sig || ' from public';
      execute 'grant execute on function ' || v_sig || ' to anon, authenticated';
    exception when undefined_function then null;
    end;
  end loop;
end $$;

notify pgrst, 'reload schema';
commit;

-- =====================================================================
-- تحقق سريع (معلّق - قراءة فقط):
-- select routine_name, grantee, privilege_type
-- from information_schema.routine_privileges
-- where routine_schema = 'public' and grantee = 'PUBLIC'
--   and routine_name in ('_app_can_manage','_comp_clean_settings','_comp_sync_parts','trg_asg_sub_auto_points');
-- =====================================================================
