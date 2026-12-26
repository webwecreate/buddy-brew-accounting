-- Back office page docs/office.html, phase 2: edit and delete saved records, every change can be taken back.
-- Functions only, no table is changed. They run with the caller's own rights (RLS still applies, owner only).
-- Every change is one row in acc_answers with a type that starts with "edit_"; "undo" keeps the record before and after.
--   edit_bill / edit_asset / edit_owner / edit_product / edit_merge / edit_delete   a change
--   edit_undone                                                                     a note that a change was taken back
begin;

create or replace function public.acc_list(j jsonb) returns jsonb language sql immutable as $$
  select case when jsonb_typeof(j) = 'array' then j else '[]'::jsonb end
$$;

-- one record with everything that belongs to it
create or replace function public.acc_bundle(p_kind text, p_id text) returns jsonb language plpgsql stable set search_path = public as $$
declare b jsonb; v_no text;
begin
  if p_kind = 'expense' then
    select to_jsonb(e), 'E-' || lpad(e.expense_no::text, 4, '0') into b, v_no from expenses e where e.id = p_id::uuid;
    if b is null then return null; end if;
    return jsonb_build_object('kind', p_kind, 'id', p_id, 'row', b,
      'items', (select coalesce(jsonb_agg(to_jsonb(i) order by i.id), '[]') from expense_items i where i.expense_id = p_id::uuid),
      'receipts', (select coalesce(jsonb_agg(to_jsonb(r) order by r.id), '[]') from expense_receipts r where r.expense_id = p_id::uuid),
      'debts', (select coalesce(jsonb_agg(to_jsonb(l) order by l.id), '[]') from liabilities l where l.creditor_type = 'owner' and l.asset_id is null and l.note ~ ('รายจ่าย ' || v_no || '(\D|$)')));
  elsif p_kind = 'asset' then
    select to_jsonb(a) into b from assets a where a.id = p_id::uuid;
    if b is null then return null; end if;
    return jsonb_build_object('kind', p_kind, 'id', p_id, 'row', b,
      'receipts', (select coalesce(jsonb_agg(to_jsonb(r) order by r.id), '[]') from asset_receipts r where r.asset_id = p_id::uuid),
      'debts', (select coalesce(jsonb_agg(to_jsonb(l) order by l.id), '[]') from liabilities l where l.asset_id = p_id::uuid),
      'entries', (select coalesce(jsonb_agg(to_jsonb(o) order by o.id), '[]') from owner_account_entries o where o.asset_id = p_id::uuid));
  elsif p_kind = 'owner' then
    select to_jsonb(o) into b from owner_account_entries o where o.id = p_id::bigint;
    if b is null then return null; end if;
    return jsonb_build_object('kind', p_kind, 'id', p_id, 'row', b);
  end if;
  raise exception 'ไม่รู้จักชนิดข้อมูล %', p_kind;
end $$;

-- what must be unchanged since the edit before it can be taken back; pictures may be added or removed in between
create or replace function public.acc_same(b jsonb, p_pictures boolean) returns jsonb language sql immutable as $$
  select case when p_pictures then b else (b - 'receipts') #- '{row,receipt_photo_path}' end
$$;

create or replace function public.acc_drop(p_kind text, p_id text) returns void language plpgsql set search_path = public as $$
declare b jsonb := acc_bundle(p_kind, p_id);
begin
  if b is null then return; end if;
  if exists (select 1 from jsonb_array_elements(acc_list(b->'debts')) d where (d->>'paid_amount')::numeric > 0 or d->>'creditor_type' <> 'owner') then raise exception 'รายการนี้มีหนี้ที่จ่ายไปแล้วผูกอยู่ ลบไม่ได้'; end if;
  delete from liabilities where id in (select (d->>'id')::uuid from jsonb_array_elements(acc_list(b->'debts')) d);
  if p_kind = 'expense' then delete from expenses where id = p_id::uuid;
  elsif p_kind = 'asset' then delete from owner_account_entries where asset_id = p_id::uuid; delete from assets where id = p_id::uuid;
  else delete from owner_account_entries where id = p_id::bigint; end if;
end $$;

