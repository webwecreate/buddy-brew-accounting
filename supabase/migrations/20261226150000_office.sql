-- Back office page docs/office.html: answers, purchases and pictures are saved by the page itself.
-- Additive only: 3 new tables (owner only) and functions that run with the caller's own rights (RLS still applies).
--   acc_snapshot  result of the evidence matcher (built on the shop PC from slips, statements, POS and Grab files)
--   acc_answers   one row per answer; "undo" holds what is needed to put everything back
--   acc_drafts    pictures kept for later, bill not filled in yet
begin;

create table if not exists public.acc_snapshot (
  id integer primary key default 1 check (id = 1),
  built_at timestamptz not null default now(),
  data jsonb not null
);
create table if not exists public.acc_answers (
  type text not null,
  key text not null,
  choice text not null,
  note text not null default '',
  label text not null default '',
  page text not null default '',
  undo jsonb,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  primary key (type, key)
);
create table if not exists public.acc_drafts (
  id uuid primary key default gen_random_uuid(),
  data jsonb not null,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

do $$
declare t text;
begin
  foreach t in array array['acc_snapshot', 'acc_answers', 'acc_drafts'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on table public.%I from anon', t);
    execute format('grant select, insert, update, delete on table public.%I to authenticated', t);
    execute format('drop policy if exists %I on public.%I', t || ' owner only', t);
    execute format('create policy %I on public.%I for all to authenticated
      using ((select public.has_app_role(array[''owner'']))) with check ((select public.has_app_role(array[''owner''])))', t || ' owner only', t);
  end loop;
end $$;

-- ---------- helpers
create or replace function public.acc_need_owner() returns void language plpgsql stable set search_path = public as $$
begin
  if not public.has_app_role(array['owner']) then raise exception 'เฉพาะเจ้าของเท่านั้น'; end if;
end $$;

create or replace function public.acc_account(p_key text) returns uuid language plpgsql stable set search_path = public as $$
declare v uuid;
begin
  select id into v from payment_accounts where key = p_key and active;
  if v is null then raise exception 'ไม่พบบัญชี %', p_key; end if;
  return v;
end $$;

-- the owner paid for the shop: the shop owes the owner (same shape as the existing rows)
create or replace function public.acc_owner_debt(p_amount numeric, p_date date, p_what text, p_asset uuid) returns uuid language plpgsql set search_path = public as $$
declare v uuid; who text;
begin
  select creditor_name into who from liabilities where creditor_type = 'owner' order by created_at desc limit 1;
  insert into liabilities (creditor_type, creditor_name, asset_id, original_amount, start_date, note, created_by)
  values ('owner', coalesce(who, 'เจ้าของ'), p_asset, round(p_amount, 2), p_date, 'เจ้าของออกเงินส่วนตัวไปก่อน — ' || p_what || ' (หน้าหลังบ้าน)', auth.uid()) returning id into v;
  return v;
end $$;

-- 'E-0123' or 'asset:1a2b3c4d' -> table and id
create or replace function public.acc_find(p_ref text, out kind text, out id uuid, out no text, out acct text, out amount numeric, out day date, out title text)
language plpgsql stable set search_path = public as $$
begin
  if p_ref ~ '^E-\d+$' then
    select 'expense', e.id, p_ref, a.key, round(e.amount, 2), e.expense_date, coalesce(nullif(e.store_name, ''), e.vendor, '')
      into kind, id, no, acct, amount, day, title
      from expenses e left join payment_accounts a on a.id = e.payment_account_id where e.expense_no = substr(p_ref, 3)::bigint;
  elsif p_ref ~ '^asset:[0-9a-f]{8}$' then
    select 'asset', s.id, 'A-' || lpad(s.asset_no::text, 4, '0'), a.key, round(s.purchase_price, 2), s.purchase_date, s.name
      into kind, id, no, acct, amount, day, title
      from assets s left join payment_accounts a on a.id = s.payment_account_id where left(s.id::text, 8) = substr(p_ref, 7);
  end if;
  if id is null then raise exception 'ไม่พบบิล % อาจถูกลบไปแล้ว', p_ref; end if;
end $$;

-- takes one bill out and returns everything needed to put it back
create or replace function public.acc_take_out(p_ref text) returns jsonb language plpgsql set search_path = public as $$
declare f record; b jsonb;
begin
  select * into f from acc_find(p_ref);
  if f.kind = 'expense' then
    b := jsonb_build_object('op', 'restore',
      'expense', (select to_jsonb(e) from expenses e where e.id = f.id),
      'items', (select jsonb_agg(to_jsonb(i)) from expense_items i where i.expense_id = f.id),
      'receipts', (select jsonb_agg(to_jsonb(r)) from expense_receipts r where r.expense_id = f.id),
      'debts', (select jsonb_agg(to_jsonb(l)) from liabilities l where l.creditor_type = 'owner' and l.asset_id is null and l.note ~ ('รายจ่าย ' || f.no || '(\D|$)')));
  else
    b := jsonb_build_object('op', 'restore',
      'asset', (select to_jsonb(s) from assets s where s.id = f.id),
      'receipts', (select jsonb_agg(to_jsonb(r)) from asset_receipts r where r.asset_id = f.id),
      'debts', (select jsonb_agg(to_jsonb(l)) from liabilities l where l.asset_id = f.id),
      'entries', (select jsonb_agg(to_jsonb(o)) from owner_account_entries o where o.asset_id = f.id));       -- an asset the owner put in as capital
  end if;
  if exists (select 1 from jsonb_array_elements(case when jsonb_typeof(b->'debts') = 'array' then b->'debts' else '[]' end) d where (d->>'paid_amount')::numeric > 0 or d->>'creditor_type' <> 'owner') then
    raise exception 'บิล % มีหนี้ที่จ่ายไปแล้วผูกอยู่ ลบไม่ได้', f.no;
  end if;
  delete from liabilities where id in (select (d->>'id')::uuid from jsonb_array_elements(case when jsonb_typeof(b->'debts') = 'array' then b->'debts' else '[]' end) d);
  if f.kind = 'expense' then delete from expenses where id = f.id; else delete from owner_account_entries where asset_id = f.id; delete from assets where id = f.id; end if;
  return b;
end $$;

create or replace function public.acc_photos(b jsonb) returns text[] language sql immutable as $$
  select coalesce(array_agg(distinct p), '{}') from (
    select b->'expense'->>'receipt_photo_path' p
    union all select r->>'photo_path' from jsonb_array_elements(case when jsonb_typeof(b->'receipts') = 'array' then b->'receipts' else '[]' end) r) x where p is not null
$$;

-- ---------- one answer -> what it changes; null = kept as an answer only
create or replace function public.acc_apply(t text, k text, c text, n text, d jsonb) returns jsonb language plpgsql set search_path = public as $$
declare f record; b jsonb; v uuid; i record; p record; want text; own bigint; debt uuid; frozen jsonb;
begin
  if t in ('doc_missing', 'no_outflow') then
    want := case when c = 'cash' then 'cash' when c = 'phanisa' then 'phanisa_kbank' when c = 'owner_acct' then 'owner_advance' when c like 'acct:%' then substr(c, 6) end;
    if want is not null then
      select * into f from acc_find(k);
      if f.acct = 'owner_advance' then raise exception 'บิล % เจ้าของออกเงินไว้แล้ว', f.no; end if;
      v := acc_account(want);
      if want = 'owner_advance' then
        debt := acc_owner_debt(f.amount, f.day, case when f.kind = 'expense' then 'รายจ่าย ' || f.no || ' ' || f.title else 'ทรัพย์สิน ' || f.title end, case when f.kind = 'asset' then f.id end);
      end if;
      if f.kind = 'expense' then update expenses set payment_account_id = v where id = f.id; else update assets set payment_account_id = v where id = f.id; end if;
      return jsonb_build_object('op', 'acct', 'old', f.acct, 'new', want, 'debt', debt);
    elsif c in ('delete_entry', 'duplicate') then
      return acc_take_out(k);
    elsif c = 'personal_shop_money' then
      select * into f from acc_find(k);
      if f.acct is null or f.acct = 'owner_advance' then raise exception 'บิล % ไม่ได้จ่ายด้วยเงินร้าน', f.no; end if;
      b := acc_take_out(k);
      insert into owner_account_entries (entry_date, amount, direction, description, account, payment_account_id, photo_paths, note, source)
      values (f.day, f.amount, 'debt_repay', left('ของส่วนตัว: ' || f.title, 200), upper(f.acct), acc_account(f.acct), acc_photos(b), concat_ws(' ', '[ย้ายจาก ' || f.no || ']', nullif(n, '')), 'office.html') returning id into own;
      return b || jsonb_build_object('own', own);
    end if;
  elsif t in ('link_item', 'unit_item') and c in ('link', 'unit_fix') then
    select * into i from expense_items where id = k::uuid;
    if i.id is null then raise exception 'ไม่พบรายการนี้ อาจถูกลบไปแล้ว'; end if;
    b := jsonb_build_object('op', 'item', 'product_id', i.product_id, 'usage_qty', i.usage_qty);
    if c = 'link' then
      v := nullif(d->>'product_id', '')::uuid;
      if v is null then
        insert into products (name, category_id, purchase_unit_label, usage_unit_label, conversion_qty, created_by)
        values (btrim(d->>'name'), i.category_id, d->>'pu', d->>'uu', (d->>'conv')::numeric, auth.uid()) returning id into v;
        b := b || jsonb_build_object('made', v);
      end if;
      update expense_items set product_id = v, usage_qty = (d->>'usage')::numeric where id = i.id;
      b := b || jsonb_build_object('product', v);
    else
      update expense_items set usage_qty = (d->>'usage')::numeric where id = i.id;
    end if;
    return b;
  elsif t = 'product_unit' then
    select * into p from products where id = split_part(k, ':', 1)::uuid;                -- key = product id : time, a unit can change again later
    if p.id is null then raise exception 'ไม่พบสินค้านี้'; end if;
    if p.usage_unit_label <> d->>'uu' and exists (select 1 from expense_items where product_id = p.id and (usage_qty is not null or not coalesce((d->>'past')::boolean, false))) then
      raise exception 'เปลี่ยนหน่วยในสูตรไม่ได้ เพราะมีบิลเก่านับเป็น% อยู่', p.usage_unit_label;
    end if;
    if not coalesce((d->>'past')::boolean, false) then    -- old bills keep the amount they had
      with u as (update expense_items set usage_qty = quantity * p.conversion_qty where product_id = p.id and usage_qty is null and quantity > 0 returning id) select jsonb_agg(id) into frozen from u;
    end if;
    update products set purchase_unit_label = d->>'pu', usage_unit_label = d->>'uu', conversion_qty = (d->>'conv')::numeric where id = p.id;
    return jsonb_build_object('op', 'product', 'pu', p.purchase_unit_label, 'uu', p.usage_unit_label, 'conv', p.conversion_qty, 'new', concat_ws('|', d->>'pu', d->>'uu', (d->>'conv')::numeric), 'frozen', frozen);
  end if;
  return null;
end $$;

-- p = [{t,k,c,n,txt,w,d}, ...]: all saved or none
create or replace function public.acc_answer(p jsonb) returns integer language plpgsql set search_path = public as $$
declare r jsonb; u jsonb; m integer := 0;
begin
  perform acc_need_owner();
  for r in select * from jsonb_array_elements(p) loop
    if coalesce(r->>'t', '') = '' or coalesce(r->>'k', '') = '' or coalesce(r->>'c', '') = '' then raise exception 'คำตอบไม่ครบ'; end if;
    if exists (select 1 from acc_answers a where a.type = r->>'t' and a.key = r->>'k' and a.undo is not null) then raise exception 'ข้อนี้ตอบไว้แล้ว ต้องย้อนกลับก่อน'; end if;
    u := acc_apply(r->>'t', r->>'k', r->>'c', coalesce(r->>'n', ''), coalesce(r->'d', '{}'));
    insert into acc_answers (type, key, choice, note, label, page, undo) values (r->>'t', r->>'k', r->>'c', coalesce(r->>'n', ''), coalesce(r->>'txt', ''), coalesce(r->>'w', ''), u)
    on conflict (type, key) do update set choice = excluded.choice, note = excluded.note, label = excluded.label, page = excluded.page, undo = excluded.undo, created_by = excluded.created_by, created_at = now();
    m := m + 1;
  end loop;
  return m;
end $$;

create or replace function public.acc_undo(p_type text, p_key text) returns void language plpgsql set search_path = public as $$
declare a record; u jsonb; f record; x jsonb;
begin
  perform acc_need_owner();
  select * into a from acc_answers where type = p_type and key = p_key for update;
  if a.type is null then raise exception 'ไม่พบคำตอบนี้'; end if;
  u := a.undo;
  if u->>'op' = 'acct' then
    select * into f from acc_find(p_key);
    if f.acct is distinct from u->>'new' then raise exception 'บิล % ถูกแก้บัญชีหลังจากตอบ ย้อนกลับไม่ได้', f.no; end if;
    if f.kind = 'expense' then update expenses set payment_account_id = (select id from payment_accounts where key = u->>'old') where id = f.id;
    else update assets set payment_account_id = (select id from payment_accounts where key = u->>'old') where id = f.id; end if;
    delete from liabilities where id = (u->>'debt')::uuid and paid_amount = 0;
    if u->>'debt' is not null and not found then raise exception 'หนี้ของบิลนี้มีการจ่ายแล้ว ย้อนกลับไม่ได้'; end if;
  elsif u->>'op' = 'restore' then
    if u ? 'expense' then
      insert into expenses select * from jsonb_populate_record(null::expenses, u->'expense');
      insert into expense_items (id, expense_id, category_id, item_name, quantity, unit_price, sort_order, product_id, usage_qty)
        select id, expense_id, category_id, item_name, quantity, unit_price, sort_order, product_id, usage_qty from jsonb_populate_recordset(null::expense_items, case when jsonb_typeof(u->'items') = 'array' then u->'items' else '[]' end);
      insert into expense_receipts select * from jsonb_populate_recordset(null::expense_receipts, case when jsonb_typeof(u->'receipts') = 'array' then u->'receipts' else '[]' end);
    else
      insert into assets select * from jsonb_populate_record(null::assets, u->'asset');
      insert into asset_receipts select * from jsonb_populate_recordset(null::asset_receipts, case when jsonb_typeof(u->'receipts') = 'array' then u->'receipts' else '[]' end);
      insert into owner_account_entries overriding system value select * from jsonb_populate_recordset(null::owner_account_entries, case when jsonb_typeof(u->'entries') = 'array' then u->'entries' else '[]' end);
    end if;
    insert into liabilities select * from jsonb_populate_recordset(null::liabilities, case when jsonb_typeof(u->'debts') = 'array' then u->'debts' else '[]' end);
    if u ? 'own' then delete from owner_account_entries where id = (u->>'own')::bigint; end if;
  elsif u->>'op' = 'item' then
    update expense_items set product_id = (u->>'product_id')::uuid, usage_qty = (u->>'usage_qty')::numeric where id = p_key::uuid;
    if u ? 'made' and not exists (select 1 from expense_items where product_id = (u->>'made')::uuid) then delete from products where id = (u->>'made')::uuid; end if;
  elsif u->>'op' = 'product' then
    update products set purchase_unit_label = u->>'pu', usage_unit_label = u->>'uu', conversion_qty = (u->>'conv')::numeric
      where id = split_part(p_key, ':', 1)::uuid and concat_ws('|', purchase_unit_label, usage_unit_label, conversion_qty) = u->>'new';
    if not found then raise exception 'หน่วยของสินค้านี้ถูกแก้อีกครั้งหลังจากนั้น ให้ย้อนกลับอันล่าสุดก่อน'; end if;
    update expense_items set usage_qty = null where id in (select x2::uuid from jsonb_array_elements_text(case when jsonb_typeof(u->'frozen') = 'array' then u->'frozen' else '[]' end) x2);
  end if;
  delete from acc_answers where type = p_type and key = p_key;
end $$;

-- ---------- pictures of a saved bill (the file itself is uploaded first; the file name says receipt or slip)
create or replace function public.acc_attach(p_ref text, p_paths text[]) returns void language plpgsql set search_path = public as $$
declare f record;
begin
  perform acc_need_owner();
  select * into f from acc_find(p_ref);
  if f.kind = 'expense' then insert into expense_receipts (expense_id, photo_path, created_by) select f.id, x, auth.uid() from unnest(p_paths) x;
  else insert into asset_receipts (asset_id, photo_path, created_by) select f.id, x, auth.uid() from unnest(p_paths) x; end if;
end $$;

-- takes a picture off a bill; the file stays in storage
create or replace function public.acc_detach(p_ref text, p_path text) returns void language plpgsql set search_path = public as $$
declare f record;
begin
  perform acc_need_owner();
  select * into f from acc_find(p_ref);
  if f.kind = 'expense' then
    delete from expense_receipts where expense_id = f.id and photo_path = p_path;
    update expenses set receipt_photo_path = null where id = f.id and receipt_photo_path = p_path;
  else delete from asset_receipts where asset_id = f.id and photo_path = p_path; end if;
end $$;

-- ---------- one bill: shop goods, assets and personal things together
-- p = {id, draft, date, vendor, store, account, note, source, no_receipt, total, receipts[], slips[],
--      lines:[{type: use|asset|own, name, qty, paid, cat, product_id, usage, acat, life}]}   paid = after bill discount and shipping
create or replace function public.acc_save_purchase(p jsonb) returns jsonb language plpgsql set search_path = public as $$
declare
  l jsonb; ord integer := 0; acc uuid; acct text := p->>'account'; day date := (p->>'date')::date; base uuid := (p->>'id')::uuid; ex uuid; a uuid; no bigint; nos text[] := '{}'; refs text[] := '{}';
  pics text[]; slips text[]; tot numeric := 0; own numeric := 0; own_names text; bill text := nullif(btrim(p->>'note'), ''); vend text := nullif(btrim(p->>'vendor'), ''); shop text := nullif(btrim(p->>'store'), ''); ow bigint; x text; ids uuid[] := '{}';
begin
  perform acc_need_owner();
  if base is null or day is null then raise exception 'ใส่วันที่ซื้อ'; end if;
  if jsonb_typeof(p->'lines') is distinct from 'array' or jsonb_array_length(p->'lines') = 0 then raise exception 'ใส่ของที่ซื้ออย่างน้อย 1 รายการ'; end if;
  -- the same bill sent again (answer lost on the way): say what was saved, save nothing
  select array_agg(n) into nos from (select 'E-' || lpad(expense_no::text, 4, '0') n from expenses where id = base union all select 'A-' || lpad(asset_no::text, 4, '0') from assets where id = base
    union all select 'OW-' || id from owner_account_entries where source = 'office.html' and note like '%[รับ ' || base || ']%') y;
  if nos is not null then return jsonb_build_object('nos', to_jsonb(nos), 'refs', '[]'::jsonb, 'again', true); end if;
  nos := '{}';
  acc := acc_account(acct);
  slips := array(select jsonb_array_elements_text(coalesce(p->'slips', '[]'))); pics := array(select jsonb_array_elements_text(coalesce(p->'receipts', '[]'))) || slips;
  for l in select * from jsonb_array_elements(p->'lines') loop
    if coalesce(btrim(l->>'name'), '') = '' or not coalesce((l->>'qty')::numeric > 0 and (l->>'paid')::numeric >= 0, false) or coalesce(l->>'type', '') not in ('use', 'asset', 'own') then raise exception 'มีรายการที่กรอกไม่ครบ'; end if;
    tot := tot + (l->>'paid')::numeric;
  end loop;
  if abs(tot - (p->>'total')::numeric) > 0.01 then raise exception 'ยอดรวมไม่ตรงกับรายการ'; end if;

  if exists (select 1 from jsonb_array_elements(p->'lines') y where y->>'type' = 'use') then
    ex := base;
    insert into expenses (id, expense_date, vendor, store_name, note, payment_account_id, source, created_by)
    values (ex, day, vend, shop, bill, acc, coalesce(p->>'source', 'manual'), auth.uid()) returning expense_no into no;
    nos := nos || ('E-' || lpad(no::text, 4, '0')); refs := refs || ('E-' || lpad(no::text, 4, '0'));
    insert into expense_receipts (expense_id, photo_path, created_by) select ex, z, auth.uid() from unnest(pics) z;
  end if;
  for l in select * from jsonb_array_elements(p->'lines') loop
    if l->>'type' = 'use' then
      insert into expense_items (expense_id, category_id, item_name, quantity, unit_price, sort_order, product_id, usage_qty)
      values (ex, (select id from expense_categories where key = l->>'cat'), btrim(l->>'name'), (l->>'qty')::numeric, (l->>'paid')::numeric / (l->>'qty')::numeric, ord, nullif(l->>'product_id', '')::uuid, nullif(l->>'usage', '')::numeric);
      ord := ord + 1;
    elsif l->>'type' = 'asset' then
      a := case when ex is null and cardinality(ids) = 0 then base else gen_random_uuid() end; ids := ids || a;
      insert into assets (id, name, category, purchase_price, purchase_date, useful_life_months, note, payment_account_id, vendor, created_by)
      values (a, btrim(l->>'name') || case when (l->>'qty')::numeric <> 1 then ' x ' || (l->>'qty') else '' end, l->>'acat', round((l->>'paid')::numeric, 2), day, coalesce((l->>'life')::integer, 0), bill, acc, coalesce(shop, vend), auth.uid()) returning asset_no into no;
      nos := nos || ('A-' || lpad(no::text, 4, '0')); refs := refs || ('asset:' || left(a::text, 8));
      insert into asset_receipts (asset_id, photo_path, created_by) select a, z, auth.uid() from unnest(pics) z;
      if acct = 'owner_advance' and (l->>'paid')::numeric > 0 then perform acc_owner_debt((l->>'paid')::numeric, day, 'ทรัพย์สิน A-' || lpad(no::text, 4, '0') || ' ' || btrim(l->>'name'), a); end if;
    else own := own + (l->>'paid')::numeric; own_names := concat_ws(', ', own_names, btrim(l->>'name')); end if;
  end loop;
  if ex is not null and acct = 'owner_advance' then
    perform acc_owner_debt((select amount from expenses where id = ex), day, 'รายจ่าย ' || refs[1] || ' ' || coalesce(shop, vend, ''), null);
  end if;
  if own > 0 and acct <> 'owner_advance' then       -- shop money spent on personal things: counts as paid back to the owner
    insert into owner_account_entries (entry_date, amount, direction, description, account, payment_account_id, photo_paths, note, source)
    values (day, round(own, 2), 'debt_repay', left('ของส่วนตัว: ' || own_names, 200), upper(acct), acc, pics, concat_ws(' ', case when cardinality(nos) > 0 then '[บิลเดียวกับ ' || array_to_string(nos, ' ') || ']' end, vend, bill, '[รับ ' || base || ']'), 'office.html') returning id into ow;
  end if;
  if cardinality(nos) + (own > 0)::int > 1 then
    x := '[บิลเดียวกับ ' || array_to_string(nos || case when ow is not null then array['OW-' || ow] else '{}' end, ' ') || ']';
    update expenses set note = concat_ws(E'\n', note, x) where id = ex;
    update assets set note = concat_ws(E'\n', note, x) where id = any (ids);
  end if;
  if coalesce((p->>'no_receipt')::boolean, false) then
    insert into acc_answers (type, key, choice, note, label, page) select 'doc_missing', z, 'no_receipt', 'ร้านไม่ออกใบเสร็จ', '', 'buy' from unnest(refs) z;
  end if;
  if p->>'draft' is not null then delete from acc_drafts where id = (p->>'draft')::uuid; end if;
  return jsonb_build_object('nos', to_jsonb(nos || case when ow is not null then array['OW-' || ow] else '{}' end), 'refs', to_jsonb(refs));
end $$;

do $$
declare s text;
begin
  for s in select oid::regprocedure::text from pg_proc where pronamespace = 'public'::regnamespace and proname like 'acc\_%' loop
    execute 'revoke all on function ' || s || ' from public, anon';
    execute 'grant execute on function ' || s || ' to authenticated';
  end loop;
end $$;

commit;
notify pgrst, 'reload schema';
