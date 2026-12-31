-- Budget lines whose unused money carries over, kept in savings (James, 2026-12-31: money
-- sitting in Joint is too tempting, and savings adds a step before spending it).
--
--   1. ref.budget_lines.carry_from: the first month a monthly line keeps what it didn't spend.
--      Null (every line until now): the line resets on the 1st.
--      ref.budget_lines.kept_in_account_key: the savings account that holds the line's money.
--   2. calc.budget_status: a carry-over line's amount is this month's amount plus what carried
--      over, so "left of" reads right in the briefing and the dashboard. A line that runs past
--      all of it borrows from Shopping as before, and starts the next month from zero.
--      Also: a period that has ended keeps the amount in effect on its last day, so raising a
--      line no longer rewrites what earlier periods ran over by.
--   3. calc.budget_carry_over: the monthly amount, what carried over, spent and left.
--   4. calc.savings_set_aside: how much of a savings account belongs to those lines.
--   5. calc.emergency_fund_status: balance leaves that money out, so it never counts toward
--      the Emergency Fund ladder. Two new columns show the whole balance and the part left out.
--
-- Additive, no DROP statements. The lines, amounts and transfer are data, set from a separate
-- SQL-editor file.

-- ---------------------------------------------------------------- 1. the columns

alter table ref.budget_lines
  add column carry_from date,
  add column kept_in_account_key text,
  add constraint budget_lines_carry_from_check
    check (carry_from is null or (period = 'month' and tracked and carry_from = date_trunc('month', carry_from)::date)),
  add constraint budget_lines_kept_in_check
    check (kept_in_account_key is null or carry_from is not null);
comment on column ref.budget_lines.carry_from is
  'The first month (its 1st) whose unused money carries over to the next month. Null: the line resets each period. Copy it unchanged to a new version, or the carried money is forgotten.';
comment on column ref.budget_lines.kept_in_account_key is
  'The savings account that holds this carry-over line''s money. That money never counts as emergency savings.';
create trigger budget_lines_kept_in before insert or update of kept_in_account_key on ref.budget_lines
  for each row execute function ref.require_key('kept_in_account_key', 'ref.accounts', 'account_key', 'current');

create or replace view ref.current_budget_lines with (security_invoker = true) as
  select * from ref.budget_lines
  where valid_from <= current_date and (valid_to is null or valid_to > current_date);

-- ---------------------------------------------------------------- 2-3. carry-over and status

-- A line's amount on a day, or the given amount when no version covers that day.
create function calc._line_amount(p_line_key text, p_on date, p_else numeric)
returns numeric
language sql stable set search_path = ''
as $$
  select coalesce((select l.amount from ref.budget_lines l
                    where l.line_key = p_line_key and l.valid_from <= p_on and (l.valid_to is null or l.valid_to > p_on)
                    order by l.valid_from desc, l.id desc limit 1), p_else)
$$;
revoke all on function calc._line_amount(text, date, numeric) from public;