-- puts a record back to what the bundle says
create or replace function public.acc_put(b jsonb) returns void language plpgsql set search_path = public as $$
declare k text := b->>'kind'; v uuid;
begin
  if k = 'owner' then
    delete from owner_account_entries where id = (b->>'id')::bigint;
    insert into owner_account_entries overriding system value select * from jsonb_populate_record(null::owner_account_entries, b->'row');
    return;
  end if;
  v := (b->>'id')::uuid;
  if k = 'expense' then
    if exists (select 1 from expenses where id = v) then
      update expenses e set expense_date = x.expense_date, vendor = x.vendor, store_name = x.store_name, note = x.note, payment_account_id = x.payment_account_id
        from jsonb_populate_record(null::expenses, b->'row') x where e.id = v;
      delete from liabilities where id in (select (d->>'id')::uuid from jsonb_array_elements(acc_list(acc_bundle(k, v::text)->'debts')) d);
      delete from expense_items where expense_id = v;
    else
      insert into expenses select * from jsonb_populate_record(null::expenses, b->'row');
      insert into expense_receipts select * from jsonb_populate_recordset(null::expense_receipts, acc_list(b->'receipts'));
    end if;
    insert into expense_items (id, expense_id, category_id, item_name, quantity, unit_price, sort_order, product_id, usage_qty)
      select id, expense_id, category_id, item_name, quantity, unit_price, sort_order, product_id, usage_qty from jsonb_populate_recordset(null::expense_items, acc_list(b->'items'));
    update expenses set amount = (b->'row'->>'amount')::numeric where id = v;           -- a bill kept as one total has no lines to add up
  else
    if exists (select 1 from assets where id = v) then
      update assets a set name = x.name, category = x.category, purchase_price = x.purchase_price, purchase_date = x.purchase_date, in_service_date = x.in_service_date, useful_life_months = x.useful_life_months,
        status = x.status, disposed_date = x.disposed_date, note = x.note, vendor = x.vendor, payment_account_id = x.payment_account_id from jsonb_populate_record(null::assets, b->'row') x where a.id = v;
      delete from liabilities where asset_id = v; delete from owner_account_entries where asset_id = v;
    else
      insert into assets select * from jsonb_populate_record(null::assets, b->'row');
      insert into asset_receipts select * from jsonb_populate_recordset(null::asset_receipts, acc_list(b->'receipts'));
    end if;
    insert into owner_account_entries overriding system value select * from jsonb_populate_recordset(null::owner_account_entries, acc_list(b->'entries'));
  end if;
  insert into liabilities select * from jsonb_populate_recordset(null::liabilities, acc_list(b->'debts'));
end $$;

-- the owner paid for it: what the shop owes follows the bill (amount, date, account)
create or replace function public.acc_debt_follow(b jsonb, p_old_acct text, p_new_acct text, p_old numeric, p_new numeric, p_day date, p_what text) returns void language plpgsql set search_path = public as $$
declare d jsonb := acc_list(b->'debts'); e jsonb := acc_list(b->'entries'); n integer := jsonb_array_length(d); own boolean := p_new_acct is not distinct from 'owner_advance'; was boolean := p_old_acct is not distinct from 'owner_advance';
begin
  if jsonb_array_length(e) > 0 then      -- put in as the owner's capital
    if p_old_acct is distinct from p_new_acct then raise exception 'ชิ้นนี้ลงเป็นทุนเจ้าของ เปลี่ยนบัญชีที่จ่ายไม่ได้'; end if;
    if p_old <> p_new then
      if jsonb_array_length(e) <> 1 or round((e->0->>'amount')::numeric, 2) <> p_old then raise exception 'ยอดในบัญชีเจ้าของไม่ตรงกับรายการนี้ ระบบแก้ตามให้ไม่ได้'; end if;
      update owner_account_entries set amount = p_new where id = (e->0->>'id')::bigint;
    end if;
    return;
  end if;
  if n = 0 then
    if own and not was then perform acc_owner_debt(p_new, p_day, p_what, case when b->>'kind' = 'asset' then (b->>'id')::uuid end); end if;
    return;
  end if;
  if was and not own then
    if exists (select 1 from jsonb_array_elements(d) x where (x->>'paid_amount')::numeric > 0 or x->>'creditor_type' <> 'owner') then raise exception 'หนี้ของรายการนี้จ่ายไปแล้ว เปลี่ยนบัญชีไม่ได้'; end if;
    delete from liabilities where id in (select (x->>'id')::uuid from jsonb_array_elements(d) x);
    return;
  end if;
  if p_old <> p_new then
    if n <> 1 or round((d->0->>'original_amount')::numeric, 2) <> p_old then raise exception 'ยอดหนี้ไม่ตรงกับรายการนี้ ระบบแก้ตามให้ไม่ได้'; end if;
    if (d->0->>'paid_amount')::numeric > 0 then raise exception 'หนี้ของรายการนี้จ่ายไปแล้ว แก้ยอดไม่ได้'; end if;
    update liabilities set original_amount = p_new where id = (d->0->>'id')::uuid;
  end if;
  if n = 1 and p_day is distinct from (b->'row'->>case when b->>'kind' = 'asset' then 'purchase_date' else 'expense_date' end)::date then update liabilities set start_date = p_day where id = (d->0->>'id')::uuid; end if;
