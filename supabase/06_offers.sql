-- =====================================================================
--  DentaCore Shift — التحديث 6: طرق العرض
--  1) العرض بالساعات (ساعتين أو 3) أو شيفت (4 أو 5 أو 6 ساعات)
--  2) باقة شيفتات بخصم: الطبيب يحجزها كلها مرة واحدة ويدفع مرة واحدة
--  3) صاحب العيادة يعدّل الشيفت المتاح، أو يخليه «غير متاح دلوقتي»، أو يلغيه
--  شغّله مرة واحدة في SQL Editor. آمن لو اتشغّل أكتر من مرة.
-- =====================================================================

-- ---------- الجداول ----------
create table if not exists bundles (
  id            uuid primary key default gen_random_uuid(),
  clinic_id     uuid not null references clinics(id) on delete cascade,
  title         text not null check (char_length(title) between 2 and 80),
  discount_pct  int  not null default 0 check (discount_pct between 0 and 50),
  created_at    timestamptz not null default now()
);
alter table bundles enable row level security;
drop policy if exists p_bundles_read on bundles;
create policy p_bundles_read on bundles for select to authenticated using (true);

alter table shifts add column if not exists unit text not null default 'shift';
alter table shifts drop constraint if exists shifts_unit_check;
alter table shifts add constraint shifts_unit_check check (unit in ('hours','shift'));
alter table shifts add column if not exists hourly_rate int check (hourly_rate between 25 and 5000);
alter table shifts add column if not exists base_price int;
alter table shifts add column if not exists bundle_id uuid references bundles(id) on delete set null;
alter table shifts add column if not exists paused boolean not null default false;
alter table bookings add column if not exists bundle_id uuid references bundles(id) on delete set null;
create index if not exists shifts_bundle_idx on shifts (bundle_id);
create index if not exists bookings_bundle_idx on bookings (bundle_id);

-- الطبيب بيشوف الشيفت المتاح بس، مش اللي العيادة خلّته «غير متاح دلوقتي»
drop policy if exists p_shifts_read on shifts;
create policy p_shifts_read on shifts for select to authenticated
  using ((status = 'open' and not paused and shift_date >= cairo_today()
          and exists (select 1 from clinics c where c.id = shifts.clinic_id and c.status = 'verified'))
         or clinic_id = my_clinic_id() or is_admin() or doctor_has_shift(id));

-- ---------- قواعد العرض والسعر ----------
create or replace function public.check_shift_offer() returns trigger
language plpgsql security definer set search_path = public as $$
declare h numeric; disc int := 0; v_full int;
begin
  if tg_op = 'UPDATE' then
    if current_setting('app.rpc', true) = 'on' then return new; end if;
    if (new.shift_date, new.start_time, new.end_time, new.unit, new.hourly_rate, new.price, new.mode, new.percent, new.min_guarantee)
       is not distinct from
       (old.shift_date, old.start_time, old.end_time, old.unit, old.hourly_rate, old.price, old.mode, old.percent, old.min_guarantee) then
      return new;
    end if;
    if old.bundle_id is not null and not is_admin() then
      raise exception 'الشيفت ده جزء من باقة: تقدر تلغيه أو توقفه بس';
    end if;
    if new.shift_date < cairo_today() and not is_admin() then raise exception 'اليوم ده فات'; end if;
  end if;
  h := extract(epoch from (new.end_time - new.start_time)) / 3600.0;
  if new.unit = 'hours' then
    if new.mode <> 'fixed' or new.hourly_rate is null then raise exception 'العرض بالساعات لازم يبقى بسعر للساعة'; end if;
    if h not in (2, 3) then raise exception 'العرض بالساعات: ساعتين أو 3 ساعات'; end if;
    v_full := new.hourly_rate * h::int;
  else
    if h not in (4, 5, 6) then raise exception 'الشيفت: 4 أو 5 أو 6 ساعات'; end if;
    new.hourly_rate := null;
    v_full := new.price;
  end if;
  if new.mode = 'fixed' then
    if new.bundle_id is not null then select discount_pct into disc from bundles where id = new.bundle_id; end if;
    new.base_price := v_full;
    new.price := round(v_full * (100 - coalesce(disc, 0)) / 100.0);
  else
    new.base_price := null;
  end if;
  return new;
