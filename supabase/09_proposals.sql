-- =====================================================================
--  DentaCore Shift — التحديث 9: تعديلات بيقترحها الأدمن وصاحب الحساب يوافق عليها
--  الأدمن بيعدّل (شيفت، بيانات عيادة، إعلان إيجار، ملف طبيب) ويبعت لصاحبه لينك على واتساب،
--  وصاحبه يدوس «موافق» فالتعديل يتطبّق، أو «مش موافق» فمفيش حاجة تتغيّر.
--  + الشيفتات القديمة ينفع يتعدّل سعرها من غير ما مدتها تتراجع.
--  شغّله بعد 08. آمن لو اتشغّل أكتر من مرة.
-- =====================================================================

create table if not exists change_proposals (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references profiles(id) on delete cascade,
  target_kind  text not null check (target_kind in ('shift','clinic','rental','doctor')),
  target_id    uuid not null,
  changes      jsonb not null,
  before       jsonb not null default '{}'::jsonb,
  note         text check (char_length(note) <= 600),
  status       text not null default 'pending' check (status in ('pending','approved','rejected','cancelled')),
  created_at   timestamptz not null default now(),
  decided_at   timestamptz
);
create index if not exists change_proposals_user_idx on change_proposals (user_id, status);
create index if not exists change_proposals_target_idx on change_proposals (target_kind, target_id);

alter table change_proposals enable row level security;
drop policy if exists p_cp_read on change_proposals;
create policy p_cp_read on change_proposals for select to authenticated using (user_id = auth.uid() or is_admin());
drop policy if exists p_cp_ins on change_proposals;
create policy p_cp_ins on change_proposals for insert to authenticated with check (is_admin() and status = 'pending');
drop policy if exists p_cp_upd on change_proposals;
create policy p_cp_upd on change_proposals for update to authenticated using (is_admin()) with check (is_admin() and status in ('pending','cancelled'));
grant select, insert, update on change_proposals to authenticated;

-- الحقول اللي ينفع الأدمن يقترح تعديلها
create or replace function public.proposal_fields(p_kind text) returns text[]
language sql immutable as $$
  select case p_kind
    when 'shift'  then array['shift_date','start_time','end_time','unit','mode','price','hourly_rate','percent','min_guarantee','includes','notes']
    when 'clinic' then array['name','area','equipment','photo_paths','address','map_link']
    when 'rental' then array['title','area','monthly_rent','min_months','size_m2','rooms','chairs','furnished','features','description','photo_paths']
    when 'doctor' then array['specialties','bio','grad_year','case_paths']
  end;
$$;

-- التعديل اللي الأدمن اقترحه وصاحب الحساب وافق عليه مش بيرجّع الحساب للمراجعة
create or replace function public.guard_verify() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or current_setting('app.rpc', true) = 'on' then return new; end if;
  if not is_admin() then
    if (new.status, new.reject_reason) is distinct from (old.status, old.reject_reason) then
      raise exception 'حالة التوثيق يغيرها الأدمن فقط';
    end if;
    if tg_table_name = 'doctors' then
      if new.verified_at is distinct from old.verified_at then
        raise exception 'حالة التوثيق يغيرها الأدمن فقط';
      end if;
      if (new.card_path, new.cert_path, new.syndicate_no) is distinct from (old.card_path, old.cert_path, old.syndicate_no) then
        if old.status = 'verified' then new.verified_at := null; end if;
        new.status := 'pending';
      end if;
    else
      if new.owner_id <> old.owner_id then raise exception 'غير مسموح'; end if;
      if (new.license_path, new.name) is distinct from (old.license_path, old.name) then
        new.status := 'pending';
      end if;
    end if;
  end if;
  return new;
end $$;