end $$;

-- ---------- one change; the answer is what acc_undo needs
create or replace function public.acc_change(t text, k text, c text, n text, d jsonb) returns jsonb language plpgsql set search_path = public as $$
declare
  f record; b0 jsonb; b1 jsonb; made jsonb := '[]'; l jsonb; o record; p record; q record; keep uuid[] := '{}'; ord integer := 0; acct text; acc uuid; day date; ex boolean; pics text[]; a uuid; anum bigint; ow bigint;
  own numeric := 0; own_names text; total numeric; price numeric; qtyv numeric; nos text[] := '{}'; x text; v uuid; cat uuid; items jsonb;
begin
  if t = 'edit_delete' and d->>'kind' = 'bill' then
    select * into f from acc_find(d->>'ref'); b0 := acc_bundle(f.kind, f.id::text); perform acc_drop(f.kind, f.id::text);
    return jsonb_build_object('op', 'edit', 'before', jsonb_build_array(b0), 'after', '[]'::jsonb);

  elsif t = 'edit_bill' then
    select * into f from acc_find(d->>'ref');
    if f.kind <> 'expense' then raise exception 'ใช้ได้กับบิลรายจ่ายเท่านั้น'; end if;
    if f.amount <> round((d->>'was')::numeric, 2) then raise exception 'บิล % ถูกแก้จากที่อื่นแล้ว โหลดหน้าใหม่ก่อน', f.no; end if;
    b0 := acc_bundle('expense', f.id::text); acct := coalesce(nullif(d->>'account', ''), f.acct); acc := case when acct is not null then case when acct = f.acct then (b0->'row'->>'payment_account_id')::uuid else acc_account(acct) end end;
    day := (d->>'date')::date; if day is null then raise exception 'ใส่วันที่ซื้อ'; end if;
    pics := acc_photos(jsonb_build_object('expense', b0->'row', 'receipts', b0->'receipts')); ex := true;
    if jsonb_typeof(d->'lines') = 'array' then
      if jsonb_array_length(d->'lines') = 0 then raise exception 'ต้องเหลืออย่างน้อย 1 รายการ ถ้าไม่เอาบิลนี้ให้กดลบบิล'; end if;
      total := 0;
      for l in select * from jsonb_array_elements(d->'lines') loop
        if coalesce(btrim(l->>'name'), '') = '' or not coalesce((l->>'qty')::numeric > 0 and (l->>'paid')::numeric >= 0, false) or coalesce(l->>'type', '') not in ('use', 'asset', 'own') then raise exception 'มีรายการที่กรอกไม่ครบ'; end if;
        total := total + (l->>'paid')::numeric; if l->>'type' = 'use' and l->>'id' <> '' then keep := keep || (l->>'id')::uuid; end if;
      end loop;
      if abs(total - (d->>'total')::numeric) > 0.01 then raise exception 'ยอดรวมไม่ตรงกับรายการ'; end if;
      ex := exists (select 1 from jsonb_array_elements(d->'lines') y where y->>'type' = 'use');
      if not ex then perform acc_drop('expense', f.id::text); else delete from expense_items where expense_id = f.id and id <> all (keep); end if;
      for l in select * from jsonb_array_elements(d->'lines') loop
        qtyv := (l->>'qty')::numeric;
        if l->>'type' = 'use' then
          cat := (select id from expense_categories where key = l->>'cat'); if cat is null then raise exception 'เลือกหมวดของ %', l->>'name'; end if;
          price := (l->>'paid')::numeric / qtyv;
          if l->>'id' <> '' then
            select * into o from expense_items where id = (l->>'id')::uuid and expense_id = f.id;
            if o.id is null then raise exception 'รายการ % ถูกแก้จากที่อื่นแล้ว โหลดหน้าใหม่ก่อน', l->>'name'; end if;
            if o.quantity = qtyv and round(o.quantity * o.unit_price, 2) = round((l->>'paid')::numeric, 2) then price := o.unit_price; end if;      -- same money: keep the exact price
            update expense_items set category_id = cat, item_name = btrim(l->>'name'), quantity = qtyv, unit_price = price, sort_order = ord, product_id = nullif(l->>'product_id', '')::uuid, usage_qty = nullif(l->>'usage', '')::numeric where id = o.id;
          else
            insert into expense_items (expense_id, category_id, item_name, quantity, unit_price, sort_order, product_id, usage_qty) values (f.id, cat, btrim(l->>'name'), qtyv, price, ord, nullif(l->>'product_id', '')::uuid, nullif(l->>'usage', '')::numeric);
          end if;
          ord := ord + 1;
        elsif l->>'type' = 'asset' then
          insert into assets (name, category, purchase_price, purchase_date, useful_life_months, note, payment_account_id, vendor, created_by)
          values (btrim(l->>'name') || case when qtyv <> 1 then ' x ' || (l->>'qty') else '' end, l->>'acat', round((l->>'paid')::numeric, 2), day, coalesce((l->>'life')::integer, 0), concat_ws(E'\n', nullif(btrim(d->>'note'), ''), case when ex then '[บิลเดียวกับ ' || f.no || ']' else '[ย้ายจาก ' || f.no || ']' end), acc, coalesce(nullif(btrim(d->>'store'), ''), nullif(btrim(d->>'vendor'), '')), auth.uid()) returning id, asset_no into a, anum;
          insert into asset_receipts (asset_id, photo_path, created_by) select a, z, auth.uid() from unnest(pics) z;
          if acct = 'owner_advance' and (l->>'paid')::numeric > 0 then perform acc_owner_debt((l->>'paid')::numeric, day, 'ทรัพย์สิน A-' || lpad(anum::text, 4, '0') || ' ' || btrim(l->>'name'), a); end if;
          made := made || jsonb_build_object('kind', 'asset', 'id', a::text); nos := nos || ('A-' || lpad(anum::text, 4, '0'));
        else own := own + (l->>'paid')::numeric; own_names := concat_ws(', ', own_names, btrim(l->>'name')); end if;
      end loop;
      if own > 0 and acct is distinct from 'owner_advance' then
        if acct is null then raise exception 'เลือกว่าจ่ายจากบัญชีไหนก่อน'; end if;
        insert into owner_account_entries (entry_date, amount, direction, description, account, payment_account_id, photo_paths, note, source)
        values (day, round(own, 2), 'debt_repay', left('ของส่วนตัว: ' || own_names, 200), upper(acct), acc, pics, concat_ws(' ', case when ex then '[บิลเดียวกับ ' else '[ย้ายจาก ' end || f.no || ']', nullif(btrim(d->>'vendor'), '')), 'office.html') returning id into ow;
        made := made || jsonb_build_object('kind', 'owner', 'id', ow::text); nos := nos || ('OW-' || ow);
      end if;
    end if;
    if ex then
      x := case when cardinality(nos) > 0 then '[บิลเดียวกับ ' || array_to_string(nos, ' ') || ']' end;
      update expenses set expense_date = day, vendor = nullif(btrim(d->>'vendor'), ''), store_name = nullif(btrim(d->>'store'), ''), note = nullif(concat_ws(E'\n', nullif(btrim(d->>'note'), ''), x), ''), payment_account_id = acc where id = f.id;
      select round(amount, 2) into total from expenses where id = f.id;
      perform acc_debt_follow(b0, f.acct, acct, f.amount, total, day, 'รายจ่าย ' || f.no || ' ' || coalesce(nullif(btrim(d->>'store'), ''), nullif(btrim(d->>'vendor'), ''), ''));
      made := jsonb_build_object('kind', 'expense', 'id', f.id::text) || made;
    end if;
    select coalesce(jsonb_agg(acc_bundle(m->>'kind', m->>'id')), '[]') into b1 from jsonb_array_elements(made) m;
    return jsonb_build_object('op', 'edit', 'before', jsonb_build_array(b0), 'after', b1, 'nos', to_jsonb(nos));

  elsif t = 'edit_asset' then
    select * into f from acc_find(d->>'ref');
    if f.kind <> 'asset' then raise exception 'ใช้ได้กับทรัพย์สินเท่านั้น'; end if;
    if f.amount <> round((d->>'was')::numeric, 2) then raise exception '% ถูกแก้จากที่อื่นแล้ว โหลดหน้าใหม่ก่อน', f.no; end if;
    b0 := acc_bundle('asset', f.id::text); acct := coalesce(nullif(d->>'account', ''), f.acct); acc := case when acct is not null then case when acct = f.acct then (b0->'row'->>'payment_account_id')::uuid else acc_account(acct) end end;
    day := (d->>'date')::date; price := round((d->>'price')::numeric, 2);
    if coalesce(btrim(d->>'name'), '') = '' or day is null or not coalesce(price >= 0, false) then raise exception 'กรอกชื่อ วันที่ และราคาให้ครบ'; end if;
    if d->>'disposed' <> '' and (d->>'disposed')::date < day then raise exception 'วันที่เลิกใช้อยู่ก่อนวันที่ซื้อ'; end if;
    update assets set name = btrim(d->>'name'), category = d->>'cat', purchase_price = price, purchase_date = day, in_service_date = nullif(d->>'start', '')::date, useful_life_months = coalesce((d->>'life')::integer, 0),
      status = case when d->>'disposed' <> '' then 'disposed' else 'active' end, disposed_date = nullif(d->>'disposed', '')::date, note = nullif(btrim(d->>'note'), ''), vendor = nullif(btrim(d->>'vendor'), ''), payment_account_id = acc where id = f.id;
    perform acc_debt_follow(b0, f.acct, acct, f.amount, price, day, 'ทรัพย์สิน ' || f.no || ' ' || btrim(d->>'name'));
    return jsonb_build_object('op', 'edit', 'before', jsonb_build_array(b0), 'after', jsonb_build_array(acc_bundle('asset', f.id::text)));

  elsif t = 'edit_owner' or (t = 'edit_delete' and d->>'kind' = 'owner') then
    b0 := acc_bundle('owner', d->>'id');
    if b0 is null or b0->'row'->>'status' <> 'active' then raise exception 'ไม่พบรายการนี้ อาจถูกลบไปแล้ว'; end if;
    if b0->'row'->>'asset_id' is not null then raise exception 'รายการนี้ผูกกับทรัพย์สิน ให้แก้ที่ทรัพย์สินชิ้นนั้น'; end if;
    if t = 'edit_delete' then update owner_account_entries set status = 'void' where id = (d->>'id')::bigint;
    else
      acct := nullif(d->>'account', ''); price := round((d->>'amount')::numeric, 2);
      if (d->>'date')::date is null or not coalesce(price > 0, false) then raise exception 'ใส่วันที่และจำนวนเงินให้ครบ'; end if;
      update owner_account_entries e set entry_date = (d->>'date')::date, amount = price, direction = d->>'dir', description = nullif(btrim(d->>'desc'), ''),
        account = case when d ? 'account' then upper(acct) else e.account end, payment_account_id = case when d ? 'account' then case when acct is not null then acc_account(acct) end else e.payment_account_id end where id = (d->>'id')::bigint;
    end if;
    return jsonb_build_object('op', 'edit', 'before', jsonb_build_array(b0), 'after', jsonb_build_array(acc_bundle('owner', d->>'id')));

  elsif t = 'edit_product' then
    select * into p from products where id = (d->>'id')::uuid; if p.id is null then raise exception 'ไม่พบสินค้านี้'; end if;
    x := btrim(d->>'name'); if coalesce(x, '') = '' then raise exception 'ใส่ชื่อสินค้า'; end if;
    if exists (select 1 from products where name = x and id <> p.id) then raise exception 'มีสินค้าชื่อ % อยู่แล้ว ถ้าเป็นตัวเดียวกันให้กดรวมสินค้าซ้ำ', x; end if;
    cat := coalesce((select id from expense_categories where key = d->>'cat'), p.category_id);
    update products set name = x, category_id = cat, active = coalesce((d->>'active')::boolean, active) where id = p.id;
    return jsonb_build_object('op', 'prod', 'id', p.id, 'old', jsonb_build_object('name', p.name, 'category_id', p.category_id, 'active', p.active), 'new', (select jsonb_build_object('name', name, 'category_id', category_id, 'active', active) from products where id = p.id));

  elsif t = 'edit_delete' and d->>'kind' = 'product' then
    select * into p from products where id = (d->>'id')::uuid; if p.id is null then raise exception 'ไม่พบสินค้านี้'; end if;
    if exists (select 1 from expense_items where product_id = p.id) then raise exception 'สินค้านี้มีบิลผูกอยู่ ลบไม่ได้ ให้เลือกเลิกใช้แทน'; end if;
    if p.recipe_name is not null then raise exception 'สินค้านี้ใช้อยู่ในสูตรเมนู ลบไม่ได้ ให้เลือกเลิกใช้แทน'; end if;
    delete from products where id = p.id;
    return jsonb_build_object('op', 'prod_del', 'row', to_jsonb(p));

  elsif t = 'edit_merge' then       -- "from" goes into "into"; what each old bill gave stays the same
    select * into p from products where id = (d->>'into')::uuid; select * into q from products where id = (d->>'from')::uuid;
    if p.id is null or q.id is null or p.id = q.id then raise exception 'เลือกสินค้า 2 ตัวที่ต่างกัน'; end if;
    if p.usage_unit_label <> q.usage_unit_label then raise exception 'หน่วยในสูตรไม่ตรงกัน (% กับ %) แก้หน่วยให้ตรงกันก่อน', p.usage_unit_label, q.usage_unit_label; end if;
    if q.recipe_name is not null and p.recipe_name is not null and q.recipe_name <> p.recipe_name then raise exception 'สองตัวนี้ใช้คนละชื่อในสูตร (% กับ %) รวมไม่ได้', p.recipe_name, q.recipe_name; end if;
    select coalesce(jsonb_agg(jsonb_build_object('id', id, 'usage_qty', usage_qty)), '[]') into items from expense_items where product_id = q.id;
    update expense_items set usage_qty = coalesce(usage_qty, quantity * q.conversion_qty), product_id = p.id where product_id = q.id;
    update products set recipe_name = coalesce(recipe_name, q.recipe_name), per_cup = coalesce(per_cup, q.per_cup) where id = p.id;
    update products set active = false where id = q.id;
    return jsonb_build_object('op', 'merge', 'into', p.id, 'from', q.id, 'active', q.active, 'recipe_name', p.recipe_name, 'per_cup', p.per_cup, 'items', items);
  end if;
  raise exception 'ไม่รู้จักคำสั่ง %', t;