end $$;
drop trigger if exists check_shift_offer on shifts;
create trigger check_shift_offer before insert or update on shifts
  for each row execute function public.check_shift_offer();

-- صاحب العيادة: يعدّل أو يوقف أو يلغي الشيفت طول ما محدش حجزه
create or replace function public.guard_shift() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or is_admin() or current_setting('app.rpc', true) = 'on' then return new; end if;
  if old.status <> 'open' then raise exception 'الشيفت محجوز ولا يمكن تعديله'; end if;
  if new.status not in ('open','cancelled') then raise exception 'غير مسموح'; end if;
  if new.clinic_id <> old.clinic_id or new.bundle_id is distinct from old.bundle_id then raise exception 'غير مسموح'; end if;
  return new;
end $$;

-- ---------- الحجز ----------
create or replace function public.book_shift(p_shift uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare s shifts; d doctors; bid uuid; amt int;
begin
  select * into d from doctors where id = auth.uid();
  if d.id is null then raise exception 'الحجز للأطباء فقط'; end if;
  if d.status <> 'verified' then raise exception 'لازم ملفك يتوثّق الأول'; end if;
  select * into s from shifts where id = p_shift for update;
  if s.id is null or s.status <> 'open' or s.paused then raise exception 'الشيفت مش متاح'; end if;
  if s.bundle_id is not null then raise exception 'الشيفت ده جزء من باقة، احجز الباقة كلها'; end if;
  if s.shift_date < cairo_today() then raise exception 'الشيفت فات معاده'; end if;
  if exists (select 1 from bookings b join shifts x on x.id = b.shift_id
              where b.doctor_id = d.id and b.status not in ('cancelled','expired','completed')
                and x.shift_date = s.shift_date
                and x.start_time < s.end_time and s.start_time < x.end_time) then
    raise exception 'عندك حجز تاني في نفس الوقت';
  end if;
  amt := case when s.mode = 'fixed' then s.price else s.min_guarantee end;
  insert into bookings (shift_id, doctor_id, amount_due, hold_expires_at, status)
    values (s.id, d.id, amt, now() + make_interval(hours => setting_int('hold_hours')),
            case when amt = 0 then 'confirmed'::booking_status else 'pending_payment'::booking_status end)
    returning id into bid;
  perform set_config('app.rpc','on',true);
  update shifts set status = case when amt = 0 then 'booked'::shift_status else 'held'::shift_status end
   where id = s.id;
  if amt = 0 then update bookings set confirmed_at = now() where id = bid; end if;
  return bid;
end $$;

-- إنشاء باقة: شيفتات بسعر ثابت، من 2 لـ 12، بخصم من 0 لـ 50%
-- p_items: [{"shift_date":"2026-12-10","start_time":"10:00","end_time":"15:00","unit":"shift","price":600,"hourly_rate":null}]
create or replace function public.create_bundle(p_title text, p_discount int, p_items jsonb,
                                                p_includes text[] default '{}', p_notes text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare cid uuid; bid uuid; it jsonb; n int;
begin
  cid := my_clinic_id();
  if cid is null then raise exception 'للعيادات فقط'; end if;
  if not exists (select 1 from clinics where id = cid and status = 'verified') then raise exception 'لازم العيادة تتوثّق الأول'; end if;
  n := jsonb_array_length(coalesce(p_items, '[]'::jsonb));
  if n < 2 or n > 12 then raise exception 'الباقة من 2 لـ 12 شيفت'; end if;
  if coalesce(p_discount, 0) not between 0 and 50 then raise exception 'الخصم من 0 لـ 50%%'; end if;
  insert into bundles (clinic_id, title, discount_pct) values (cid, left(trim(coalesce(p_title, 'باقة شيفتات')), 80), coalesce(p_discount, 0))
    returning id into bid;
  for it in select * from jsonb_array_elements(p_items) loop
    if (it->>'shift_date')::date < cairo_today() then raise exception 'فيه يوم فات في الباقة'; end if;
    insert into shifts (clinic_id, shift_date, start_time, end_time, mode, unit, price, hourly_rate, includes, notes, bundle_id)
    values (cid, (it->>'shift_date')::date, (it->>'start_time')::time, (it->>'end_time')::time, 'fixed',
            coalesce(it->>'unit', 'shift'), (it->>'price')::int, (it->>'hourly_rate')::int,
            coalesce(p_includes, '{}'), nullif(trim(coalesce(p_notes, '')), ''), bid);
  end loop;
  return bid;
end $$;

-- حجز الباقة كلها مرة واحدة
create or replace function public.book_bundle(p_bundle uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare d doctors; s shifts; n int := 0; first_id uuid; bid uuid;
begin
  select * into d from doctors where id = auth.uid();
  if d.id is null then raise exception 'الحجز للأطباء فقط'; end if;
  if d.status <> 'verified' then raise exception 'لازم ملفك يتوثّق الأول'; end if;
  for s in select * from shifts where bundle_id = p_bundle and status <> 'cancelled' order by shift_date, start_time for update loop
    if s.status <> 'open' or s.paused or s.shift_date < cairo_today() then raise exception 'الباقة مش متاحة كلها دلوقتي'; end if;
    if exists (select 1 from bookings b join shifts x on x.id = b.shift_id
                where b.doctor_id = d.id and b.status not in ('cancelled','expired','completed')
                  and x.shift_date = s.shift_date
                  and x.start_time < s.end_time and s.start_time < x.end_time) then
      raise exception 'عندك حجز تاني يوم %', s.shift_date;
    end if;
    n := n + 1;
  end loop;
  if n < 2 then raise exception 'الباقة مش متاحة'; end if;
  perform set_config('app.rpc','on',true);
  for s in select * from shifts where bundle_id = p_bundle and status = 'open' order by shift_date, start_time loop
    insert into bookings (shift_id, doctor_id, amount_due, hold_expires_at, status, bundle_id)
      values (s.id, d.id, s.price, now() + make_interval(hours => setting_int('hold_hours')), 'pending_payment', p_bundle)
      returning id into bid;
    if first_id is null then first_id := bid; end if;
    update shifts set status = 'held' where id = s.id;
  end loop;
  return first_id;
end $$;

-- ---------- الدفع: تحويل واحد للباقة كلها ----------
create or replace function public.submit_payment(p_booking uuid, p_ref text, p_proof text) returns void
language plpgsql security definer set search_path = public as $$
declare b bookings;
begin
  select * into b from bookings where id = p_booking for update;
  if b.doctor_id is distinct from auth.uid() then raise exception 'غير مسموح'; end if;
  if b.status <> 'pending_payment' then raise exception 'الحجز مش في انتظار الدفع'; end if;
  if b.hold_expires_at < now() then raise exception 'مهلة التحويل خلصت، احجز تاني'; end if;
  if coalesce(trim(p_ref),'') = '' then raise exception 'اكتب رقم العملية'; end if;
  if p_proof is not null and split_part(p_proof,'/',1) <> auth.uid()::text then raise exception 'ملف غير صالح'; end if;
  update bookings set status = 'payment_review', pay_ref = left(trim(p_ref),60), proof_path = p_proof
   where (id = p_booking)
      or (b.bundle_id is not null and bundle_id = b.bundle_id and doctor_id = b.doctor_id and status = 'pending_payment');
end $$;

create or replace function public.admin_review_payment(p_booking uuid, p_ok boolean, p_note text default null) returns void
language plpgsql security definer set search_path = public as $$
declare b bookings; ids uuid[];
begin
  if not is_admin() then raise exception 'للأدمن فقط'; end if;
  select * into b from bookings where id = p_booking for update;
  if b.status <> 'payment_review' then raise exception 'مش في المراجعة'; end if;
  ids := array(select id from bookings
                where id = p_booking
                   or (b.bundle_id is not null and bundle_id = b.bundle_id and doctor_id = b.doctor_id and status = 'payment_review'));
  perform set_config('app.rpc','on',true);
  if p_ok then
    update bookings set status = 'confirmed', confirmed_at = now(), admin_note = p_note where id = any(ids);
    update shifts set status = 'booked' where id in (select shift_id from bookings where id = any(ids));
  else
    update bookings set status = 'pending_payment', admin_note = coalesce(p_note,'التحويل مش واضح'),
           hold_expires_at = now() + make_interval(hours => setting_int('hold_hours'))
     where id = any(ids);
  end if;
end $$;

-- ---------- الإلغاء ----------
-- قبل تأكيد الدفع: إلغاء أي شيفت من الباقة بيلغي الباقة كلها وترجع متاحة.
-- بعد التأكيد: بيتلغي الشيفت ده بس، ويرجع متاح لوحده بسعره الكامل.
create or replace function public.cancel_booking(p_booking uuid) returns void
language plpgsql security definer set search_path = public as $$
declare b bookings; x bookings; s shifts; starts timestamptz; is_doc boolean; is_cl boolean; late boolean; whole boolean;
begin
  select * into b from bookings where id = p_booking for update;
  if b.id is null then raise exception 'الحجز غير موجود'; end if;
  select * into s from shifts where id = b.shift_id;
  is_doc := coalesce(b.doctor_id = auth.uid(), false);
  is_cl  := coalesce(s.clinic_id = my_clinic_id(), false);
  if not (is_doc or is_cl or is_admin()) then raise exception 'غير مسموح'; end if;
  if b.status not in ('pending_payment','payment_review','confirmed') then raise exception 'لا يمكن الإلغاء الآن'; end if;
  whole := b.bundle_id is not null and b.status in ('pending_payment','payment_review');
  perform set_config('app.rpc','on',true);
  for x in select * from bookings
            where id = p_booking
               or (whole and bundle_id = b.bundle_id and doctor_id = b.doctor_id and status in ('pending_payment','payment_review'))
  loop
    select * into s from shifts where id = x.shift_id;
    starts := (s.shift_date + s.start_time) at time zone 'Africa/Cairo';
    -- إلغاء متأخر من الطبيب لحجز مدفوع: المبلغ تعويض للعيادة بعد خصم العمولة
    late := is_doc and not is_admin() and x.status in ('payment_review','confirmed')
            and starts - now() < make_interval(hours => setting_int('cancel_free_hours'));
    update bookings set status = 'cancelled',
           clinic_share = case when late then x.amount_due end,
           platform_fee = case when late then round(x.amount_due * setting_int('commission_fixed_pct') / 100.0) end,
           refund_due = case
             when x.status = 'pending_payment' then 0
             when is_cl or is_admin() then x.amount_due
             when starts - now() >= make_interval(hours => setting_int('cancel_free_hours')) then x.amount_due
             else 0 end
     where id = x.id;
    if is_cl then
      update shifts set status = 'cancelled' where id = s.id;
    elsif x.bundle_id is not null and not whole then
      update shifts set status = 'open', bundle_id = null, price = coalesce(base_price, price) where id = s.id;
    else
      update shifts set status = 'open' where id = s.id;
    end if;
  end loop;
end $$;

-- الشيفتات المفتوحة أو الموقوفة اللي فات معادها بتتلغي
create or replace function public.expire_holds() returns void
language plpgsql security definer set search_path = public as $$
begin
  perform set_config('app.rpc','on',true);
  with ex as (
    update bookings set status = 'expired'
     where status = 'pending_payment' and hold_expires_at < now()
     returning shift_id)
  update shifts set status = 'open' where id in (select shift_id from ex) and status = 'held';
  update shifts set status = 'cancelled' where status = 'open' and shift_date < cairo_today();
end $$;

revoke execute on function public.create_bundle(text, int, jsonb, text[], text), public.book_bundle(uuid) from public, anon;
grant execute on function public.create_bundle(text, int, jsonb, text[], text), public.book_bundle(uuid) to authenticated;
grant select on bundles to authenticated;
