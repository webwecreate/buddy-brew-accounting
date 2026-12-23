-- เลขที่ทรัพย์สิน (running number) แสดงเป็น A-0001 ใช้อ้างอิงกับสลิป / statement / รายการรายจ่าย (E-xxxx) ได้ตรงกัน
-- แถวเก่าได้เลขเรียงตามวันที่ซื้อ แถวใหม่ได้เลขต่อเอง เลขไม่ถูกใช้ซ้ำเมื่อลบแถว
alter table assets add column if not exists asset_no bigint;
create sequence if not exists assets_asset_no_seq owned by assets.asset_no;
with o as (select id, row_number() over (order by purchase_date, created_at, id) n from assets where asset_no is null)
update assets a set asset_no = o.n from o where o.id = a.id;
select setval('assets_asset_no_seq', (select coalesce(max(asset_no), 0) from assets) + 1, false);
alter table assets alter column asset_no set default nextval('assets_asset_no_seq');
alter table assets alter column asset_no set not null;
create unique index if not exists assets_asset_no_key on assets (asset_no);
grant usage, select on sequence assets_asset_no_seq to authenticated;
grant usage, select on sequence assets_asset_no_seq to service_role;