end $$;

create or replace function public.acc_revert(u jsonb) returns void language plpgsql set search_path = public as $$
declare b jsonb; cur jsonb; stays boolean;
begin
  if u->>'op' = 'edit' then
    for b in select * from jsonb_array_elements(u->'after') loop
      stays := exists (select 1 from jsonb_array_elements(u->'before') y where y->>'id' = b->>'id' and y->>'kind' = b->>'kind'); cur := acc_bundle(b->>'kind', b->>'id');
      if cur is null or acc_same(cur, not stays) <> acc_same(b, not stays) then raise exception 'รายการนี้ถูกแก้อีกครั้งหลังจากนั้น ให้ย้อนกลับอันล่าสุดก่อน'; end if;
      if not stays then perform acc_drop(b->>'kind', b->>'id'); end if;
    end loop;
    for b in select * from jsonb_array_elements(u->'before') loop perform acc_put(b); end loop;
  elsif u->>'op' = 'prod' then
    update products set name = u->'old'->>'name', category_id = (u->'old'->>'category_id')::uuid, active = (u->'old'->>'active')::boolean
      where id = (u->>'id')::uuid and jsonb_build_object('name', name, 'category_id', category_id, 'active', active) = u->'new';
    if not found then raise exception 'สินค้านี้ถูกแก้อีกครั้งหลังจากนั้น ให้ย้อนกลับอันล่าสุดก่อน'; end if;
  elsif u->>'op' = 'prod_del' then insert into products select * from jsonb_populate_record(null::products, u->'row');
  elsif u->>'op' = 'merge' then
    update products set active = (u->>'active')::boolean where id = (u->>'from')::uuid; if not found then raise exception 'สินค้าที่รวมไปถูกลบแล้ว ให้ย้อนกลับการลบก่อน'; end if;
    update expense_items i set product_id = (u->>'from')::uuid, usage_qty = (y->>'usage_qty')::numeric from jsonb_array_elements(u->'items') y where i.id = (y->>'id')::uuid and i.product_id = (u->>'into')::uuid;
    update products set recipe_name = u->>'recipe_name', per_cup = (u->>'per_cup')::numeric where id = (u->>'into')::uuid;
  end if;
