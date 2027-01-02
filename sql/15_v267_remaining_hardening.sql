-- =====================================================================
-- 15_v267_remaining_hardening.sql
-- الدفعة الثالثة: تحصين _comp_sync_parts وchat2_get وصلاحيات التنفيذ
-- آمن تماماً ولا يحذف أي بيانات تاريخية أو نقاط سابقة
-- =====================================================================

begin;

-- 1) منع تصفير جميع المشاركين عند وصول مصفوفة فارغة [] ووضع حد أقصى (500 مشارك)
create or replace function public._comp_sync_parts(k public.competitions, parts jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  it jsonb;
  sid text;
  s public.students;
  lv text;
  keep text[] := '{}';
  v_len int;
begin
  if jsonb_typeof(parts) <> 'array' then
    return jsonb_build_object('ok', false, 'error', 'bad_participants');
  end if;

  v_len := jsonb_array_length(parts);
  if v_len = 0 then
    return jsonb_build_object('ok', false, 'error', 'empty_participants');
  end if;
  if v_len > 500 then
    return jsonb_build_object('ok', false, 'error', 'too_many_participants');
  end if;

  for it in select * from jsonb_array_elements(parts) loop
    sid := it ->> 'student_id';
    select * into s from public.students st
     where st.id::text = sid and st.halaqa_id::text = any (k.halaqa_ids);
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

  if coalesce(array_length(keep, 1), 0) = 0 then
    return jsonb_build_object('ok', false, 'error', 'no_valid_participants');
  end if;

  delete from public.competition_participants p
   where p.competition_id = k.id
     and p.student_id <> all (keep)
     and not exists (
       select 1 from public.competition_scores sc
        where sc.competition_id = k.id and sc.student_id = p.student_id
     );

  update public.competition_participants p
     set status = 'removed'
   where p.competition_id = k.id
     and p.student_id <> all (keep);

  return null;
end $$;

-- 2) تحصين chat2_get: التحقق من مركز الرسالة المقتبسة وعدم إرجاع تفاعلات الرسائل المحذوفة
create or replace function public.chat2_get(
  p_token text,
  p_key text,
  p_limit int default 150
) returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  c public.users;
  ctx jsonb;
  me text;
  sid text;
  gid uuid;
  cl timestamptz;
  rows jsonb;
  mx bigint;
begin
  c := public._app_auth(p_token);
  if c.id is null then return jsonb_build_object('ok', false, 'error', 'auth'); end if;
  ctx := public._chat2_ctx(c, p_key);
  if ctx is null then return jsonb_build_object('ok', false, 'error', 'forbidden'); end if;
  me := c.id::text; sid := ctx ->> 'student_id'; gid := nullif(ctx ->> 'group_id', '')::uuid;
  select r.cleared_at into cl from public.chat_reads r where r.user_id = me and r.thread_key = p_key;

  select coalesce(jsonb_agg(to_jsonb(q) order by q.id), '[]'::jsonb) into rows from (
    select m.id, m.sender_role, m.sender_name, (m.sender_id = me) as mine, m.kind,
           case when m.deleted_at is null then m.body else '' end as body,
           case when m.deleted_at is null then m.media_id else null end as media_id,
           m.reply_to, m.created_at, m.edited_at, (m.deleted_at is not null) as deleted,
           (select jsonb_build_object('id', r.id, 'sender_name', r.sender_name, 'kind', r.kind, 'deleted', r.deleted_at is not null,
                   'body', left(case when r.deleted_at is null then r.body else '' end, 80))
              from public.student_chat r
             where r.id = m.reply_to and r.center_id = m.center_id) as reply,
           case when m.media_id is not null and m.deleted_at is null then
             (select jsonb_build_object('kind', x.kind, 'mime', x.mime, 'name', x.name, 'size', x.size, 'chunks', x.chunks)
                from public.chat_media x where x.id = m.media_id) end as media,
           case when m.deleted_at is not null then '{}'::jsonb else coalesce(
             (select jsonb_object_agg(rc.emoji, rc.cnt)
                from (select emoji, count(*)::int as cnt from public.student_chat_reactions where msg_id = m.id group by emoji) rc),
             '{}'::jsonb
           ) end as reactions,
           case when m.deleted_at is not null then '[]'::jsonb else coalesce(
             (select jsonb_agg(r2.emoji) from public.student_chat_reactions r2 where r2.msg_id = m.id and r2.user_id = me),
             '[]'::jsonb
           ) end as my_reactions
      from public.student_chat m
     where ((gid is null and m.student_id = sid and m.group_id is null) or (gid is not null and m.group_id = gid))
       and (cl is null or m.created_at > cl)
     order by m.id desc limit least(greatest(coalesce(p_limit, 150), 1), 300)
  ) q;

  select max(m.id) into mx from public.student_chat m
   where (gid is null and m.student_id = sid and m.group_id is null) or (gid is not null and m.group_id = gid);
  insert into public.chat_reads (user_id, thread_key, last_id) values (me, p_key, coalesce(mx, 0))
  on conflict (user_id, thread_key) do update set last_id = greatest(public.chat_reads.last_id, excluded.last_id);
  if gid is null then
    update public.student_chat set read_at = now() where student_id = sid and group_id is null and read_at is null and sender_id is distinct from me;
  end if;

  return jsonb_build_object('ok', true, 'messages', rows, 'last_id', coalesce(mx, 0));
end $$;

-- 3) سحب صلاحيات EXECUTE الافتراضية من PUBLIC
revoke execute on function public._comp_sync_parts(public.competitions, jsonb) from public, anon, authenticated;
revoke execute on function public.chat2_get(text, text, int) from public;
grant execute on function public.chat2_get(text, text, int) to anon, authenticated;

notify pgrst, 'reload schema';
commit;
