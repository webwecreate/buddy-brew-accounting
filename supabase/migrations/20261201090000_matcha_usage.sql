-- Matcha usage log (2026-12-01): which matcha bag was used when and at what cost per gram, so the dashboard can show
-- matcha cost per cup by month (same idea as bean_usage_periods for coffee beans). Data is loaded separately.
-- Names avoid CRM tables (buddy-platform). Apply: supabase db query --linked -f <abs path>
begin;

create table if not exists public.matcha_usage_periods (
  id           bigint generated always as identity primary key,
  start_date   date not null,
  end_date     date check (end_date is null or end_date >= start_date),   -- null = still in use / unknown
  use_for      text not null check (use_for in ('clear', 'milk', 'both')), -- both = used for either drink
  product_name text not null,
  brand        text,
  grams        numeric(10,1) not null check (grams > 0),                  -- size of the bag/lot; spread evenly over the period
  cost_per_g   numeric(10,4) not null check (cost_per_g >= 0),
  bill_no      text,
  in_use       boolean not null default false,
  is_backup    boolean not null default false,
  source       text,
  note         text,
  created_at   timestamptz not null default now()
);
comment on table public.matcha_usage_periods is 'One row per matcha bag. grams are spread evenly from start_date up to (not including) end_date.';
create unique index if not exists matcha_usage_periods_lot_uq
  on public.matcha_usage_periods (coalesce(bill_no, ''), start_date, product_name);

alter table public.matcha_usage_periods enable row level security;
create policy matcha_usage_periods_select on public.matcha_usage_periods for select to authenticated
  using (public.has_app_role(array['owner', 'manager']));
create policy matcha_usage_periods_write on public.matcha_usage_periods for all to authenticated
  using (public.has_app_role(array['owner'])) with check (public.has_app_role(array['owner']));
grant select, insert, update, delete on public.matcha_usage_periods to authenticated;
revoke all on public.matcha_usage_periods from anon;

notify pgrst, 'reload schema';
commit;
