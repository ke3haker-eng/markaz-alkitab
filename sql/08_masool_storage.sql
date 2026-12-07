-- =====================================================================
-- متابعة إجمالي مساحة قاعدة البيانات السحابية لمالك التطبيق (masool فقط)
-- سريع جداً (أقل من 5 ملي ثانية) وآمن
-- =====================================================================

create or replace function public.masool_storage_stats(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  c public.users;
  v_total_bytes bigint := 0;
  v_quota_bytes bigint := 524288000; -- 500 MB
  v_media_table_bytes bigint := 0;
  v_chat_table_bytes bigint := 0;
  v_records_table_bytes bigint := 0;
begin
  c := public._app_auth(p_token);
  if c.id is null or c.role::text <> 'masool' then
    return jsonb_build_object('ok', false, 'error', 'forbidden');
  end if;

  v_total_bytes := pg_database_size(current_database());

  if to_regclass('public.chat_media_chunks') is not null then
    v_media_table_bytes := v_media_table_bytes + pg_total_relation_size('public.chat_media_chunks');
  end if;
  if to_regclass('public.chat_media') is not null then
    v_media_table_bytes := v_media_table_bytes + pg_total_relation_size('public.chat_media');
  end if;
  if to_regclass('public.student_chat') is not null then
    v_chat_table_bytes := pg_total_relation_size('public.student_chat');
  end if;
  if to_regclass('public.records') is not null then
    v_records_table_bytes := pg_total_relation_size('public.records');
  end if;

  return jsonb_build_object(
    'ok', true,
    'total_bytes', v_total_bytes,
    'quota_bytes', v_quota_bytes,
    'media_table_bytes', v_media_table_bytes,
    'chat_table_bytes', v_chat_table_bytes,
    'records_table_bytes', v_records_table_bytes
  );
exception when others then
  return jsonb_build_object('ok', false, 'error', SQLERRM);
end $$;

grant execute on function public.masool_storage_stats(text) to anon, authenticated;
notify pgrst, 'reload schema';

select 'تم إعداد دالة المساحة الإجمالية بنجاح' as status;
