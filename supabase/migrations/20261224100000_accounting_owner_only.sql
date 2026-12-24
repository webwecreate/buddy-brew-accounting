-- Accounting tables and receipt pictures: owner only.
--
-- Before: every logged-in account (including CRM staff logins, same Supabase project) could read, edit and delete them.
-- After:  only accounts with role 'owner' in public.app_user_roles.
-- Not changed: CRM tables, the member-photos bucket, tables that already use has_app_role(), table grants, any data.
-- To let another account in later: add a row to app_user_roles and widen the policies in a new migration.
--
-- Apply by hand (this repo does not auto-apply): supabase db query --linked -f <this file>
-- Everything is one transaction: if a check fails, nothing changes.

begin;

-- 1) Stop if no owner login exists, otherwise everybody would be locked out of the web pages.
do $$
begin
  if not exists (
    select 1 from public.app_user_roles r join auth.users u on u.id = r.user_id where r.role = 'owner'
  ) then
    raise exception 'no owner account in app_user_roles: nothing changed';
  end if;
end $$;

-- 2) Tables. "(select ...)" makes Postgres check the role once per query instead of once per row.
do $$
declare
  t text;
begin
  foreach t in array array[
    'expenses', 'expense_items', 'expense_receipts', 'expense_categories',
    'income_entries', 'income_channels', 'payment_accounts', 'products',
    'assets', 'asset_receipts',
    'liabilities', 'liability_payments', 'liability_payment_receipts'
  ] loop
    execute format(
      'alter policy %I on public.%I to authenticated
         using ((select public.has_app_role(array[''owner''])))
         with check ((select public.has_app_role(array[''owner''])))',
      t || ' authenticated full access', t);
    execute format('alter policy %I on public.%I rename to %I',
      t || ' authenticated full access', t, t || ' owner only');
  end loop;
end $$;

-- 3) Receipt pictures (private bucket "receipts"). Supabase owns storage.objects and refuses policy renames there,
--    so the old names ("receipts authenticated ...") stay although the rule is now owner only.
alter policy "receipts authenticated select" on storage.objects
  using (bucket_id = 'receipts' and (select public.has_app_role(array['owner'])));
alter policy "receipts authenticated insert" on storage.objects
  with check (bucket_id = 'receipts' and (select public.has_app_role(array['owner'])));
alter policy "receipts authenticated update" on storage.objects
  using (bucket_id = 'receipts' and (select public.has_app_role(array['owner'])))
  with check (bucket_id = 'receipts' and (select public.has_app_role(array['owner'])));
alter policy "receipts authenticated delete" on storage.objects
  using (bucket_id = 'receipts' and (select public.has_app_role(array['owner'])));

-- 4) Stop (and undo everything) if any policy on these tables or this bucket is still open.
do $$
declare
  open_left text;
begin
  select string_agg(schemaname || '.' || tablename || ' / ' || policyname, ', ')
    into open_left
  from pg_policies
  where (
      (schemaname = 'public' and tablename = any (array[
        'expenses', 'expense_items', 'expense_receipts', 'expense_categories',
        'income_entries', 'income_channels', 'payment_accounts', 'products',
        'assets', 'asset_receipts',
        'liabilities', 'liability_payments', 'liability_payment_receipts']))
      or (schemaname = 'storage' and tablename = 'objects'
          and coalesce(qual, '') || coalesce(with_check, '') not like '%member-photos%')
    )
    and (
      (qual is not null and qual not like '%has_app_role%')
      or (with_check is not null and with_check not like '%has_app_role%')
      or (qual is null and with_check is null)
    );
  if open_left is not null then
    raise exception 'policies still open, nothing changed: %', open_left;
  end if;
end $$;

commit;
