-- =====================================================================
-- 09_fcm_push.sql — جدول ودوال إشعارات Firebase FCM الفورية
-- آمن تماماً ولا يعدل أي جدول حالي
-- =====================================================================

create table if not exists public.app_fcm_tokens (
  token text primary key,
  user_id text not null,
  student_id text,
  center_id text,
  role text not null,
  halaqa_id text,
  platform text not null default 'android',
  updated_at timestamptz not null default now()
);

create index if not exists app_fcm_tokens_user_idx on public.app_fcm_tokens (user_id);
create index if not exists app_fcm_tokens_student_idx on public.app_fcm_tokens (student_id);
create index if not exists app_fcm_tokens_center_idx on public.app_fcm_tokens (center_id, halaqa_id);

alter table public.app_fcm_tokens enable row level security;

create or replace function public.app_fcm_register(
  p_token text,
  p_fcm_token text,
  p_platform text default 'android'
) returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  c public.users;
  st public.students;
  v_halaqa text;
  v_student text;
  v_fcm text := btrim(coalesce(p_fcm_token, ''));
begin
  c := public._app_auth(p_token);
  if c.id is null then
    return jsonb_build_object('ok', false, 'error', 'auth');
  end if;
  if length(v_fcm) < 20 then
    return jsonb_build_object('ok', false, 'error', 'bad_token');
  end if;

  v_halaqa := nullif(c.halaqa_id::text, '');
  if c.role::text = 'student' then
    st := public._app_student_of(c);
    if st.id is not null then
      v_student := st.id::text;
      if v_halaqa is null then
        v_halaqa := nullif(st.halaqa_id::text, '');
      end if;
    end if;
  end if;

  insert into public.app_fcm_tokens (token, user_id, student_id, center_id, role, halaqa_id, platform, updated_at)
  values (
    v_fcm,
    c.id::text,
    v_student,
    c.center_id::text,
    c.role::text,
    v_halaqa,
    coalesce(nullif(btrim(p_platform), ''), 'android'),
    now()
  )
  on conflict (token) do update set
    user_id = excluded.user_id,
    student_id = excluded.student_id,
    center_id = excluded.center_id,
    role = excluded.role,
    halaqa_id = excluded.halaqa_id,
    platform = excluded.platform,
    updated_at = now();

  return jsonb_build_object('ok', true);
end $$;

create or replace function public.app_fcm_unregister(
  p_fcm_token text
) returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
begin
  delete from public.app_fcm_tokens where token = btrim(coalesce(p_fcm_token, ''));
  return jsonb_build_object('ok', true);
end $$;

revoke all on table public.app_fcm_tokens from public, anon, authenticated;
grant execute on function public.app_fcm_register(text, text, text) to anon, authenticated;
grant execute on function public.app_fcm_unregister(text) to anon, authenticated;

notify pgrst, 'reload schema';
select 'تم إعداد جدول ودوال إشعارات FCM بنجاح ✅' as status;
