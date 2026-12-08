-- Purchase unit cost (dashboard tab "ของที่ซื้อ", back office products tab).
-- Price per usage unit of a purchase line = line_total / usage units in that line.
-- Usage units in a line = expense_items.usage_qty when set, else quantity x products.conversion_qty.
-- usage_qty exists because the same product is keyed differently on different bills
-- (for example 1 pack of 50 cups on one bill, 1,000 cups on another).

alter table public.expense_items
  add column if not exists usage_qty numeric check (usage_qty > 0);
comment on column public.expense_items.usage_qty is
  'Total usage units in this line (grams, pieces ...) of the linked product. Null = quantity x products.conversion_qty.';

alter table public.products
  add column if not exists recipe_name text,
  add column if not exists per_cup numeric check (per_cup > 0);
comment on column public.products.recipe_name is 'Ingredient name used in Recipes/recipes.md (several products can share one).';
comment on column public.products.per_cup is 'Usage units per drink when the product is used once per cup (cups, lids, straws). Null = depends on the recipe.';

notify pgrst, 'reload schema';