create or replace function public.guard_rental() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or is_admin() or current_setting('app.rpc', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    new.status := 'pending'; new.reject_reason := null; new.owner_id := auth.uid();
    if new.min_months < setting_int('rental_min_months') then new.min_months := setting_int('rental_min_months'); end if;
    return new;
  end if;
  if new.owner_id <> old.owner_id then raise exception 'غير مسموح'; end if;
  if new.status is distinct from old.status and new.status <> 'closed' then
    raise exception 'حالة الإعلان يغيرها فريق المنصة';
  end if;
  if new.reject_reason is distinct from old.reject_reason then raise exception 'غير مسموح'; end if;
  if new.min_months < setting_int('rental_min_months') then raise exception 'أقل مدة للعقد % شهر', setting_int('rental_min_months'); end if;
  if old.status in ('active','rejected') and
     (new.title, new.area, new.monthly_rent, new.photo_paths, new.description) is distinct from
     (old.title, old.area, old.monthly_rent, old.photo_paths, old.description) then
    new.status := 'pending';
  end if;
  return new;
end $$;

-- قواعد العرض: المدة بتتراجع بس لو المواعيد أو نوع العرض اتغيّروا
-- (كده الشيفتات القديمة ينفع يتعدّل سعرها أو ملاحظاتها من غير ما تترفض)
create or replace function public.check_shift_offer() returns trigger
language plpgsql security definer set search_path = public as $$
declare h numeric; v_full int; times_changed boolean := true;
begin
  if tg_op = 'UPDATE' then
    if current_setting('app.rpc', true) = 'on' and current_setting('app.proposal', true) is distinct from 'on' then return new; end if;
    if (new.shift_date, new.start_time, new.end_time, new.unit, new.hourly_rate, new.price, new.mode, new.percent, new.min_guarantee)
       is not distinct from
       (old.shift_date, old.start_time, old.end_time, old.unit, old.hourly_rate, old.price, old.mode, old.percent, old.min_guarantee) then
      return new;
    end if;
    if old.bundle_id is not null and not is_admin() then
      raise exception 'الشيفت ده جزء من مجموعة: تقدر توقفه أو تلغيه بس';
    end if;
    if new.shift_date < cairo_today() and not is_admin() then raise exception 'اليوم ده فات'; end if;
    times_changed := (new.start_time, new.end_time, new.unit) is distinct from (old.start_time, old.end_time, old.unit);
  end if;
  h := extract(epoch from (new.end_time - new.start_time)) / 3600.0;
  if new.end_time <= new.start_time then raise exception 'ميعاد النهاية لازم يبقى بعد البداية'; end if;
  if new.unit = 'hours' then
    if new.mode <> 'fixed' or new.hourly_rate is null then raise exception 'العرض بالساعات لازم يبقى بسعر للساعة'; end if;
    if times_changed and h not in (2, 3) then raise exception 'العرض بالساعات: ساعتين أو 3 ساعات'; end if;
    v_full := round(new.hourly_rate * h);
  else
    if times_changed and h not in (4, 5, 6) then raise exception 'الشيفت: 4 أو 5 أو 6 ساعات'; end if;
    new.hourly_rate := null;
    v_full := new.price;
  end if;
  if new.mode = 'fixed' then new.price := v_full; new.base_price := v_full; else new.base_price := null; end if;
  return new;
end $$;

-- صاحب الحساب يوافق أو يرفض
create or replace function public.decide_proposal(p_id uuid, p_ok boolean) returns void
language plpgsql security definer set search_path = public as $$
declare p change_proposals; ch jsonb; s shifts;
begin
  select * into p from change_proposals where id = p_id for update;
  if p.id is null or p.user_id <> auth.uid() then raise exception 'التعديل ده مش موجود'; end if;
  if p.status <> 'pending' then raise exception 'التعديل ده اتقرر قبل كده'; end if;
  if not p_ok then
    update change_proposals set status = 'rejected', decided_at = now() where id = p.id;
    return;
  end if;
  select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) into ch
    from jsonb_each(p.changes) as e(k, v) where k = any(proposal_fields(p.target_kind));

  if p.target_kind = 'shift' then
    select * into s from shifts where id = p.target_id for update;
    if s.id is null or s.clinic_id is distinct from my_clinic_id() then raise exception 'الشيفت ده مش موجود'; end if;
    if s.status <> 'open' then raise exception 'الشيفت اتحجز، مينفعش يتعدّل دلوقتي'; end if;
    perform set_config('app.rpc', 'on', true);
    perform set_config('app.proposal', 'on', true);
    update shifts t set shift_date = r.shift_date, start_time = r.start_time, end_time = r.end_time, unit = r.unit, mode = r.mode,
           price = r.price, hourly_rate = r.hourly_rate, percent = r.percent, min_guarantee = r.min_guarantee,
           includes = r.includes, notes = r.notes
      from jsonb_populate_record(s, ch) r where t.id = s.id;
    perform set_config('app.proposal', '', true);

  elsif p.target_kind = 'clinic' then
    if not exists (select 1 from clinics where id = p.target_id and owner_id = auth.uid()) then raise exception 'العيادة دي مش موجودة'; end if;
    perform set_config('app.rpc', 'on', true);
    update clinics t set name = r.name, area = r.area, equipment = r.equipment, photo_paths = r.photo_paths
      from jsonb_populate_record((select c from clinics c where c.id = p.target_id), ch) r where t.id = p.target_id;
    if ch ? 'address' or ch ? 'map_link' then
      insert into clinic_private (clinic_id, address, map_link) values (p.target_id, ch->>'address', ch->>'map_link')
      on conflict (clinic_id) do update set
        address  = case when ch ? 'address'  then excluded.address  else clinic_private.address end,
        map_link = case when ch ? 'map_link' then excluded.map_link else clinic_private.map_link end;
    end if;

  elsif p.target_kind = 'rental' then
    if not exists (select 1 from rentals where id = p.target_id and owner_id = auth.uid()) then raise exception 'الإعلان ده مش موجود'; end if;
    perform set_config('app.rpc', 'on', true);
    update rentals t set title = r.title, area = r.area, monthly_rent = r.monthly_rent, min_months = r.min_months, size_m2 = r.size_m2,
           rooms = r.rooms, chairs = r.chairs, furnished = r.furnished, features = r.features, description = r.description, photo_paths = r.photo_paths
      from jsonb_populate_record((select x from rentals x where x.id = p.target_id), ch) r where t.id = p.target_id;

  elsif p.target_kind = 'doctor' then
    if p.target_id <> auth.uid() then raise exception 'غير مسموح'; end if;
    perform set_config('app.rpc', 'on', true);
    update doctors t set specialties = r.specialties, bio = r.bio, grad_year = r.grad_year, case_paths = r.case_paths
      from jsonb_populate_record((select d from doctors d where d.id = p.target_id), ch) r where t.id = p.target_id;
  end if;

  update change_proposals set status = 'approved', decided_at = now() where id = p.id;
end $$;
revoke execute on function public.decide_proposal(uuid, boolean) from public, anon;
grant execute on function public.decide_proposal(uuid, boolean) to authenticated;
