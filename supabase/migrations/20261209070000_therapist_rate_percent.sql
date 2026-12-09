-- مرتب الدكتور كنسبة من سعر الجلسة (9 ديسمبر 2026)
-- الجزء أ: يفتح نوع سعر جديد 'percent' ويحسب المرتب = النسبة × سعر الجلسات المكتملة.
-- سعر الجلسة المحتسب: سعر الموعد نفسه (session_price)، ولجلسات الباقة سعر الجلسة داخل الباقة (patient_packages.session_price).
-- الجلسات الملغية وعدم الحضور مش داخلة في الحساب نهائيًا (status='completed' بس)، وكذلك الكشف (appointment_type='therapy' بس).
-- آمن للتشغيل أكثر من مرة (idempotent).

begin;

-- 1) السماح بنوع السعر 'percent' مع حد أعلى 100٪
alter table public.sanad_therapist_rates drop constraint if exists sanad_therapist_rates_type_check;
alter table public.sanad_therapist_rates
  add constraint sanad_therapist_rates_type_check
  check (rate_type = any (array['hour'::text, 'session'::text, 'percent'::text]));

alter table public.sanad_therapist_rates drop constraint if exists sanad_therapist_rates_percent_range;
alter table public.sanad_therapist_rates
  add constraint sanad_therapist_rates_percent_range
  check (rate_type <> 'percent'::text or (rate > 0 and rate <= 100));

-- 2) عرض المرتب الشهري: إضافة حساب النسبة + عمود قيمة الجلسات المحتسبة
create or replace view public.sanad_therapist_salary_monthly as
with work as (
  select date_trunc('month'::text, (a.appointment_at at time zone 'Africa/Cairo'::text))::date as report_month,
         a.therapist_id,
         a.department_id,
         count(*) filter (where a.status = 'completed'::text)::integer as completed_sessions,
         count(*) filter (where a.status = 'cancelled'::text)::integer as cancelled_sessions,
         count(*) filter (where a.status = 'no_show'::text)::integer as no_show_sessions,
         coalesce(sum(a.duration_minutes) filter (where a.status = 'completed'::text), 0::bigint)::integer as worked_minutes,
         coalesce(sum(case when a.package_id is not null then pkg.session_price else a.session_price end)
                  filter (where a.status = 'completed'::text), 0::numeric)::numeric(12,2) as billed_amount,
         max((a.appointment_at at time zone 'Africa/Cairo'::text)::date) filter (where a.status = 'completed'::text) as last_work_date
    from public.sanad_calendar_appointments a
    left join public.patient_packages pkg on pkg.id = a.package_id
   where a.therapist_id is not null and a.appointment_type = 'therapy'::text
   group by date_trunc('month'::text, (a.appointment_at at time zone 'Africa/Cairo'::text))::date, a.therapist_id, a.department_id
), pay as (
  select date_trunc('month'::text, pd.work_date::timestamp with time zone)::date as report_month,
         pd.therapist_id,
         pd.department_id,
         coalesce(sum(pd.amount) filter (where pd.status = 'draft'::text), 0::numeric)::numeric(12,2) as draft_amount,
         coalesce(sum(pd.amount) filter (where pd.status = 'approved'::text), 0::numeric)::numeric(12,2) as approved_amount,
         coalesce(sum(pd.amount) filter (where pd.status = 'reversed'::text), 0::numeric)::numeric(12,2) as reversed_amount,
         count(*) filter (where pd.status = 'approved'::text)::integer as approved_days
    from public.sanad_therapist_payroll_days pd
   group by date_trunc('month'::text, pd.work_date::timestamp with time zone)::date, pd.therapist_id, pd.department_id
), adj as (
  select date_trunc('month'::text, pd.work_date::timestamp with time zone)::date as report_month,
         pd.therapist_id,
         pd.department_id,
         coalesce(sum(ad_1.amount) filter (where pd.status = 'approved'::text), 0::numeric)::numeric(12,2) as adjustments_amount
    from public.sanad_payroll_adjustments ad_1
    join public.sanad_therapist_payroll_days pd on pd.id = ad_1.payroll_day_id
   group by date_trunc('month'::text, pd.work_date::timestamp with time zone)::date, pd.therapist_id, pd.department_id
)
select w.report_month,
       w.therapist_id,
       e.full_name as therapist_name,
       w.department_id,
       d.name as department_name,
       w.completed_sessions,
       w.cancelled_sessions,
       w.no_show_sessions,
       w.worked_minutes,
       round(w.worked_minutes::numeric / 60.0, 2) as worked_hours,
       rt.rate_type,
       rt.rate,
       case
         when rt.rate_type = 'hour'::text then round(w.worked_minutes::numeric / 60.0 * rt.rate, 2)
         when rt.rate_type = 'session'::text then round(w.completed_sessions::numeric * rt.rate, 2)
         when rt.rate_type = 'percent'::text then round(w.billed_amount * rt.rate / 100.0, 2)
         else null::numeric
       end as expected_amount,
       coalesce(p.draft_amount, 0::numeric) as draft_amount,
       coalesce(p.approved_amount, 0::numeric) as approved_amount,
       coalesce(p.reversed_amount, 0::numeric) as reversed_amount,
       coalesce(ad.adjustments_amount, 0::numeric) as adjustments_amount,
       coalesce(p.approved_amount, 0::numeric) + coalesce(ad.adjustments_amount, 0::numeric) as total_salary,
       coalesce(p.approved_days, 0) as approved_days,
       w.billed_amount
  from work w
  left join public.sanad_employees e on e.id = w.therapist_id
  left join public.departments d on d.id = w.department_id
  left join pay p on p.report_month = w.report_month and p.therapist_id = w.therapist_id and p.department_id = w.department_id
  left join adj ad on ad.report_month = w.report_month and ad.therapist_id = w.therapist_id and ad.department_id = w.department_id
  left join lateral (
    select r.rate_type, r.rate
      from public.sanad_therapist_rates r
     where r.therapist_id = w.therapist_id and r.department_id = w.department_id
       and r.effective_from <= coalesce(w.last_work_date, (w.report_month + '1 mon -1 days'::interval)::date)
     order by r.effective_from desc, r.created_at desc
     limit 1
  ) rt on true
 where public.sanad_user_role() = any (array['admin'::text, 'accountant'::text]);

