-- Sanad: مستندات الموظفين والمرضى
-- جدول public.sanad_documents + باكِت تخزين خاص sanad-documents + الصلاحيات.
-- المسار داخل الباكِت: patients/<patient_id>/<file> أو employees/<employee_id>/<file>

-- 1) الجدول
create table if not exists public.sanad_documents (
  id           uuid primary key default gen_random_uuid(),
  patient_id   uuid references public.patients(id) on delete cascade,
  employee_id  uuid references public.sanad_employees(id) on delete cascade,
  title        text not null,
  doc_type     text not null default 'other',
  storage_path text not null unique,
  file_name    text not null,
  mime_type    text,
  file_size    bigint,
  notes        text,
  uploaded_by  uuid default auth.uid(),
  created_at   timestamptz not null default now(),
  constraint sanad_documents_one_owner check ((patient_id is not null) <> (employee_id is not null))
);

create index if not exists sanad_documents_patient_idx  on public.sanad_documents (patient_id);
create index if not exists sanad_documents_employee_idx on public.sanad_documents (employee_id);

alter table public.sanad_documents enable row level security;
grant select, insert, update, delete on public.sanad_documents to authenticated;

-- 2) صلاحيات الجدول
-- المدير: كل حاجة. السكرتيرة: مستندات المرضى. المعالج والمدير الفني: قراءة مرضى أقسامهم. المحاسب: لا شيء.
drop policy if exists sanad_documents_select on public.sanad_documents;
create policy sanad_documents_select on public.sanad_documents
  for select to authenticated
  using (
    public.is_admin()
    or (patient_id is not null and public.sanad_is_admin_or_secretary())
    or (patient_id is not null and exists (
          select 1 from public.patients p
          where p.id = sanad_documents.patient_id
            and public.sanad_can_access_department(p.department_id)))
  );

drop policy if exists sanad_documents_insert on public.sanad_documents;
create policy sanad_documents_insert on public.sanad_documents
  for insert to authenticated
  with check (
    uploaded_by = auth.uid()
    and (public.is_admin() or (patient_id is not null and public.sanad_user_role() = 'secretary'))
  );

drop policy if exists sanad_documents_update on public.sanad_documents;
create policy sanad_documents_update on public.sanad_documents
  for update to authenticated
  using (public.is_admin() or (patient_id is not null and public.sanad_user_role() = 'secretary'))
  with check (public.is_admin() or (patient_id is not null and public.sanad_user_role() = 'secretary'));

drop policy if exists sanad_documents_delete on public.sanad_documents;
create policy sanad_documents_delete on public.sanad_documents
  for delete to authenticated
  using (public.is_admin() or (patient_id is not null and public.sanad_user_role() = 'secretary'));

-- 3) الباكِت الخاص + صلاحيات الملفات
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'sanad-documents', 'sanad-documents', false, 10485760,
  array['application/pdf','image/jpeg','image/png','image/webp','image/heic','image/heif',
        'application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        'application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet']
)
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists sanad_documents_objects_select on storage.objects;
create policy sanad_documents_objects_select on storage.objects
  for select to authenticated
  using (
    bucket_id = 'sanad-documents' and (
      public.is_admin()
      or ((storage.foldername(name))[1] = 'patients' and public.sanad_user_role() = 'secretary')
      or ((storage.foldername(name))[1] = 'patients' and exists (
            select 1 from public.patients p
            where p.id::text = (storage.foldername(name))[2]
              and public.sanad_can_access_department(p.department_id)))
    )
  );

drop policy if exists sanad_documents_objects_insert on storage.objects;
create policy sanad_documents_objects_insert on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'sanad-documents'
    and (public.is_admin() or ((storage.foldername(name))[1] = 'patients' and public.sanad_user_role() = 'secretary'))
  );

drop policy if exists sanad_documents_objects_update on storage.objects;
create policy sanad_documents_objects_update on storage.objects
  for update to authenticated
  using (bucket_id = 'sanad-documents' and public.is_admin())
  with check (bucket_id = 'sanad-documents' and public.is_admin());

drop policy if exists sanad_documents_objects_delete on storage.objects;
create policy sanad_documents_objects_delete on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'sanad-documents'
    and (public.is_admin() or ((storage.foldername(name))[1] = 'patients' and public.sanad_user_role() = 'secretary'))
  );
