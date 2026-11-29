-- مستندات المرضى والموظفين: جدول + Storage خاص + سياسات وصول.
-- اقتراح فقط: لم يُطبَّق. Rollback في آخر الملف.

-- 1) دالة الدور (آمنة، لا تعتمد على دوال أخرى)
create or replace function public.sanad_doc_role() returns text
language sql stable security definer set search_path=public as $$
  select role from public.staff_profiles where user_id=auth.uid() and coalesce(is_active,true)
$$;
revoke all on function public.sanad_doc_role() from public;
grant execute on function public.sanad_doc_role() to authenticated;

-- 2) الجدول
create table if not exists public.sanad_documents(
  id uuid primary key default gen_random_uuid(),
  owner_type text not null check (owner_type in ('patient','employee')),
  owner_id uuid not null,
  category text not null default 'other',
  title text,
  file_name text not null,
  storage_path text not null unique,
  mime_type text,
  size_bytes bigint check (size_bytes is null or size_bytes<=10485760),
  uploaded_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  deleted_at timestamptz,
  deleted_by uuid
);
create index if not exists sanad_documents_owner_idx on public.sanad_documents(owner_type,owner_id) where deleted_at is null;
alter table public.sanad_documents enable row level security;

-- مستندات المريض: المدير + السكرتارية + الاستقبال (رفع وعرض)، ومدير القسم (عرض فقط). مستندات الموظف: المدير فقط.
drop policy if exists sanad_documents_select on public.sanad_documents;
create policy sanad_documents_select on public.sanad_documents for select to authenticated using (
  (owner_type='patient' and public.sanad_doc_role() in ('admin','secretary','receptionist','technical_manager'))
  or (owner_type='employee' and public.sanad_doc_role()='admin'));
drop policy if exists sanad_documents_insert on public.sanad_documents;
create policy sanad_documents_insert on public.sanad_documents for insert to authenticated with check (
  uploaded_by=auth.uid() and (
  (owner_type='patient' and public.sanad_doc_role() in ('admin','secretary','receptionist'))
  or (owner_type='employee' and public.sanad_doc_role()='admin')));
-- الحذف المنطقي (deleted_at) للمدير فقط. لا حذف فعلي.
drop policy if exists sanad_documents_update on public.sanad_documents;
create policy sanad_documents_update on public.sanad_documents for update to authenticated
  using (public.sanad_doc_role()='admin') with check (public.sanad_doc_role()='admin');

-- 3) Storage: bucket خاص (بدون رابط عام)، 10MB، أنواع محددة
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('sanad-documents','sanad-documents',false,10485760,
  array['application/pdf','image/jpeg','image/png','image/webp','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document'])
on conflict (id) do update set public=false,file_size_limit=10485760,allowed_mime_types=excluded.allowed_mime_types;

drop policy if exists sanad_docs_storage_read on storage.objects;
create policy sanad_docs_storage_read on storage.objects for select to authenticated using (
  bucket_id='sanad-documents' and exists(
    select 1 from public.sanad_documents d where d.storage_path=storage.objects.name and d.deleted_at is null));
drop policy if exists sanad_docs_storage_insert on storage.objects;
create policy sanad_docs_storage_insert on storage.objects for insert to authenticated with check (
  bucket_id='sanad-documents' and (
    ((storage.foldername(name))[1]='patient' and public.sanad_doc_role() in ('admin','secretary','receptionist'))
    or ((storage.foldername(name))[1]='employee' and public.sanad_doc_role()='admin')));
-- لا سياسة update/delete على الملفات: الحذف منطقي فقط من الجدول.

-- Rollback:
-- drop policy sanad_docs_storage_read on storage.objects; drop policy sanad_docs_storage_insert on storage.objects;
-- delete from storage.buckets where id='sanad-documents';  -- بعد حذف الملفات
-- drop table public.sanad_documents; drop function public.sanad_doc_role();
