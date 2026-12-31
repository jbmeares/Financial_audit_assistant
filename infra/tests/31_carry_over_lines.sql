\set ON_ERROR_STOP 1
\echo '== 31 budget lines that carry over and are kept in savings'
begin;
\ir _helpers.sql
\ir _calc_fixture.sql

-- Made-up data. Home is 100 a month, raised from 80 on Mar 1; it carries over from February.
insert into ref.accounts (account_key, name, owner, kind, valid_from) values
  ('emergency-fund', 'Emergency Fund', 'joint', 'savings', '2026-01-01');
insert into ref.income_sources (income_key, person, name, amount, cadence, anchor_pay_date, deposit_account_key, valid_from)
values ('first', 'james', 'On the 1st', 500.00, 'monthly', '2026-01-01', 'chk', '2026-01-01');
insert into ref.transfers (transfer_key, name, from_account_key, to_account_key, amount, cadence, income_key, valid_from)
values ('to-savings', 'Checking to savings', 'chk', 'emergency-fund', 100.00, 'per_paycheck', 'first', '2026-01-28');
insert into ref.budget_lines (line_key, name, amount, period, income_key, borrows_from, sort, valid_from, valid_to, carry_from, kept_in_account_key) values
  ('home', 'Home', 80.00, 'month', null, 'shopping', 1, '2026-01-01', '2026-03-01', '2026-02-01', 'emergency-fund'),
  ('home', 'Home', 100.00, 'month', null, 'shopping', 1, '2026-03-01', null, '2026-02-01', 'emergency-fund'),
  ('fuel', 'Fuel', 40.00, 'paycheck', 'pay', 'shopping', 2, '2026-01-01', '2026-02-27', null, null),
  ('fuel', 'Fuel', 90.00, 'paycheck', 'pay', 'shopping', 2, '2026-02-27', null, null, null),
  ('shopping', 'Shopping', 200.00, 'month', null, null, 3, '2026-01-01', null, null, null);
insert into ref.merchant_memory (pattern, line_key, source, valid_from) values
  ('hammer shop', 'home', 'seeded', '2026-01-01'), ('gas stop', 'fuel', 'seeded', '2026-01-01');
insert into raw.era_transactions (era_transaction_id, era_account_id, payload, content_hash, amount, occurred_on, pending, merchant) values
  ('c-jan', 'era-chk', '{}', 'h', -500.00, '2026-01-15', false, 'HAMMER SHOP'),
  ('c-feb', 'era-chk', '{}', 'h', -30.00, '2026-02-12', false, 'HAMMER SHOP'),
  ('c-mar', 'era-chk', '{}', 'h', -20.00, '2026-03-05', false, 'HAMMER SHOP'),
  ('c-apr', 'era-chk', '{}', 'h', -260.00, '2026-04-10', false, 'HAMMER SHOP'),
  ('c-gas', 'era-chk', '{}', 'h', -70.00, '2026-02-14', false, 'GAS STOP');

select pg_temp.check((select monthly_amount = 100 and carried_over = 50 and spent = 20 and "left" = 130
                        from calc.budget_carry_over('2026-03-20')),
  'March starts with what February left (80 - 30), at each month''s own amount; January is before it began');
select pg_temp.check((select amount = 150 and spent = 20 and "left" = 130 from calc.budget_status('2026-03-20') where line_key = 'home'),
  'budget_status shows the whole pot as the amount');
select pg_temp.check((select "left" = -30 from calc.budget_status('2026-04-20') where line_key = 'home')
                 and (select borrowed = 30 from calc.budget_status('2026-04-20') where line_key = 'shopping'),
  'past the whole pot (130 + 100), it borrows from Shopping');
select pg_temp.check((select carried_over = 0 and "left" = 100 from calc.budget_carry_over('2026-05-10')),
  'after an overage the next month starts from zero, not below');
select pg_temp.check((select borrowed = 30 from calc.budget_status('2026-02-28') where line_key = 'shopping'),
  'raising Fuel on Feb 27 leaves the Feb 13-26 overage at the old amount (70 - 40)');
select pg_temp.check((select amount = 90 from calc.budget_status('2026-02-28') where line_key = 'fuel'),
  'the current period uses the new amount');

-- Set aside. Feb 1 is a Sunday, so that transfer lands Fri Jan 30.
select pg_temp.check((select set_aside = 0 from calc.savings_set_aside('2026-01-29')), 'nothing is set aside before the first transfer');
select pg_temp.check((select set_aside = 100 from calc.savings_set_aside('2026-01-30'))
                 and (select set_aside = 100 from calc.savings_set_aside('2026-01-31')),
  'a transfer that lands before the 1st counts right away');
select pg_temp.check((select set_aside = 130 from calc.savings_set_aside('2026-03-20')), 'mid-month it is what the line has left');
select pg_temp.check((select set_aside = 0 from calc.savings_set_aside('2026-04-20')), 'an overspent line sets nothing aside');

-- The ladder leaves that money out.
insert into calc.account_balances (account_key, name, kind, balance, as_of, source, stale)
values ('emergency-fund', 'Emergency Fund', 'savings', 100000.00, now(), 'era', false);
select pg_temp.check((select e.account_balance = 100000 and e.set_aside = s.set_aside and e.set_aside > 0
                             and e.balance = 100000 - s.set_aside
                        from calc.emergency_fund_status e, calc.savings_set_aside() s),
  'the Emergency Fund balance leaves out money kept there for budget lines');
update calc.account_balances set balance = 1.00 where account_key = 'emergency-fund';
select pg_temp.check((select balance = 0 from calc.emergency_fund_status), 'and never goes below zero because of it');
select pg_temp.check(pg_temp.as_role('assistant_read', 'select balance from calc.emergency_fund_status')::numeric = 0,
  'assistant_read can read the ladder');
select pg_temp.check(pg_temp.as_role('assistant_read', 'select count(*) from calc.budget_carry_over(''2026-03-20'')') = '1',
  'assistant_read can read the carry-over');

select pg_temp.expect_error(null, $$insert into ref.budget_lines (line_key, name, amount, period, kept_in_account_key) values ('x', 'X', 1, 'month', 'sav')$$,
  '%budget_lines_kept_in_check%', 'a line kept in savings has to carry over');
select pg_temp.expect_error(null, $$insert into ref.budget_lines (line_key, name, amount, period, income_key, carry_from) values ('x', 'X', 1, 'paycheck', 'pay', '2026-02-01')$$,
  '%budget_lines_carry_from_check%', 'only a monthly line can carry over');

rollback;
