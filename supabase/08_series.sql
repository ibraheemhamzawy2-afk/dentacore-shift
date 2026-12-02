-- =====================================================================
--  DentaCore Shift — التحديث 8: مجموعات الشيفتات بخصم متدرّج
--  العيادة بتختار التواريخ بنفسها، وتحدد خصم حسب عدد الشيفتات اللي الدكتور يحجزها
--  (مثلًا: 4 شيفتات أو أكتر خصم 10%، كل الـ 8 خصم 15%).
--  الدكتور بيختار هو عايز كام شيفت من المجموعة، والخصم بيتحسب لوحده، ويدفع تحويل واحد.
--  بيحل محل «الباقة» بتاعة التحديث 6. شغّله بعد 06. آمن لو اتشغّل أكتر من مرة.
-- =====================================================================

alter table bundles add column if not exists tiers jsonb not null default '[]'::jsonb;
alter table bookings add column if not exists group_id uuid;
alter table bookings add column if not exists discount_pct int not null default 0;
create index if not exists bookings_group_idx on bookings (group_id);

-- أي باقة قديمة من التحديث 6: الخصم بتاعها يبقى مستوى «كل الشيفتات»، والأسعار ترجع كاملة
update bundles b set tiers = jsonb_build_array(jsonb_build_object('n', (select count(*) from shifts s where s.bundle_id = b.id), 'pct', b.discount_pct))
 where tiers = '[]'::jsonb and discount_pct > 0;
update bookings set group_id = bundle_id where bundle_id is not null and group_id is null;

drop function if exists public.create_bundle(text, int, jsonb, text[], text);
drop function if exists public.book_bundle(uuid);

-- السعر في المجموعة بيفضل كامل على الشيفت، والخصم بيتحسب وقت الحجز
create or replace function public.check_shift_offer() returns trigger
language plpgsql security definer set search_path = public as $$
declare h numeric; v_full int;
begin
  if tg_op = 'UPDATE' then
    if current_setting('app.rpc', true) = 'on' then return new; end if;
    if (new.shift_date, new.start_time, new.end_time, new.unit, new.hourly_rate, new.price, new.mode, new.percent, new.min_guarantee)
       is not distinct from
       (old.shift_date, old.start_time, old.end_time, old.unit, old.hourly_rate, old.price, old.mode, old.percent, old.min_guarantee) then
      return new;
    end if;
    if old.bundle_id is not null and not is_admin() then
      raise exception 'الشيفت ده جزء من مجموعة: تقدر توقفه أو تلغيه بس';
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
  if new.mode = 'fixed' then new.price := v_full; new.base_price := v_full; else new.base_price := null; end if;
  return new;
end $$;
select set_config('app.rpc', 'on', false);
update shifts set price = base_price where bundle_id is not null and base_price is not null and price <> base_price
  and status in ('open', 'cancelled');
select set_config('app.rpc', '', false);

-- العمولة في السعر الثابت بتتحسب على المبلغ اللي الدكتور دفعه فعلًا (بعد الخصم)
create or replace function public.calc_fee(p_booking uuid, p_revenue int)
returns table (clinic_share int, platform_fee int)
language plpgsql security definer set search_path = public as $$
declare b bookings; s shifts; gross int; fee int; used int; cap int;
begin
  select * into b from bookings where id = p_booking;
  select * into s from shifts where id = b.shift_id;
  if s.mode = 'fixed' then
    gross := b.amount_due;
    fee := round(b.amount_due * setting_int('commission_fixed_pct') / 100.0);
  else
    gross := greatest(round(coalesce(p_revenue,0) * s.percent / 100.0)::int, s.min_guarantee);
    fee := greatest(round(coalesce(p_revenue,0) * setting_int('commission_percent_pct') / 100.0)::int,
                    setting_int('commission_min'));
  end if;
  cap := setting_int('monthly_cap_pair');
  select coalesce(sum(b2.platform_fee),0) into used
    from bookings b2 join shifts s2 on s2.id = b2.shift_id
   where b2.doctor_id = b.doctor_id and s2.clinic_id = s.clinic_id
     and b2.id <> b.id and b2.platform_fee is not null
     and date_trunc('month', s2.shift_date) = date_trunc('month', s.shift_date);
  fee := least(fee, greatest(cap - used, 0), gross);
  return query select gross, fee;
