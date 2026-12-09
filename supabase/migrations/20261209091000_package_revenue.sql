-- إيراد القسم من جلسات الباقات (9 ديسمبر 2026)
-- إيراد القسم المكتسب ومتوسط سعر الجلسة بقوا بيحسبوا جلسات الباقة بسعر الجلسة اللي جوه الباقة
-- (patient_packages.session_price) بدل ما يتعدوا عليها بصفر لأن سعر الموعد فاضي في مواعيد الباقات.
-- وكمان الاعتذار المحسوب بقى إيراد للقسم: استحقاق الاعتذار (charge_type='cancellation' وغير ملغي)
-- بيتضاف لإيراد القسم بتاريخ الموعد نفسه، مع إنه مش بيدخل ساعات الدكتور ولا مرتبه.
-- نفس التعريف اللي كان موجود، التغيير في حساب الإيراد ومتوسط السعر وإضافة إيراد الاعتذارات المحسوبة.
-- آمن للتشغيل أكثر من مرة.

set search_path to public, pg_catalog;

create or replace view public.sanad_department_kpi_monthly as
 WITH alloc_entries AS (
         SELECT r.expense_entry_id,
            sum(i.amount)::numeric(12,2) AS allocated_total
           FROM sanad_expense_allocation_runs r
             JOIN sanad_expense_allocation_items i ON i.run_id = r.id
          WHERE r.status = 'approved'::text
          GROUP BY r.expense_entry_id
        ), ledger AS (
         SELECT date_trunc('month'::text, (fe.entry_date AT TIME ZONE 'Africa/Cairo'::text))::date AS report_month,
            fe.department_id,
            COALESCE(sum(fe.amount) FILTER (WHERE fe.entry_type = 'income'::text), 0::numeric)::numeric(12,2) AS income,
            COALESCE(sum(fe.amount) FILTER (WHERE fe.entry_type = 'expense'::text AND ae.expense_entry_id IS NULL), 0::numeric)::numeric(12,2) AS direct_expenses,
            COALESCE(sum(fe.amount) FILTER (WHERE fe.entry_type = 'expense'::text AND ae.expense_entry_id IS NULL AND fe.category = 'مرتبات وأجور'::text), 0::numeric)::numeric(12,2) AS manual_salary_entries
           FROM financial_entries fe
             LEFT JOIN alloc_entries ae ON ae.expense_entry_id = fe.id
          GROUP BY (date_trunc('month'::text, (fe.entry_date AT TIME ZONE 'Africa/Cairo'::text))::date), fe.department_id
        ), allocated AS (
         SELECT date_trunc('month'::text, (fe.entry_date AT TIME ZONE 'Africa/Cairo'::text))::date AS report_month,
            i.department_id,
            sum(i.amount)::numeric(12,2) AS allocated_expenses
           FROM sanad_expense_allocation_runs r
             JOIN sanad_expense_allocation_items i ON i.run_id = r.id
             JOIN financial_entries fe ON fe.id = r.expense_entry_id
          WHERE r.status = 'approved'::text
          GROUP BY (date_trunc('month'::text, (fe.entry_date AT TIME ZONE 'Africa/Cairo'::text))::date), i.department_id
        ), payroll AS (
         SELECT date_trunc('month'::text, pd.work_date::timestamp with time zone)::date AS report_month,
            pd.department_id,
            COALESCE(sum(pd.amount) FILTER (WHERE pd.status = 'approved'::text), 0::numeric)::numeric(12,2) AS payroll_expense
           FROM sanad_therapist_payroll_days pd
          GROUP BY (date_trunc('month'::text, pd.work_date::timestamp with time zone)::date), pd.department_id
        ), adjustments AS (
         SELECT date_trunc('month'::text, pd.work_date::timestamp with time zone)::date AS report_month,
            pd.department_id,
            COALESCE(sum(ad.amount) FILTER (WHERE pd.status = 'approved'::text), 0::numeric)::numeric(12,2) AS payroll_adjustments
           FROM sanad_payroll_adjustments ad
             JOIN sanad_therapist_payroll_days pd ON pd.id = ad.payroll_day_id
          GROUP BY (date_trunc('month'::text, pd.work_date::timestamp with time zone)::date), pd.department_id
        ), appt AS (
         SELECT date_trunc('month'::text, (a.appointment_at AT TIME ZONE 'Africa/Cairo'::text))::date AS report_month,
            a.department_id,
            count(*) FILTER (WHERE a.status = 'completed'::text)::integer AS completed_sessions,
            count(*) FILTER (WHERE a.status = 'cancelled'::text)::integer AS cancelled_sessions,
            count(*) FILTER (WHERE a.status = 'no_show'::text)::integer AS no_show_sessions,
            round(avg(CASE WHEN a.package_id IS NOT NULL THEN pkg.session_price ELSE a.session_price END) FILTER (WHERE a.status = 'completed'::text AND (CASE WHEN a.package_id IS NOT NULL THEN pkg.session_price ELSE a.session_price END) IS NOT NULL), 2) AS avg_session_price,
            COALESCE(sum(CASE WHEN a.package_id IS NOT NULL THEN pkg.session_price ELSE a.session_price END) FILTER (WHERE a.status = 'completed'::text), 0::numeric)::numeric(12,2) AS earned_revenue
           FROM sanad_calendar_appointments a
     LEFT JOIN public.patient_packages pkg ON pkg.id = a.package_id
          GROUP BY (date_trunc('month'::text, (a.appointment_at AT TIME ZONE 'Africa/Cairo'::text))::date), a.department_id
        ), cancel_rev AS (
         SELECT date_trunc('month'::text, (ca.appointment_at AT TIME ZONE 'Africa/Cairo'::text))::date AS report_month,
            ca.department_id,
            COALESCE(sum(ch.amount), 0::numeric)::numeric(12,2) AS cancellation_revenue
           FROM patient_account_charges ch
             JOIN sanad_calendar_appointments ca ON ca.id = ch.calendar_appointment_id
          WHERE ch.charge_type = 'cancellation'::text AND ch.voided_at IS NULL
          GROUP BY (date_trunc('month'::text, (ca.appointment_at AT TIME ZONE 'Africa/Cairo'::text))::date), ca.department_id
        ), salary AS (
         SELECT s.report_month,
            s.department_id,
            COALESCE(sum(s.expected_amount), 0::numeric)::numeric(12,2) AS expected_payroll
           FROM sanad_therapist_salary_monthly s
          GROUP BY s.report_month, s.department_id
        ), data_keys AS (
         SELECT ledger.report_month,
            ledger.department_id
           FROM ledger
        UNION
         SELECT allocated.report_month,
            allocated.department_id
           FROM allocated
        UNION
         SELECT payroll.report_month,
            payroll.department_id
           FROM payroll
        UNION
         SELECT appt.report_month,
            appt.department_id
           FROM appt
        UNION
         SELECT salary.report_month,
            salary.department_id
           FROM salary
        UNION
         SELECT cancel_rev.report_month,
            cancel_rev.department_id
           FROM cancel_rev
        ), keys AS (
         SELECT m.report_month,
            d_1.id AS department_id
           FROM ( SELECT DISTINCT data_keys.report_month
                   FROM data_keys) m
             CROSS JOIN departments d_1
          WHERE d_1.is_active
        UNION
         SELECT data_keys.report_month,
            data_keys.department_id
           FROM data_keys
        )
 SELECT k.report_month,
    k.department_id,
    d.name AS department_name,
    COALESCE(ap.completed_sessions, 0) AS completed_sessions,
    COALESCE(ap.cancelled_sessions, 0) AS cancelled_sessions,
    COALESCE(ap.no_show_sessions, 0) AS no_show_sessions,
    ap.avg_session_price,
    (COALESCE(ap.earned_revenue, 0::numeric) + COALESCE(cr.cancellation_revenue, 0::numeric)) AS earned_revenue,
    COALESCE(l.income, 0::numeric) AS income,
    COALESCE(l.direct_expenses, 0::numeric) AS direct_expenses,
    COALESCE(al.allocated_expenses, 0::numeric) AS allocated_expenses,
    COALESCE(p.payroll_expense, 0::numeric) AS payroll_expense,
    COALESCE(adj.payroll_adjustments, 0::numeric) AS payroll_adjustments,
    COALESCE(sal.expected_payroll, 0::numeric) AS expected_payroll,
    GREATEST(COALESCE(p.payroll_expense, 0::numeric) + COALESCE(adj.payroll_adjustments, 0::numeric), COALESCE(sal.expected_payroll, 0::numeric)) AS payroll_cost,
    COALESCE(l.manual_salary_entries, 0::numeric) AS manual_salary_entries,
    COALESCE(l.direct_expenses, 0::numeric) + COALESCE(al.allocated_expenses, 0::numeric) + GREATEST(COALESCE(p.payroll_expense, 0::numeric) + COALESCE(adj.payroll_adjustments, 0::numeric), COALESCE(sal.expected_payroll, 0::numeric)) AS total_expenses,
    (COALESCE(ap.earned_revenue, 0::numeric) + COALESCE(cr.cancellation_revenue, 0::numeric)) - (COALESCE(l.direct_expenses, 0::numeric) + COALESCE(al.allocated_expenses, 0::numeric) + GREATEST(COALESCE(p.payroll_expense, 0::numeric) + COALESCE(adj.payroll_adjustments, 0::numeric), COALESCE(sal.expected_payroll, 0::numeric))) AS net_result,
    COALESCE(l.income, 0::numeric) - (COALESCE(l.direct_expenses, 0::numeric) + COALESCE(al.allocated_expenses, 0::numeric) + GREATEST(COALESCE(p.payroll_expense, 0::numeric) + COALESCE(adj.payroll_adjustments, 0::numeric), COALESCE(sal.expected_payroll, 0::numeric))) AS cash_net_result
   FROM keys k
     LEFT JOIN departments d ON d.id = k.department_id
     LEFT JOIN appt ap ON ap.report_month = k.report_month AND NOT ap.department_id IS DISTINCT FROM k.department_id
     LEFT JOIN ledger l ON l.report_month = k.report_month AND NOT l.department_id IS DISTINCT FROM k.department_id
     LEFT JOIN allocated al ON al.report_month = k.report_month AND NOT al.department_id IS DISTINCT FROM k.department_id
     LEFT JOIN payroll p ON p.report_month = k.report_month AND NOT p.department_id IS DISTINCT FROM k.department_id
     LEFT JOIN adjustments adj ON adj.report_month = k.report_month AND NOT adj.department_id IS DISTINCT FROM k.department_id
     LEFT JOIN salary sal ON sal.report_month = k.report_month AND NOT sal.department_id IS DISTINCT FROM k.department_id
     LEFT JOIN cancel_rev cr ON cr.report_month = k.report_month AND NOT cr.department_id IS DISTINCT FROM k.department_id
  WHERE sanad_user_role() = ANY (ARRAY['admin'::text, 'accountant'::text]);