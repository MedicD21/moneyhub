-- Forecast treats future set-aside contributions as spent ('spending') unless kind = 'saving'.
--
-- Today 2026-03-10. Biweekly pay anchored Fri 2026-03-06 (paydays 03-06, 03-20, 04-03, 04-17).
-- Two set-asides, 60 per paycheck, cap 150, no draws, start 03-06:
--   Fuel (spending): ledger contributes 60, 60, 30, 0, but the forecast takes 60 every future period.
--   Vault (saving):  ledger and forecast both contribute 60, 60, 30, 0.
begin;
create extension if not exists pgtap with schema extensions;
truncate public.app_settings, public.accounts, public.import_batches, public.categories,
  public.transactions, public.balance_snapshots, public.merchant_rules, public.income_sources,
  public.bills, public.bill_occurrences, public.debts, public.debt_balances, public.set_asides,
  public.debt_plans cascade;
select plan(9);

insert into auth.users (id, email) values ('11111111-1111-1111-1111-111111111111', 'owner@test.local');
select public.bootstrap_owner('owner@test.local');
set local app.today = '2026-03-10';

insert into public.accounts (id, name, kind) values ('a0000000-0000-0000-0000-000000000001', 'Checking', 'checking');
insert into public.income_sources (name, frequency, anchor_date, expected_net, deposit_account_id) values
  ('Job', 'biweekly', '2026-03-06', 2000, 'a0000000-0000-0000-0000-000000000001');

insert into public.set_asides (id, name, per_paycheck, cap, start_date) values
  ('5a000000-0000-0000-0000-000000000001', 'Fuel', 60, 150, '2026-03-06');
insert into public.set_asides (id, name, per_paycheck, cap, start_date, kind) values
  ('5a000000-0000-0000-0000-000000000002', 'Vault', 60, 150, '2026-03-06', 'saving');

select is((select kind from public.set_asides where name = 'Fuel'), 'spending', 'kind defaults to spending');
select throws_ok(
  $$update public.set_asides set kind = 'other' where name = 'Fuel'$$, '23514', null, 'kind is limited to spending or saving');

-- the real ledger still stops at the cap, for both kinds
select results_eq(
  $$select pay_date, contribution from public.set_aside_ledger('5a000000-0000-0000-0000-000000000001', '2026-04-17') order by pay_date$$,
  $$values ('2026-03-06'::date, 60::numeric), ('2026-03-20', 60), ('2026-04-03', 30), ('2026-04-17', 0)$$,
  'set_aside_ledger still caps contributions');
select results_eq(
  $$select balance from public.set_aside_position('5a000000-0000-0000-0000-000000000001')$$,
  $$values (60.00::numeric)$$, 'set_aside_position is unchanged');

-- current period: ledger contribution for both
select results_eq($$select set_asides_total from public.paycheck_plan()$$, $$values (120.00::numeric)$$,
  'current period uses the ledger contribution');

-- future periods
select results_eq($$select set_asides_total from public.paycheck_plan('2026-04-03')$$, $$values (90.00::numeric)$$,
  'future: spending takes full 60, saving the capped 30');
select results_eq($$select set_asides_total from public.paycheck_plan('2026-04-17')$$, $$values (60.00::numeric)$$,
  'future at the cap: spending still takes 60, saving takes 0');
select results_eq(
  $$select i->>'name', (i->>'amount')::numeric, (i->>'capped')::boolean, i->'balance_after' = 'null'::jsonb
      from public.paycheck_plan('2026-04-17') pp, jsonb_array_elements(pp.items) i
     where i->>'type' = 'set_aside' order by i->>'name'$$,
  $$values ('Fuel'::text, 60::numeric, false, true), ('Vault', 0, true, false)$$,
  'future spending item is not capped and has no balance; saving item keeps ledger fields');

-- the forecast sees the full contribution (period 4 = payday 04-17)
select results_eq(
  $$select obligations from public.pay_period_forecast(4, 0) where period_index = 4$$,
  $$values (60.00::numeric)$$, 'pay_period_forecast obligations include the spending set-aside every period');

select * from finish();
rollback;
