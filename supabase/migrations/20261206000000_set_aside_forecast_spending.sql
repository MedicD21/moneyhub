-- Forecast: future set-aside contributions assume the money is spent.
-- set_aside_ledger caps contributions at (cap - balance_before) and future draws are always 0 (future
-- transactions do not exist), so the forecast assumed set-asides are never spent and stopped taking
-- money once the cap was reached (Fuel 60/cap 150: 60, 60, 30, then 0). Safe-to-spend in later periods
-- was overstated by the missing contributions.
--   * set_asides.kind: 'spending' (default; spent each period) or 'saving' (keeps cap-and-stop).
--   * paycheck_plan: periods after the current one take the full per_paycheck for 'spending'
--     set-asides. Current/past periods, set_aside_ledger, set_aside_position and v_set_asides are
--     unchanged, so the real balance still stops at the cap. Future item balance_after is null.
-- Only the set-aside block of paycheck_plan changes: it is patched in place (like 20261127200000) so
-- later edits to the function (extra-debt targets, ...) are kept; the patch raises if the block is not found.
-- Existing rows default to 'spending'. 'saving' is set by SQL (the web write functions are unchanged).

alter table public.set_asides
  add column kind text not null default 'spending' check (kind in ('spending', 'saving'));
comment on column public.set_asides.kind is
  'spending = assumed spent each period in the forecast (full per_paycheck); saving = forecast keeps cap-and-stop.';

do $mig$
declare
  v_def text := pg_get_functiondef('public.paycheck_plan(date)'::regprocedure);
  v_old text := $old$  select coalesce(sum(l.contribution), 0),
         coalesce(jsonb_agg(jsonb_build_object(
           'type', 'set_aside', 'id', sa.id, 'name', sa.name, 'amount', l.contribution,
           'per_paycheck', sa.per_paycheck, 'cap', sa.cap, 'balance_after', l.balance_after,
           'capped', l.contribution < sa.per_paycheck)
           order by sa.name) filter (where sa.per_paycheck > 0), '[]')
    into v_sets, i_sets
  from public.set_asides sa
  cross join lateral public.set_aside_ledger(sa.id, v_start) l
  where sa.is_active and l.pay_date = v_start;$old$;
  v_new text := $new$  -- Current and past periods use the rollover ledger (contribution shrinks at the cap). Future periods:
  -- a 'spending' set-aside is assumed spent each period, so it takes the full per_paycheck (balance unknown,
  -- null); a 'saving' one keeps the ledger's cap-and-stop.
  select coalesce(sum(x.amt), 0),
         coalesce(jsonb_agg(jsonb_build_object(
           'type', 'set_aside', 'id', sa.id, 'name', sa.name, 'amount', x.amt,
           'per_paycheck', sa.per_paycheck, 'cap', sa.cap, 'balance_after', x.bal,
           'capped', x.amt < sa.per_paycheck)
           order by sa.name) filter (where sa.per_paycheck > 0), '[]')
    into v_sets, i_sets
  from public.set_asides sa
  cross join lateral public.set_aside_ledger(sa.id, v_start) l
  cross join lateral (
    select case when v_start > v_today and sa.kind = 'spending' then sa.per_paycheck
                else l.contribution end as amt,
           case when v_start > v_today and sa.kind = 'spending' then null
                else l.balance_after end as bal
  ) x
  where sa.is_active and l.pay_date = v_start;$new$;
begin
  if position(v_old in v_def) = 0 then
    raise exception 'paycheck_plan set-aside block not found; edit manually';
  end if;
  execute replace(v_def, v_old, v_new);
end $mig$;

comment on function public.paycheck_plan(date) is
  'Per-paycheck plan. Set-asides: ledger contribution for current/past periods; full per_paycheck for future periods of kind spending.';
