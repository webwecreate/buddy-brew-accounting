-- Owner ledger (2026-12-17): record repayments and offsets between the owner and the shop in the
-- existing owner_account_entries table, with slip photos. Additive only; RLS policies are unchanged
-- (read = owner/manager, write = owner, from 20261128120000_dashboard_v1.sql).
--   owner_owes_shop = owner used shop money for personal spending
--   settlement      = owner paid money back to the shop
--   shop_owes_owner = owner paid for the shop, not recorded as a bill + liability
--   debt_repay      = shop paid money back to the owner (reduces the owner liabilities)
--   offset          = both balances reduced by the same amount, no money moves
--   drawing         = owner salary / withdrawal
--   capital         = owner contribution
-- Apply: supabase db query --linked -f <abs path of this file>
begin;

alter table public.owner_account_entries drop constraint if exists owner_account_entries_direction_check;
alter table public.owner_account_entries add constraint owner_account_entries_direction_check
  check (direction in ('owner_owes_shop', 'shop_owes_owner', 'settlement', 'debt_repay', 'offset', 'capital', 'drawing'));

alter table public.owner_account_entries add column if not exists photo_paths text[] not null default '{}';
comment on column public.owner_account_entries.photo_paths is 'Slip/evidence paths in the private receipts bucket.';

notify pgrst, 'reload schema';
commit;