end $$;

-- ---------- the two entry points of the page now also know the "edit_" types
create or replace function public.acc_answer(p jsonb) returns integer language plpgsql set search_path = public as $$
declare r jsonb; u jsonb; m integer := 0;
begin
  perform acc_need_owner();
  for r in select * from jsonb_array_elements(p) loop
    if coalesce(r->>'t', '') = '' or coalesce(r->>'k', '') = '' or coalesce(r->>'c', '') = '' then raise exception 'คำตอบไม่ครบ'; end if;
    if exists (select 1 from acc_answers a where a.type = r->>'t' and a.key = r->>'k' and a.undo is not null) then raise exception 'ข้อนี้ตอบไว้แล้ว ต้องย้อนกลับก่อน'; end if;
    u := case when r->>'t' like 'edit\_%' then acc_change(r->>'t', r->>'k', r->>'c', coalesce(r->>'n', ''), coalesce(r->'d', '{}')) else acc_apply(r->>'t', r->>'k', r->>'c', coalesce(r->>'n', ''), coalesce(r->'d', '{}')) end;
    insert into acc_answers (type, key, choice, note, label, page, undo) values (r->>'t', r->>'k', r->>'c', coalesce(r->>'n', ''), coalesce(r->>'txt', ''), coalesce(r->>'w', ''), u)
    on conflict (type, key) do update set choice = excluded.choice, note = excluded.note, label = excluded.label, page = excluded.page, undo = excluded.undo, created_by = excluded.created_by, created_at = now();
    m := m + 1;
  end loop;
  return m;
end $$;

-- the page calls this one; the old acc_undo does the older kinds
create or replace function public.acc_back(p_type text, p_key text) returns void language plpgsql set search_path = public as $$
declare a record;
begin
  perform acc_need_owner();
  select * into a from acc_answers where type = p_type and key = p_key for update;
  if a.type is null then raise exception 'ไม่พบรายการนี้ อาจย้อนกลับไปแล้ว'; end if;
  if a.undo->>'op' in ('edit', 'prod', 'prod_del', 'merge') then perform acc_revert(a.undo); delete from acc_answers where type = p_type and key = p_key;
  else perform acc_undo(p_type, p_key); end if;
  if a.undo is not null then
    insert into acc_answers (type, key, choice, note, label, page) values ('edit_undone', p_type || '|' || p_key || '|' || extract(epoch from clock_timestamp()), a.type, a.note, a.label, 'hist');
  end if;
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
