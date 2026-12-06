-- pay_period_forecast: a negative spending level is a shortfall and is never credited back to later
-- periods (migration 20261206010000_forecast_negative_levels.sql).
--
-- Today 2026-03-10, biweekly pay 2000 (paydays 03-06, 03-20, 04-03, 04-17, 05-01 ...), floor 0,
-- checking snapshot 100 on 03-09. Bills: Rent 900 monthly on the 15th, Insurance 600 due 03-12.
-- Balance path with no discretionary spending:
--   03-10 100 -> 03-12 -500 -> 03-15 -1400 -> 03-20 +2000 = 600 -> 04-03 2600 -> 04-15 1700 -> 04-17 3700
-- Phase 1: period 1 (03-06) bottoms at -1400; every later period is fine. Period 2's level is its own
--   cash, 600 (min balance from 03-20), not 600 + 1400 credited back from period 1.
-- Phase 2: add Tax 3800 due 04-24: the balance dips to 3700 - 3800 = -100 (period 4, paydays 03-20, 04-03,
--   04-17). Periods 2-4 start before that dip, so the 100 deficit is spread over the paychecks from each period
--   through period 4: -100/3, -100/2, -100/1. Nothing is credited to periods 5+.
begin;
create extension if not exists pgtap with schema extensions;
truncate public.app_settings, public.accounts, public.import_batches, public.categories,
  public.transactions, public.balance_snapshots, public.merchant_rules, public.income_sources,
  public.bills, public.bill_occurrences, public.debts, public.debt_balances, public.set_asides,
  public.debt_plans, public.envelopes cascade;
grant execute on all functions in schema extensions to anon, authenticated;
select plan(14);

insert into auth.users (id, email) values ('11111111-1111-1111-1111-111111111111', 'owner@test.local');
select public.bootstrap_owner('owner@test.local');
set local app.today = '2026-03-10';
update public.app_settings set low_balance_threshold = 0, extra_hour_net = 26.80;

insert into public.accounts (id, name, kind) values ('a0000000-0000-0000-0000-000000000001', 'Checking', 'checking');
insert into public.balance_snapshots (account_id, as_of_date, balance) values
  ('a0000000-0000-0000-0000-000000000001', '2026-03-09', 100);
insert into public.income_sources (name, frequency, anchor_date, expected_net, deposit_account_id) values
  ('Job', 'biweekly', '2026-03-06', 2000, 'a0000000-0000-0000-0000-000000000001');
insert into public.transactions (account_id, txn_date, description_raw, amount, category_id) values
  ('a0000000-0000-0000-0000-000000000001', '2026-03-06', 'PAYROLL', 2000, (select id from public.categories where name = 'Income'));
insert into public.bills (id, name, amount, is_variable, frequency, due_day, anchor_date) values
  ('e0000000-0000-0000-0000-000000000001', 'Rent',      900, false, 'monthly', 15, null),
  ('e0000000-0000-0000-0000-000000000002', 'Insurance', 600, false, 'annual', null, '2025-03-12');
select public.ensure_bill_occurrences('2026-12-31');

-- ---- Phase 1: negative current period, positive later periods
select results_eq($$select safe_to_spend, shortfall from public.pay_period_forecast(7, 6) where period_index = 1$$,
  $$values (-1400.00::numeric, true)$$, 'period 1 is a shortfall at its lowest balance');
select results_eq($$select safe_to_spend, shortfall from public.pay_period_forecast(7, 6) where period_index = 2$$,
  $$values (600.00::numeric, false)$$, 'period 2 level is its own 600; period 1''s deficit is not credited back (old: 2000)');
select is((select count(*)::int from public.pay_period_forecast(7, 6) where period_index > 1 and shortfall),
  0, 'no later period is flagged when only period 1 is short');
select is((select carry_out from public.pay_period_forecast(7, 6) where period_index = 1),
  -1400.00::numeric, 'a short period carries its real (negative) cash out, not a phantom 0');
select is((select extra_hours_needed from public.v_pay_period_forecast where period_index = 1),
  52.5::numeric, 'period 1 extra hours cover the 1400 deficit: ceil(1400 / 26.80 x 2) / 2');

-- ---- Phase 2: a later dip below the floor
insert into public.bills (id, name, amount, is_variable, frequency, due_day, anchor_date) values
  ('e0000000-0000-0000-0000-000000000003', 'Tax', 3800, false, 'annual', null, '2025-04-24');
select public.ensure_bill_occurrences('2026-12-31');

select results_eq(
  $$select period_index, safe_to_spend, shortfall from public.pay_period_forecast(7, 6) where period_index between 2 and 5 order by 1$$,
  $$values (2, -33.33::numeric, true), (3, -50.00, true), (4, -100.00, true), (5, 1500.00, false)$$,
  'a shortfall is spread over the paychecks to the dip (-100/3, -100/2, -100); later periods are not short');
select results_eq(
  $$select binding_date, binding_balance from public.pay_period_forecast(7, 6) where period_index = 2$$,
  $$values ('2026-04-24'::date, -100.00::numeric)$$, 'the dip is the binding point for periods 2-4');
select results_eq(
  $$select period_index, extra_hours_needed from public.v_pay_period_forecast where period_index between 2 and 4 order by 1$$,
  $$values (2, 4.0::numeric), (3, 4.0), (4, 4.0)$$,
  'extra hours cover the deficit at the binding date: ceil(100 / 26.80 x 2) / 2 = 4');
select is((select extra_hours_needed from public.v_pay_period_forecast where period_index = 5), null,
  'no extra hours when the period is not short');
select is((select extra_hours_needed from public.v_pay_period_forecast where period_index = 1),
  52.5::numeric, 'period 1 hint is unchanged');

-- invariants
select is((select count(*)::int from public.pay_period_forecast(7, 6) f
            where abs(f.cash_before_spending - greatest(f.safe_to_spend, 0) - f.carry_out) > 0.02),
  0, 'carry_out = cash before spending minus the (non-negative) spending allowed');
select is((select count(*)::int from (
             select f.period_index, f.carry_out,
                    lag(f.carry_out) over (order by f.period_index) + f.hold_for_later as chained
               from public.pay_period_forecast(7, 6) f) t
            where t.period_index > 1 and abs(t.carry_out - t.chained) > 0.02),
  0, 'carry_out still chains from hold_for_later');

select ok(not has_table_privilege('anon', 'public.v_pay_period_forecast', 'select'), 'anon still cannot read the view');
select ok((select coalesce(c.reloptions, '{}') @> array['security_invoker=true'] from pg_class c where c.oid = 'public.v_pay_period_forecast'::regclass),
  'the view is still security_invoker');

select * from finish();
rollback;
