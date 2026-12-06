-- pay_period_forecast: a negative spending level is a shortfall, not money to spend later.
--
-- Bug 1: in the levelizing CTE (lvl) a period's level l can be negative (the balance path with zero
-- discretionary spending already dips below the floor). l was added to the cumulative spending c_prev as
-- if it were spending, so every later period was credited that amount back: with period 1 at -335.52 the
-- later periods showed (-40.45 + 335.52) / 9 = 32.79 although the zero-spending path bottoms at -40.45.
-- A period cannot un-spend, so only greatest(l, 0) is carried forward (c_prev, carry_out and
-- cash_before_spending use the same non-negative spending).
-- Negative level = spread shortfall: the deficit at the lowest point has to be brought in before it, so it is
-- spread over the paychecks from this period through the one containing that point:
-- level = (lowest balance - floor - spending so far) / paychecks to the lowest point
-- (-40.45 / 9 = -4.49 for period 2; the share grows as the dip gets closer, -40.45 in the dip's own period).
-- Bug 2: shortfall was only flagged on period 1. It is now true for every period whose level is negative.
--
-- v_pay_period_forecast.extra_hours_needed was ceil(-safe_to_spend / extra_hour_net) for the period, which
-- for a level spread over n periods is 1/n of the fix. It is now the hours that cover the deficit at the
-- binding date (floor - binding_balance, = -safe_to_spend x paychecks from the period to binding_date), to be
-- paid before binding_date. For period 1 the two are identical, so the current period is unchanged.
--
-- Not changed: v_dashboard, daily_safe_to_spend and shortfall_plan_forecast read daily_balance_forecast
-- (the actual balance path), not the levelizing CTE, and paycheck_plan / v_dashboard do not use it.
--
-- Both objects are patched in place (like 20261127200000), so later edits stay; each patch raises if its
-- text is not found. Same columns, same signature, no data touched.

do $mig$
declare
  v_def text := pg_get_functiondef('public.pay_period_forecast(integer,integer)'::regprocedure);
  v_old_lvl text := $old$  lvl (k, c_prev, l) as (
    select 1, 0::numeric,
           (select min((a.a - 0) / (a.k - 1 + 1)) from a where a.k >= 1)
    union all
    select r.k + 1, r.c_prev + r.l,
           (select min((a.a - (r.c_prev + r.l)) / (a.k - (r.k + 1) + 1)) from a where a.k >= r.k + 1)
    from lvl r
    where r.k < (select max(k) from a)
  ),$old$;
  v_new_lvl text := $new$  lvl (k, c_prev, l) as (
    -- level for period K with X already spent: the even spend that keeps every bound; when that is
    -- negative (the balance dips below the floor even with no spending) spread the deficit over the
    -- paychecks from K through the last period whose bound is that same lowest point
    select 1, 0::numeric, x.l
    from (select 1 as k, 0::numeric as c) s
    cross join lateral (
      select case when m.r >= 0 then m.r else (ak.a - s.c) / (js.j - s.k + 1) end as l
      from (select min((a.a - s.c) / (a.k - s.k + 1)) as r from a where a.k >= s.k) m,
           (select a.a from a where a.k = s.k) ak,
           (select max(a.k) as j from a
             where a.k >= s.k and a.a = (select a2.a from a a2 where a2.k = s.k)) js) x
    union all
    select r.k + 1, r.c_prev + greatest(r.l, 0), x.l
    from lvl r
    cross join lateral (select r.k + 1 as k, r.c_prev + greatest(r.l, 0) as c) s
    cross join lateral (
      select case when m.r >= 0 then m.r else (ak.a - s.c) / (js.j - s.k + 1) end as l
      from (select min((a.a - s.c) / (a.k - s.k + 1)) as r from a where a.k >= s.k) m,
           (select a.a from a where a.k = s.k) ak,
           (select max(a.k) as j from a
             where a.k >= s.k and a.a = (select a2.a from a a2 where a2.k = s.k)) js) x
    where r.k < (select max(k) from a)
  ),$new$;
begin
  -- 1. lvl: carry only non-negative levels; a negative level is spread to the lowest point
  if position(v_old_lvl in v_def) = 0 then
    raise exception 'pay_period_forecast lvl recursion not found; edit manually';
  end if;
  v_def := replace(v_def, v_old_lvl, v_new_lvl);

  -- 2. carry_out: cash left after the spending actually allowed
  if position('per.bal_end - (lvl.c_prev + lvl.l) as carry' in v_def) = 0 then
    raise exception 'pay_period_forecast carry expression not found; edit manually';
  end if;
  v_def := replace(v_def, 'per.bal_end - (lvl.c_prev + lvl.l) as carry',
                          'per.bal_end - (lvl.c_prev + greatest(lvl.l, 0)) as carry');

  -- 3. shortfall on every period with a negative level
  if position('c.k = 1 and c.a < 0,' in v_def) = 0 then
    raise exception 'pay_period_forecast shortfall expression not found; edit manually';
  end if;
  v_def := replace(v_def, 'c.k = 1 and c.a < 0,', 'round(c.l, 2) < 0,');

  -- 4. cash_before_spending = cash at the start of the period's spending
  if position('round(c.carry + c.l, 2)' in v_def) = 0 then
    raise exception 'pay_period_forecast cash_before_spending expression not found; edit manually';
  end if;
  v_def := replace(v_def, 'round(c.carry + c.l, 2)', 'round(c.carry + greatest(c.l, 0), 2)');

  execute v_def;
end $mig$;

do $mig$
declare
  v_def text := pg_get_viewdef('public.v_pay_period_forecast'::regclass, true);
  v_old text := 'ceil((- f.safe_to_spend) / s.extra_hour_net * 2::numeric) / 2::numeric';
  v_new text := 'ceil(GREATEST(f.low_balance_floor - f.binding_balance, 0::numeric) / s.extra_hour_net * 2::numeric) / 2::numeric';
begin
  if position(v_old in v_def) = 0 then
    raise exception 'v_pay_period_forecast extra_hours_needed expression not found; edit manually';
  end if;
  execute 'create or replace view public.v_pay_period_forecast with (security_invoker = true) as '
          || replace(v_def, v_old, v_new);
  execute 'alter view public.v_pay_period_forecast set (security_invoker = true)';
end $mig$;

comment on function public.pay_period_forecast(integer, integer) is
  'Levelized forecast. A period''s spending level is the most that can be spent each period without the balance path dropping below the floor; a negative level is a shortfall and is never credited back to later periods.';