-- 3) مسودة المرتب اليومية: نفس تعريف الجلسات (علاجية مكتملة فقط) + حساب النسبة
create or replace function public.sanad_build_therapist_payroll_day(p_therapist_id uuid, p_department_id text, p_work_date date)
returns uuid
language plpgsql
security definer
set search_path to 'pg_catalog', 'public'
as $function$
declare
  v_count integer;
  v_minutes integer;
  v_billed numeric(12,2);
  v_rate public.sanad_therapist_rates%rowtype;
  v_existing public.sanad_therapist_payroll_days%rowtype;
  v_amount numeric(12,2);
  v_id uuid;
begin
  if public.current_staff_role() <> 'admin' then raise exception 'إنشاء مسودة المرتب متاح للمدير الإداري فقط'; end if;

  select count(*),
         coalesce(sum(a.duration_minutes), 0)::integer,
         coalesce(sum(case when a.package_id is not null then pkg.session_price else a.session_price end), 0)::numeric(12,2)
    into v_count, v_minutes, v_billed
    from public.sanad_calendar_appointments a
    left join public.patient_packages pkg on pkg.id = a.package_id
   where a.therapist_id = p_therapist_id
     and a.department_id = p_department_id
     and a.status = 'completed'
     and a.appointment_type = 'therapy'
     and (a.appointment_at at time zone 'Africa/Cairo')::date = p_work_date;

  if v_count = 0 then raise exception 'لا توجد جلسات مكتملة لهذا الطبيب في هذا اليوم'; end if;

  select * into v_rate from public.sanad_therapist_rates
   where therapist_id = p_therapist_id and department_id = p_department_id and effective_from <= p_work_date
   order by effective_from desc, created_at desc
   limit 1;
  if not found then raise exception 'لا يوجد سعر مسجل لهذا الطبيب والقسم في التاريخ المحدد'; end if;

  if v_rate.rate_type = 'hour' then
    v_amount := round(v_minutes / 60.0 * v_rate.rate, 2);
  elsif v_rate.rate_type = 'percent' then
    if coalesce(v_billed, 0) <= 0 then
      raise exception 'جلسات هذا اليوم بدون سعر مسجل، فمش ممكن نحسب النسبة';
    end if;
    v_amount := round(v_billed * v_rate.rate / 100.0, 2);
  else
    v_amount := round(v_count * v_rate.rate, 2);
  end if;

  select * into v_existing from public.sanad_therapist_payroll_days
   where therapist_id = p_therapist_id and department_id = p_department_id and work_date = p_work_date
   for update;
  if found and v_existing.status <> 'draft' then raise exception 'هذا اليوم معتمد أو تم عكسه ولا يمكن إعادة إنشائه'; end if;

  insert into public.sanad_therapist_payroll_days(therapist_id, department_id, work_date, approved_appointments, approved_minutes, rate_id, amount, status)
  values (p_therapist_id, p_department_id, p_work_date, v_count, v_minutes, v_rate.id, v_amount, 'draft')
  on conflict (therapist_id, department_id, work_date) do update set
    approved_appointments = excluded.approved_appointments,
    approved_minutes = excluded.approved_minutes,
    rate_id = excluded.rate_id,
    amount = excluded.amount
  where public.sanad_therapist_payroll_days.status = 'draft'
  returning id into v_id;

  return v_id;
end;
$function$;

commit;

-- ═══════════════════════════════════════════════════════════════════════════
-- الجزء ب (اختياري — محتاج موافقة منفصلة من قائد):
-- إيراد القسم المكتسب حاليًا مش بيحسب جلسات الباقات (سعرها فاضي على الموعد)،
-- فلو دكتور على نسبة هيقبض على جلسات الباقة والقسم مش هيحسب لها إيراد.
-- لو قائد قال "احسب الباقات في إيراد القسم كمان"، شغّل ده بعد الجزء أ:
--
-- create or replace view public.sanad_department_kpi_monthly as ... (نفس العرض مع استبدال
--   sum(a.session_price) filter (where status='completed' and session_price is not null)
--   بـ sum(case when a.package_id is not null then pkg.session_price else a.session_price end)
--      filter (where status='completed')  مع left join patient_packages pkg on pkg.id=a.package_id
--   ونفس التغيير في avg_session_price)
-- ═══════════════════════════════════════════════════════════════════════════