end $$;

-- الشيفت الواحد من مجموعة ينفع يتحجز لوحده بسعره الكامل
create or replace function public.book_shift(p_shift uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare s shifts; d doctors; bid uuid; amt int;
begin
  select * into d from doctors where id = auth.uid();
  if d.id is null then raise exception 'الحجز للأطباء فقط'; end if;
  if d.status <> 'verified' then raise exception 'لازم ملفك يتوثّق الأول'; end if;
  select * into s from shifts where id = p_shift for update;
  if s.id is null or s.status <> 'open' or s.paused then raise exception 'الشيفت مش متاح'; end if;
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
  update shifts set status = case when amt = 0 then 'booked'::shift_status else 'held'::shift_status end where id = s.id;
  if amt = 0 then update bookings set confirmed_at = now() where id = bid; end if;
  return bid;
end $$;

-- نسبة الخصم لعدد معيّن من الشيفتات
create or replace function public.series_pct(p_bundle uuid, p_n int) returns int
language sql stable security definer set search_path = public as $$
  select coalesce(max((t->>'pct')::int), 0) from bundles b, jsonb_array_elements(b.tiers) t
   where b.id = p_bundle and (t->>'n')::int <= p_n;
$$;

-- العيادة بتعرض مجموعة شيفتات بتواريخ تختارها، ومستويات خصم
-- p_items: [{"shift_date":"2026-12-10","start_time":"10:00","end_time":"15:00","unit":"shift","price":600,"hourly_rate":null}]
-- p_tiers: [{"n":4,"pct":10},{"n":8,"pct":15}]
create or replace function public.create_series(p_title text, p_tiers jsonb, p_items jsonb,
                                                p_includes text[] default '{}', p_notes text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare cid uuid; bid uuid; it jsonb; t jsonb; n int; tiers jsonb := '[]'::jsonb;
begin
  cid := my_clinic_id();
  if cid is null then raise exception 'للعيادات فقط'; end if;
  if not exists (select 1 from clinics where id = cid and status = 'verified') then raise exception 'لازم العيادة تتوثّق الأول'; end if;
  n := jsonb_array_length(coalesce(p_items, '[]'::jsonb));
  if n < 2 or n > 30 then raise exception 'المجموعة من 2 لـ 30 شيفت'; end if;
  for t in select * from jsonb_array_elements(coalesce(p_tiers, '[]'::jsonb)) loop
    if (t->>'n')::int not between 2 and n then raise exception 'عدد الشيفتات في الخصم لازم يكون من 2 لـ %', n; end if;
    if (t->>'pct')::int not between 1 and 50 then raise exception 'الخصم من 1 لـ 50%%'; end if;
    tiers := tiers || jsonb_build_object('n', (t->>'n')::int, 'pct', (t->>'pct')::int);
  end loop;
  if jsonb_array_length(tiers) = 0 then raise exception 'حط خصم واحد على الأقل، أو اعرض الشيفتات من غير مجموعة'; end if;
  if jsonb_array_length(tiers) > 5 then raise exception 'أقصى حاجة 5 مستويات خصم'; end if;
  insert into bundles (clinic_id, title, discount_pct, tiers)
    values (cid, left(trim(coalesce(nullif(p_title, ''), 'مجموعة شيفتات')), 80), 0,
            (select jsonb_agg(x order by (x->>'n')::int) from jsonb_array_elements(tiers) x))
    returning id into bid;
  for it in select * from jsonb_array_elements(p_items) loop
    if (it->>'shift_date')::date < cairo_today() then raise exception 'فيه يوم فات في المجموعة'; end if;
    insert into shifts (clinic_id, shift_date, start_time, end_time, mode, unit, price, hourly_rate, includes, notes, bundle_id)
    values (cid, (it->>'shift_date')::date, (it->>'start_time')::time, (it->>'end_time')::time, 'fixed',
            coalesce(it->>'unit', 'shift'), (it->>'price')::int, (it->>'hourly_rate')::int,
            coalesce(p_includes, '{}'), nullif(trim(coalesce(p_notes, '')), ''), bid);
  end loop;
  return bid;
end $$;

-- الدكتور بيحجز شيفتات يختارها من المجموعة، والخصم حسب العدد
create or replace function public.book_series(p_bundle uuid, p_shifts uuid[]) returns uuid
language plpgsql security definer set search_path = public as $$
declare d doctors; s shifts; n int; pct int; gid uuid := gen_random_uuid(); first_id uuid; bid uuid;
begin
  select * into d from doctors where id = auth.uid();
  if d.id is null then raise exception 'الحجز للأطباء فقط'; end if;
  if d.status <> 'verified' then raise exception 'لازم ملفك يتوثّق الأول'; end if;
  n := coalesce(array_length(p_shifts, 1), 0);
  if n < 1 then raise exception 'اختار شيفت واحد على الأقل'; end if;
  if (select count(*) from shifts where id = any(p_shifts) and bundle_id = p_bundle) <> n then raise exception 'فيه شيفت مش من المجموعة دي'; end if;
  for s in select * from shifts where id = any(p_shifts) order by shift_date, start_time for update loop
    if s.status <> 'open' or s.paused or s.shift_date < cairo_today() then
      raise exception 'شيفت يوم % اتحجز أو مبقاش متاح، حدّث الصفحة', s.shift_date;
    end if;
    if exists (select 1 from bookings b join shifts x on x.id = b.shift_id
                where b.doctor_id = d.id and b.status not in ('cancelled','expired','completed')
                  and x.shift_date = s.shift_date
                  and x.start_time < s.end_time and s.start_time < x.end_time) then
      raise exception 'عندك حجز تاني يوم %', s.shift_date;
    end if;
  end loop;
  pct := series_pct(p_bundle, n);
  perform set_config('app.rpc','on',true);
  for s in select * from shifts where id = any(p_shifts) order by shift_date, start_time loop
    insert into bookings (shift_id, doctor_id, amount_due, hold_expires_at, status, bundle_id, group_id, discount_pct)
      values (s.id, d.id, round(s.price * (100 - pct) / 100.0), now() + make_interval(hours => setting_int('hold_hours')),
              'pending_payment', p_bundle, gid, pct)
      returning id into bid;
    if first_id is null then first_id := bid; end if;
    update shifts set status = 'held' where id = s.id;
  end loop;
  return first_id;
end $$;

-- الدفع: تحويل واحد لكل الشيفتات اللي اتحجزت مع بعض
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
   where id = p_booking
      or (b.group_id is not null and group_id = b.group_id and doctor_id = b.doctor_id and status = 'pending_payment');
end $$;

create or replace function public.admin_review_payment(p_booking uuid, p_ok boolean, p_note text default null) returns void
language plpgsql security definer set search_path = public as $$
declare b bookings; ids uuid[];
begin
  if not is_admin() then raise exception 'للأدمن فقط'; end if;
  select * into b from bookings where id = p_booking for update;
  if b.status <> 'payment_review' then raise exception 'مش في المراجعة'; end if;
  ids := array(select id from bookings where id = p_booking
                  or (b.group_id is not null and group_id = b.group_id and doctor_id = b.doctor_id and status = 'payment_review'));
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

-- الإلغاء قبل تأكيد التحويل بيلغي كل الشيفتات اللي اتحجزت مع بعض.
-- بعد التأكيد بيتلغي الشيفت ده بس، ويرجع متاح في المجموعة.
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
  whole := b.group_id is not null and b.status in ('pending_payment','payment_review');
  perform set_config('app.rpc','on',true);
  for x in select * from bookings
            where id = p_booking
               or (whole and group_id = b.group_id and doctor_id = b.doctor_id and status in ('pending_payment','payment_review'))
  loop
    select * into s from shifts where id = x.shift_id;
    starts := (s.shift_date + s.start_time) at time zone 'Africa/Cairo';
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
    update shifts set status = case when is_cl then 'cancelled'::shift_status else 'open'::shift_status end where id = s.id;
  end loop;
end $$;

revoke execute on function public.create_series(text, jsonb, jsonb, text[], text), public.book_series(uuid, uuid[]),
       public.series_pct(uuid, int) from public, anon;
grant execute on function public.create_series(text, jsonb, jsonb, text[], text), public.book_series(uuid, uuid[]),
       public.series_pct(uuid, int) to authenticated;
revoke execute on function public.calc_fee(uuid, int) from public, anon, authenticated;
