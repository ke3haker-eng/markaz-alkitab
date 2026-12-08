-- =====================================================================
-- 07_chat_reactions.sql — تفاعلات الرسائل (Reactions) المتزامنة بين الطرفين
-- =====================================================================

create table if not exists public.student_chat_reactions (
  msg_id bigint not null references public.student_chat(id) on delete cascade,
  user_id text not null,
  emoji text not null check (emoji in ('love', 'like', 'laugh', 'bless', 'sad')),
  created_at timestamptz not null default now(),
  primary key (msg_id, user_id, emoji)
);

create index if not exists student_chat_reactions_msg_idx
  on public.student_chat_reactions (msg_id);

alter table public.student_chat_reactions enable row level security;
revoke all on table public.student_chat_reactions from public, anon, authenticated;

create or replace function public.chat2_react(
  p_token text,
  p_id bigint,
  p_emoji text
) returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  c public.users;
  m public.student_chat;
  tkey text;
  ctx jsonb;
  v_emoji text := btrim(coalesce(p_emoji, ''));
  v_deleted int := 0;
begin
  c := public._app_auth(p_token);
  if c.id is null then
    return jsonb_build_object('ok', false, 'error', 'auth');
  end if;
  if v_emoji not in ('love', 'like', 'laugh', 'bless', 'sad') then
    return jsonb_build_object('ok', false, 'error', 'bad_emoji');
  end if;

  select * into m from public.student_chat where id = p_id and deleted_at is null;
  if m.id is null or m.center_id <> c.center_id::text then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  tkey := case when m.group_id is not null then 'g:' || m.group_id::text else 's:' || m.student_id end;
  ctx := public._chat2_ctx(c, tkey);
  if ctx is null then
    return jsonb_build_object('ok', false, 'error', 'forbidden');
  end if;

  delete from public.student_chat_reactions
   where msg_id = p_id and user_id = c.id::text and emoji = v_emoji;
  get diagnostics v_deleted = row_count;

  if v_deleted = 0 then
    insert into public.student_chat_reactions (msg_id, user_id, emoji)
    values (p_id, c.id::text, v_emoji)
    on conflict do nothing;
  end if;

  return jsonb_build_object('ok', true, 'active', v_deleted = 0);
end $$;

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
                   'body', left(case when r.deleted_at is null then r.body else '' end, 80)) from public.student_chat r where r.id = m.reply_to) as reply,
           case when m.media_id is not null and m.deleted_at is null then
             (select jsonb_build_object('kind', x.kind, 'mime', x.mime, 'name', x.name, 'size', x.size, 'chunks', x.chunks) from public.chat_media x where x.id = m.media_id) end as media,
           coalesce(
             (select jsonb_object_agg(rc.emoji, rc.cnt)
                from (select emoji, count(*)::int as cnt from public.student_chat_reactions where msg_id = m.id group by emoji) rc),
             '{}'::jsonb
           ) as reactions,
           coalesce(
             (select jsonb_agg(r2.emoji) from public.student_chat_reactions r2 where r2.msg_id = m.id and r2.user_id = me),
             '[]'::jsonb
           ) as my_reactions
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

  return jsonb_build_object(
    'ok', true,
    'rows', rows,
    'title', ctx ->> 'title',
    'can_post', (ctx ->> 'can_post')::boolean,
    'kind', ctx ->> 'kind',
    'staff', (ctx ->> 'staff')::boolean
  );
end $$;

grant execute on function public.chat2_react(text, bigint, text) to anon, authenticated;
grant execute on function public.chat2_get(text, text, int) to anon, authenticated;

notify pgrst, 'reload schema';
select 'تم إعداد تفاعلات الدردشة المتزامنة بنجاح ✅' as status;
