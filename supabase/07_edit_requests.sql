-- =====================================================================
--  DentaCore Shift — التحديث 7: طلبات التعديل من الإدارة
--  الأدمن يطلب من صاحب أي حساب (عيادة، طبيب، إعلان إيجار) يعدّل بيانات أو صور،
--  وصاحب الحساب يشوف الطلب في صفحته ويدوس «عملت التعديل».
--  شغّله مرة واحدة في SQL Editor. آمن لو اتشغّل أكتر من مرة.
-- =====================================================================

create table if not exists edit_requests (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references profiles(id) on delete cascade,
  target_kind  text not null check (target_kind in ('clinic','doctor','rental')),
  target_id    uuid not null,
  message      text not null check (char_length(message) between 3 and 600),
  status       text not null default 'open' check (status in ('open','done','closed')),
  created_at   timestamptz not null default now(),
  done_at      timestamptz
);
create index if not exists edit_requests_user_idx on edit_requests (user_id, status);
create index if not exists edit_requests_target_idx on edit_requests (target_kind, target_id);

alter table edit_requests enable row level security;
drop policy if exists p_er_read on edit_requests;
create policy p_er_read on edit_requests for select to authenticated using (user_id = auth.uid() or is_admin());
drop policy if exists p_er_ins on edit_requests;
create policy p_er_ins on edit_requests for insert to authenticated with check (is_admin());
drop policy if exists p_er_upd on edit_requests;
create policy p_er_upd on edit_requests for update to authenticated using (is_admin()) with check (is_admin());
grant select, insert, update on edit_requests to authenticated;

-- صاحب الحساب: «عملت التعديل»
create or replace function public.mark_edit_done(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  update edit_requests set status = 'done', done_at = now()
   where id = p_id and user_id = auth.uid() and status = 'open';
  if not found then raise exception 'الطلب مش موجود أو اتقفل'; end if;
end $$;
revoke execute on function public.mark_edit_done(uuid) from public, anon;
grant execute on function public.mark_edit_done(uuid) to authenticated;
