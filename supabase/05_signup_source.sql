-- DentaCore Shift — تحديث ٥: سؤال «عرفتنا منين؟» في التسجيل
-- شغّله مرة واحدة في Supabase → SQL Editor قبل رفع نسخة الموقع الجديدة

alter table profiles add column if not exists source text check (char_length(source) <= 60);

-- بياخد الإجابة من بيانات التسجيل ويحطها في الملف الشخصي
create or replace function public.profile_source() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.source is null then
    select left(nullif(trim(u.raw_user_meta_data->>'source'), ''), 60) into new.source
      from auth.users u where u.id = new.id;
  end if;
  return new;
end $$;
drop trigger if exists profile_source on profiles;
create trigger profile_source before insert on profiles
  for each row execute function public.profile_source();

-- إحصائية للأدمن: عدد التسجيلات من كل مصدر
create or replace function public.signup_sources(p_days int default 30)
returns table(source text, role user_role, n bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'للأدمن فقط'; end if;
  return query
    select coalesce(p.source, 'مش متسجّل'), p.role, count(*)
      from profiles p
     where p.created_at >= now() - make_interval(days => greatest(1, least(coalesce(p_days, 30), 3650)))
     group by 1, 2 order by 3 desc;
end $$;
revoke all on function public.signup_sources(int) from public, anon;
grant execute on function public.signup_sources(int) to authenticated;
