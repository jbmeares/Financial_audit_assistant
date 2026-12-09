\set ON_ERROR_STOP 1
\echo '== 30 balance history: stated, nightly pull, then Era''s month-end history'
begin;
\ir _helpers.sql
\ir _calc_fixture.sql

-- The fixture has one pull reading for the card: 1,200.00 on Mon Feb 9.
insert into raw.era_balance_history (era_account_id, month, balance) values
  ('era-card', '2025-12-01', 1100.00),
  ('era-card', '2026-01-01', 1150.00);
-- A second pull reading the same day, later: the last read that day wins.
insert into raw.era_balances (era_account_id, current, available, as_of, payload) values
  ('era-card', 1210.00, 790.00, '2026-02-09 20:00-05', '{}');

select pg_temp.check((select balance = 1100.00 and source = 'era_month_end'
                        from calc.balance_history where account_key = 'card' and on_date = '2025-12-31'),
  'a month in the history shows on its last day');
select pg_temp.check((select balance = 1210.00 and source = 'era'
                        from calc.balance_history where account_key = 'card' and on_date = '2026-02-09'),
  'the last pull read of the day wins');
select pg_temp.check((select count(*) = 3 from calc.balance_history where account_key = 'card'),
  'days with no reading are left out');

-- A person's balance beats Era on the same day.
insert into ledger.balance_statements (account_key, balance, as_of, entered_by, note)
values ('card', 1180.00, '2026-02-09 21:00-05', 'james', 'test');
select pg_temp.check((select balance = 1180.00 and source = 'stated'
                        from calc.balance_history where account_key = 'card' and on_date = '2026-02-09'),
  'a stated balance beats the pull on the same day');

-- A pull reading on a month-end day beats the history row for that day.
insert into raw.era_balances (era_account_id, current, available, as_of, payload) values
  ('era-card', 1155.00, 845.00, '2026-01-31 12:00-05', '{}');
select pg_temp.check((select balance = 1155.00 and source = 'era'
                        from calc.balance_history where account_key = 'card' and on_date = '2026-01-31'),
  'the pull beats the month-end history');

select pg_temp.expect_error(null,
  $$insert into raw.era_balance_history (era_account_id, month, balance) values ('era-card', '2026-01-15', 1)$$,
  '%check%', 'a history month is the first of a month');

select pg_temp.check(pg_temp.as_role('assistant_read', 'select count(*) from calc.balance_history')::int >= 4,
  'the assistant can read the history');
select pg_temp.expect_error('assistant_read',
  $$insert into raw.era_balance_history (era_account_id, month, balance) values ('era-card', '2025-11-01', 1)$$,
  '%permission denied%', 'the assistant can''t write it');

rollback;