-- One row per carry-over line whose first month has begun. Each month ends with what it had
-- (carried over + that month's amount) less what was spent, never below zero: anything past
-- that was borrowed from Shopping in its own month.
create function calc.budget_carry_over(p_today date default null)
returns table (line_key text, name text, month date, monthly_amount numeric, carried_over numeric,
               spent numeric, "left" numeric, kept_in_account_key text)
language sql stable security definer set search_path = ''
as $$
  with recursive params as (
    select coalesce(p_today, (now() at time zone 'America/New_York')::date) as d
  ), lines as (
    select l.* from ref.current_budget_lines l, params p where l.carry_from <= p.d
  ), spend as (
    select s.line_key, date_trunc('month', s.occurred_on)::date as m, sum(s.amount) as spent
      from calc.budget_spending((select min(carry_from) from lines), (select d + 1 from params)) s
     where s.line_key in (select line_key from lines)
     group by 1, 2
  ), months as (
    select l.line_key, g::date as m,
           case when g::date = date_trunc('month', p.d)::date then l.amount
                else calc._line_amount(l.line_key, (g + interval '1 month - 1 day')::date, l.amount) end as amount,
           coalesce((select s.spent from spend s where s.line_key = l.line_key and s.m = g::date), 0) as spent
      from lines l, params p, generate_series(l.carry_from::timestamp, date_trunc('month', p.d::timestamp), interval '1 month') g
  ), pots as (
    select mo.line_key, mo.m, mo.amount, mo.spent, 0::numeric as carried
      from months mo join lines l on l.line_key = mo.line_key and l.carry_from = mo.m
    union all
    select mo.line_key, mo.m, mo.amount, mo.spent, greatest(po.carried + po.amount - po.spent, 0)
      from pots po join months mo on mo.line_key = po.line_key and mo.m = (po.m + interval '1 month')::date
  )
  select l.line_key, l.name, po.m, po.amount, po.carried, po.spent, po.carried + po.amount - po.spent, l.kept_in_account_key
    from pots po join lines l on l.line_key = po.line_key, params p
   where po.m = date_trunc('month', p.d)::date
   order by l.sort, l.line_key
$$;
comment on function calc.budget_carry_over(date) is 'Each carry-over budget line this month: its monthly amount, what carried over from earlier months, spent, left, and the savings account that holds it. Default today is Eastern.';

create or replace function calc.budget_status(p_today date default null)
returns table (line_key text, name text, period text, period_start date, period_end date,
               amount numeric, spent numeric, "left" numeric, borrows_from text,
               borrowed numeric, left_after_borrowing numeric, tracked boolean, sort smallint)
language sql stable security definer set search_path = ''
as $$
  with params as (
    select coalesce(p_today, (now() at time zone 'America/New_York')::date) as d
  ), lines as (
    select l.*, i.cadence, i.anchor_pay_date
      from ref.current_budget_lines l
      left join ref.current_income_sources i on i.income_key = l.income_key
  ), pays as (
    -- Pay dates around today for each paycheck line, from 45 days before the month began.
    select l.line_key, pd
      from lines l, params p,
           calc._pay_dates(l.cadence, l.anchor_pay_date, date_trunc('month', p.d)::date - 45, p.d + 45) pd
     where l.period = 'paycheck'
  ), periods as (
    -- Every period of every line that touches this month, with its own start and end.
    select l.line_key, date_trunc('month', p.d)::date as s, (date_trunc('month', p.d) + interval '1 month - 1 day')::date as e
      from lines l, params p where l.period = 'month'
    union all
    select x.line_key, x.pd, coalesce((select min(y.pd) from pays y where y.line_key = x.line_key and y.pd > x.pd) - 1, x.pd + 13)
      from pays x, params p
     where x.pd <= p.d and x.pd >= (select coalesce(max(z.pd), x.pd) from pays z where z.line_key = x.line_key and z.pd < date_trunc('month', p.d))
  ), spend as (
    select * from calc.budget_spending((select date_trunc('month', d)::date - 45 from params), (select d + 1 from params))
  ), per_period as (
    -- The period's amount: today's for the period we're in, the one in effect on the last day
    -- for a period that has ended. A carry-over line adds what earlier months left.
    select pr.line_key, pr.s, pr.e,
           case when pr.e < p.d then calc._line_amount(l.line_key, pr.e, l.amount) else l.amount end
             + coalesce(c.carried_over, 0) as amount,
           coalesce((select sum(sp.amount) from spend sp where sp.line_key = pr.line_key and sp.occurred_on between pr.s and pr.e), 0) as spent
      from periods pr join lines l using (line_key) cross join params p
      left join calc.budget_carry_over((select d from params)) c on c.line_key = pr.line_key
  ), now_period as (
    select pp.* from per_period pp, params p where p.d between pp.s and pp.e
  ), over_this_month as (
    -- What each borrowing line ran over by, in periods that started this month.
    select l.borrows_from as lender, sum(greatest(pp.spent - pp.amount, 0)) as over
      from per_period pp join lines l using (line_key), params p
     where l.borrows_from is not null and l.tracked and pp.s >= date_trunc('month', p.d)
     group by l.borrows_from
  )
  select l.line_key, l.name, l.period, np.s, np.e, np.amount,
         case when l.tracked then np.spent end,
         case when l.tracked then np.amount - np.spent end,
         l.borrows_from,
         case when l.tracked then coalesce(o.over, 0) end,
         case when l.tracked then np.amount - np.spent - coalesce(o.over, 0) end,
         l.tracked, l.sort
    from lines l
    join now_period np using (line_key)
    left join over_this_month o on o.lender = l.line_key
   order by l.sort, l.line_key
$$;
comment on function calc.budget_status(date) is 'Spent and left for each budget line in the period that contains the given day (default: today, Eastern). A carry-over line''s amount includes what earlier months left (calc.budget_carry_over).';

-- ---------------------------------------------------------------- 4. money set aside in savings

-- For each savings account that holds carry-over lines: how much of it is theirs. That is what
-- the lines have left, plus next month's amount once next month's transfer has been made (the
-- 1st can move back to the last bank day of the month before).
create function calc.savings_set_aside(p_today date default null)
returns table (account_key text, set_aside numeric, lines jsonb)
language sql stable security definer set search_path = ''
as $$
  with params as (
    select coalesce(p_today, (now() at time zone 'America/New_York')::date) as d
  ), each_line as (
    select l.kept_in_account_key, l.line_key, l.name, l.sort,
           greatest(coalesce(c."left", 0), 0)
             + case when l.carry_from <= (date_trunc('month', p.d) + interval '1 month')::date
                     and exists (select 1 from ref.transfers t,
                                        calc._schedule_dates(t.cadence, t.day_of_month, t.cadence_anchor, t.every_weeks, t.income_key,
                                                             greatest(t.valid_from, p.d - 7), least(p.d, coalesce(t.valid_to - 1, p.d))) td
                                  where t.to_account_key = l.kept_in_account_key
                                    and date_trunc('month', td + 7) > date_trunc('month', p.d)
                                    and extract(day from td) > 7)
                    then l.amount else 0 end as amount
      from ref.current_budget_lines l cross join params p
      left join calc.budget_carry_over((select d from params)) c on c.line_key = l.line_key
     where l.kept_in_account_key is not null
  )
  select e.kept_in_account_key, sum(e.amount),
         jsonb_agg(jsonb_build_object('line_key', e.line_key, 'name', e.name, 'amount', e.amount) order by e.sort, e.line_key)
    from each_line e group by e.kept_in_account_key
$$;
comment on function calc.savings_set_aside(date) is 'How much of a savings account belongs to carry-over budget lines (ref.budget_lines.kept_in_account_key), in total and by line. Worked out from the plan and the spending, not from the bank balance.';

revoke all on function calc.budget_carry_over(date), calc.savings_set_aside(date) from public;
grant execute on function calc.budget_carry_over(date), calc.savings_set_aside(date) to assistant_read;

-- ---------------------------------------------------------------- 5. the ladder

create or replace view calc.emergency_fund_status with (security_invoker = true) as
  with bills as (
    select coalesce(sum(monthly_amount) filter (where basic_necessity), 0) as necessity_bills,
           count(*) filter (where basic_necessity is null) as untagged_bills
    from calc.bill_monthly
  ), lines as (
    select coalesce(sum(round(l.amount * calc._per_month(coalesce(i.cadence, l.period)), 2)), 0) as necessity_lines
    from ref.current_budget_lines l
    left join ref.current_income_sources i on l.period = 'paycheck' and i.income_key = l.income_key
    where l.line_key in ('food', 'animals', 'fuel')
  ), fund as (
    select greatest(b.balance - coalesce(s.set_aside, 0), least(b.balance, 0))::numeric(12, 2) as balance,
           b.as_of, b.source, b.stale, b.balance as account_balance, coalesce(s.set_aside, 0) as set_aside
      from calc.account_balances b
      left join calc.savings_set_aside() s on s.account_key = b.account_key
     where b.account_key = 'emergency-fund'
  ), totals as (
    select b.necessity_bills, l.necessity_lines, b.necessity_bills + l.necessity_lines as monthly_necessities,
           b.untagged_bills
    from bills b, lines l
  )
  select f.balance, f.as_of, f.source, f.stale,
         t.monthly_necessities, t.necessity_bills, t.necessity_lines, t.untagged_bills,
         t.monthly_necessities * 1 as target_1_month,
         t.monthly_necessities * 3 as target_3_months,
         t.monthly_necessities * 6 as target_6_months,
         round(f.balance / nullif(t.monthly_necessities, 0), 2) as months_covered,
         case
           when f.balance is null then null
           when f.balance >= t.monthly_necessities * 6 then 6
           when f.balance >= t.monthly_necessities * 3 then 3
           when f.balance >= t.monthly_necessities then 1
           else 0
         end as rung_reached,
         f.account_balance, f.set_aside
  from totals t left join fund f on true;
comment on view calc.emergency_fund_status is
  'One row: the Emergency Fund against 1, 3 and 6 months of basic necessities (strategy/on-track.md, Level 3). balance is the emergency money only: the account''s whole balance (account_balance) less what belongs to carry-over budget lines kept there (set_aside, calc.savings_set_aside). A month is the bills tagged basic_necessity plus the Food, Animals and Fuel budget lines, as monthly figures. untagged_bills counts bills not tagged yet, which are left out; the ladder is only complete when it is 0. rung_reached is 0, 1, 3 or 6.';
