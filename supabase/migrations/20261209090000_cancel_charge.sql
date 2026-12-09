-- الاعتذار المحسوب يبقى استحقاق حقيقي على المريض (9 ديسمبر 2026)
-- القرار: الاعتذار المحسوب يتحسب على المريض زي الجلسة المكتملة في الحساب والمديونية،
-- بس من غير سجل جلسة علاجية ومن غير أي إضافة لساعات الدكتور أو مرتبه.
-- سعر الجلسة بيتسجل مع الاعتذار (محسوب أو غير محسوب)، ولو مش متحدد في الفورم بياخده من
-- سعر الموعد، أو سعر الجلسة داخل الباقة، أو سعر الكشف — ولو مفيش سعر خالص بيرفض.
-- آمن للتشغيل أكثر من مرة.

-- 1) نوع استحقاق جديد للاعتذار المحسوب
alter table public.patient_account_charges drop constraint if exists patient_account_charges_charge_type_check;
alter table public.patient_account_charges
  add constraint patient_account_charges_charge_type_check
  check (charge_type = any (array['therapy'::text, 'assessment'::text, 'cancellation'::text]));

-- 2) سعر الجلسة المسجل مع كل اعتذار
alter table public.sanad_cancellation_events add column if not exists session_price numeric(12,2);
alter table public.sanad_cancellation_events drop constraint if exists sanad_cancellation_events_price_check;
alter table public.sanad_cancellation_events
  add constraint sanad_cancellation_events_price_check
  check (session_price is null or session_price > 0);

-- 3) دالة الإلغاء: نسخة ٣ معاملات تبقى غلاف بيروح للنسخة اللي بتاخد السعر
create or replace function public.sanad_cancel_appointment_with_policy(p_appointment_id uuid, p_reason text, p_counted boolean)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public'
as $function$
begin
  return public.sanad_cancel_appointment_with_policy(p_appointment_id, p_reason, p_counted, null::numeric);
end;
$function$;

-- 4) دالة الإلغاء الأساسية: بتسجل الاعتذار، وبتنشئ/تلغي الاستحقاق على المريض
create or replace function public.sanad_cancel_appointment_with_policy(
  p_appointment_id uuid, p_reason text, p_counted boolean, p_session_price numeric)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public'
as $function$
declare
  v_result jsonb;
  v_actual boolean;
  v_event uuid;
  v_appt public.sanad_calendar_appointments%rowtype;
  v_pkg_price numeric(12,2);
  v_price numeric(12,2);
  v_charge public.patient_account_charges%rowtype;
  v_alloc numeric(12,2);
  v_charge_id uuid;
  v_charged boolean := false;
begin
  if p_session_price is not null and p_session_price < 0 then
    raise exception 'سعر الجلسة لا يكون بالسالب';
  end if;

  -- نفس منطق الإلغاء القديم: سياسة المركز + تسجيل الحدث + تغيير الحالة
  v_result := public.sanad_cancel_appointment_with_policy(p_appointment_id, p_reason);
  v_event := nullif(v_result->>'event_id', '')::uuid;
  if v_event is null then
    select e.id into v_event from public.sanad_cancellation_events e
     where e.appointment_id = p_appointment_id
     order by e.cancelled_at desc nulls last limit 1;
  end if;

  if p_counted is not null then
    update public.sanad_cancellation_events set counted = p_counted
     where id = v_event returning counted into v_actual;
  else
    select counted into v_actual from public.sanad_cancellation_events where id = v_event;
  end if;
  if v_actual is null then
    return coalesce(v_result, '{}'::jsonb);
  end if;

  select * into v_appt from public.sanad_calendar_appointments where id = p_appointment_id;
  if v_appt.package_id is not null then
    select p.session_price into v_pkg_price from public.patient_packages p where p.id = v_appt.package_id;
  end if;
  v_price := coalesce(nullif(p_session_price, 0), v_appt.session_price, v_pkg_price, v_appt.assessment_price);

  update public.sanad_cancellation_events set session_price = v_price where id = v_event;

  if v_actual then
    if v_price is null or v_price <= 0 then
      raise exception 'سجل سعر الجلسة الأول عشان الاعتذار المحسوب يتحسب على المريض';
    end if;
    insert into public.patient_account_charges
      (patient_id, department_id, calendar_appointment_id, therapy_session_id, amount, charge_date, created_by, charge_type)
    values
      (v_appt.patient_id, v_appt.department_id, v_appt.id, null, v_price,
       least(v_appt.appointment_at, now()), auth.uid(), 'cancellation')
    on conflict (calendar_appointment_id) do nothing
    returning id into v_charge_id;
    v_charged := v_charge_id is not null;
  else
    select * into v_charge from public.patient_account_charges
     where calendar_appointment_id = p_appointment_id
       and charge_type = 'cancellation' and voided_at is null
     for update;
    if found then
      select coalesce(sum(a.amount), 0)::numeric(12,2) into v_alloc
        from public.patient_account_payment_allocations a
       where a.charge_id = v_charge.id and a.voided_at is null;
      if v_alloc > 0 then
        raise exception 'الاستحقاق ده عليه تحصيل مسجل بقيمة % — الغي التحصيل الأول وبعدها حوّل الاعتذار لغير محسوب', v_alloc;
      end if;
      update public.patient_account_charges
         set voided_at = now(), voided_by = auth.uid(), void_reason = 'تحويل الاعتذار إلى غير محسوب'
       where id = v_charge.id;
    end if;
  end if;

  return jsonb_build_object(
    'success', true,
    'counted', v_actual,
    'event_id', v_event,
    'days_before', nullif(v_result->>'days_before','')::int,
    'session_price', v_price,
    'charged', v_charged,
    'charge_id', v_charge_id
  );
end;
$function$;
